// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation

enum AudioPlaybackFormat {
    /// Probed formats, so replaying a track does not re-open its stream
    /// just to learn the sample rate again. `AVAudioFormat` is immutable
    /// once created; the lock only guards the dictionary.
    ///
    /// The preferred key is the track identifier plus the URL's scheme,
    /// host and path: signed stream URLs change their query on every
    /// play, so a full-URL key missed on every replay and the probe
    /// re-downloaded the head of the stream each time. The identifier
    /// alone is not safe — the same track at a different quality can
    /// carry a different sample rate (44.1 kHz lossless vs 96 kHz
    /// hi-res), and identifiers are only unique within a provider — so
    /// host and path, which name the actual file (including its
    /// container extension), are part of the key; a quality switch
    /// lands on a different path and probes again. The full URL remains
    /// the fallback key for loads without a usable identifier, and a
    /// probe result is stored under both keys. A miss still probes:
    /// this only avoids repeating a probe, never skips the first one.
    private enum CacheKey: Hashable {
        case identified(identifier: Int, scheme: String, host: String, path: String)
        case url(URL)
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [CacheKey: AVAudioFormat] = [:]

    private static func identifiedKey(identifier: Int?, url: URL) -> CacheKey? {
        // Identifier 0 and a generic short path (where quality may be
        // carried only by the query, e.g. `/stream?quality=…`) cannot
        // tell qualities apart; those keep the URL key. Real CDN file
        // paths end in a long hashed file name.
        guard let identifier, identifier != 0, url.lastPathComponent.count >= 8 else { return nil }
        return .identified(
            identifier: identifier,
            scheme: url.scheme ?? "",
            host: url.host ?? "",
            path: url.path)
    }

    static func load(from url: URL, identifier: Int? = nil) async -> AVAudioFormat? {
        let identified = identifiedKey(identifier: identifier, url: url)
        cacheLock.lock()
        let cached = identified.flatMap { cache[$0] } ?? cache[.url(url)]
        cacheLock.unlock()
        if let cached { return cached }
        let format = await probe(from: url)
        if let format {
            cacheLock.lock()
            if cache.count >= 64 { cache.removeAll() }
            if let identified { cache[identified] = format }
            cache[.url(url)] = format
            cacheLock.unlock()
        }
        return format
    }

    private static func probe(from url: URL) async -> AVAudioFormat? {
        if !url.isFileURL,
           ContentDecryption.scheme(of: url) == .qmc,
           let ekey = EncryptedAudio.key(in: url), !ekey.isEmpty,
           let decryptor = try? QMCDecryptor(ekey: ekey) {
            guard let header = await EncryptedAudio.probeQMCStart(ContentDecryption.remote(url), decryptor: decryptor),
                  let info = flacStreamInfo(from: header),
                  info.sampleRate > 0, (1...2).contains(info.channels) else { return nil }
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: info.sampleRate,
                channels: info.channels,
                interleaved: true
            )
        }
        if !url.isFileURL, ContentDecryption.scheme(of: url) == .qishui {
            guard let context = await EncryptedAudio.resolveQishuiStream(for: url),
                  let info = context.decryptor.audioFormatInfo,
                  info.sampleRate > 0, (1...2).contains(info.channels) else { return nil }
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: info.sampleRate,
                channels: info.channels,
                interleaved: true
            )
        }
        let format: AVAudioFormat
        if url.isFileURL {
            guard let file = try? AVAudioFile(forReading: url) else { return nil }
            format = file.processingFormat
        } else {
            // The probe opens its own connection ahead of the player's
            // stream; a slow CDN must not hold the start hostage. On
            // timeout the player falls back to its default stereo format,
            // so the window is generous enough for a slow first byte.
            let probed: ProbedFormat? = try? await AudioSourceResolver.withTimeout(2.0) {
                let asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .audio).first,
                      let description = try await track.load(.formatDescriptions).first else { return nil }
                // Surround files (QQ Music and KuGou atmos tiers) crash the
                // conversion below; the player's default stereo output plays
                // them, downmixed by its converter.
                guard let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                      basic.mSampleRate > 0, (1...2).contains(basic.mChannelsPerFrame) else { return nil }
                return ProbedFormat(format: AVAudioFormat(cmAudioFormatDescription: description))
            }
            guard let probed else { return nil }
            format = probed.format
        }
        if let layout = format.channelLayout {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: format.sampleRate,
                interleaved: true,
                channelLayout: layout
            )
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: format.sampleRate,
            channels: format.channelCount,
            interleaved: true
        )
    }

    /// Carries the probed format across the timeout boundary; the format
    /// is immutable and only read afterwards.
    private struct ProbedFormat: @unchecked Sendable {
        let format: AVAudioFormat
    }

    /// Reads sample rate and channel count from a decrypted FLAC header
    /// (looking past a leading ID3v2 tag if present).
    static func flacStreamInfo(from data: Data) -> (sampleRate: Double, channels: UInt32)? {
        var bytes = [UInt8](data)
        if let tagEnd = AudioContainer.id3End(bytes) {
            guard bytes.count >= tagEnd + 42 else { return nil }
            bytes = Array(bytes[tagEnd...])
        }
        guard bytes.count >= 42,
              bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 else { return nil }
        var offset = 4
        while offset + 4 <= bytes.count {
            let header = bytes[offset]
            let isLast = (header & 0x80) != 0
            let type = header & 0x7F
            let length = (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            if type == 0, length >= 18, offset + 18 <= bytes.count {
                let b10 = UInt32(bytes[offset + 10])
                let b11 = UInt32(bytes[offset + 11])
                let b12 = UInt32(bytes[offset + 12])
                let sampleRate = (b10 << 12) | (b11 << 4) | (b12 >> 4)
                let channels = ((b12 >> 1) & 0x07) + 1
                guard sampleRate > 0 else { return nil }
                return (Double(sampleRate), channels)
            }
            offset += length
            if isLast { break }
        }
        return nil
    }
}

