import Foundation

/// Downloads go only through the user's own imported custom sources. Coda
/// ships no source and never asks a music platform for a download address.
enum CustomSourceDownload {
    static let source = "custom"

    enum Failure: LocalizedError {
        case noSource
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case .noSource: return String(localized: "请先在设置中导入并启用自定义音源")
            case .unsupportedFormat: return String(localized: "音源返回的音频格式不支持下载")
            }
        }
    }

    static func resource(track: Track, level: String, accountScope: String) async throws -> OfflineAudioResource {
        let custom = CustomUnblockSource()
        guard await custom.isAvailable() else { throw Failure.noSource }
        guard track.id != 0, track.duration > 0 else { throw OfflineAudioError.unavailable }
        let quality = AudioQuality(rawValue: level) ?? .exhigh
        let (winner, failures) = await UnblockResolver.race([custom], query: UnblockQuery(track: track), quality: quality)
        try Task.checkCancellation()
        guard let winner else {
            if let reason = failures.first?.reason { throw UnblockMiss.noStream(reason) }
            throw OfflineAudioError.unavailable
        }
        return try await resource(track: track, url: winner.url, reported: winner.quality, wanted: quality,
                                  accountScope: accountScope)
    }

    /// Resolves directly from the track's own official platform at the requested tier.
    static func officialResource(track: Track, level: String, accountScope: String) async throws -> OfflineAudioResource {
        guard track.id != 0, track.duration > 0 else { throw OfflineAudioError.unavailable }
        let quality = AudioQuality(rawValue: level) ?? .exhigh
        guard let data = try await NeteaseAPI.preferredSongURL(id: track.id, quality: quality, alwaysHighest: false) else {
            throw UnblockMiss.noStream(String(localized: "官方音源未返回可下载地址"))
        }
        try Task.checkCancellation()
        if data.freeTrialInfo != nil {
            throw UnblockMiss.noStream(String(localized: "官方音源仅提供试听片段"))
        }
        guard let rawURL = data.url, let url = track.playbackURL(rawURL) else {
            throw UnblockMiss.noStream(String(localized: "官方音源未返回可下载地址"))
        }
        let reported = data.level.flatMap(AudioQuality.init(rawValue:))
        return try await resource(track: track, url: url, reported: reported, wanted: quality, accountScope: accountScope)
    }

    /// The address one script gives for one platform and tier: what the user
    /// picked in the source list. Retries ask the same script again.
    static func resource(track: Track, pin: CustomSourcePin, accountScope: String) async throws -> OfflineAudioResource {
        guard track.id != 0, track.duration > 0 else { throw OfflineAudioError.unavailable }
        guard await CustomSourceStore.shared.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw UnblockMiss.noStream(String(localized: "音源「\(pin.sourceName)」已被删除"))
        }
        let (runtime, _) = try await CustomSourceStore.shared.runtime(for: pin.sourceID)
        guard let info = try await CustomUnblockSource.musicInfo(platform: pin.platform, query: UnblockQuery(track: track)) else {
            throw UnblockMiss.noMatch
        }
        let address = try await runtime.musicURL(platform: pin.platform, quality: pin.token, musicInfo: info)
        try Task.checkCancellation()
        guard let url = LXScriptRuntime.url(address) else { throw OfflineAudioError.invalidResource }
        return try await resource(track: track, url: url, reported: nil, wanted: CustomSourcePin.quality(token: pin.token),
                                  accountScope: accountScope)
    }

    private static func resource(track: Track, url: URL, reported: AudioQuality?, wanted: AudioQuality,
                                 accountScope: String) async throws -> OfflineAudioResource {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw OfflineAudioError.invalidResource
        }
        let probe = try await CustomUnblockSource.downloadProbe(url)
        guard let format = format(header: probe.header) else { throw Failure.unsupportedFormat }
        let served = reported ?? servedQuality(header: probe.header, format: format, byteCount: probe.byteCount,
                                               duration: track.duration) ?? wanted
        // Custom sources report no checksum; the file is accepted on size,
        // a full decode and a duration that matches the song.
        let identity = OfflineAudioIdentity(accountScope: accountScope, trackID: track.id, source: source,
                                            quality: served.rawValue, format: format, contentMD5: "")
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: probe.byteCount, duration: track.duration)
        try descriptor.validate()
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    /// The tier a file holds, read from its header or estimated from its size.
    static func servedQuality(header: Data, format: OfflineAudioFormat, byteCount: Int64, duration: TimeInterval) -> AudioQuality? {
        AudioQualityCheck.flacTier(header: header)
            ?? (format == .flac ? .lossless : AudioQualityCheck.lossyTier(
                bitrate: AudioQualityOption.estimatedBitrate(byteCount: Double(byteCount), durationSeconds: duration)))
    }

    static func format(header: Data) -> OfflineAudioFormat? {
        let bytes = Array(header.prefix(12))
        if bytes.starts(with: Array("fLaC".utf8)) { return .flac }
        if bytes.count >= 8, bytes[4..<8].elementsEqual("ftyp".utf8) { return .m4a }
        if bytes.starts(with: Array("ID3".utf8)) { return .mp3 }
        if bytes.count >= 2, bytes[0] == 0xff, bytes[1] & 0xe0 == 0xe0, bytes[1] & 0x06 != 0 { return .mp3 }
        return nil
    }
}
