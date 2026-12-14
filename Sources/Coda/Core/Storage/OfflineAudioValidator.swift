import AVFoundation
import CoreMedia
import CryptoKit
import Foundation

enum OfflineAudioValidator {
    /// Read both encoded bytes and decoded frames. An HTTP 200 or a playable
    /// header is insufficient evidence that the complete song arrived.
    static func validate(
        url: URL,
        descriptor: OfflineAudioDescriptor,
        expectedByteCount: Int64? = nil,
        skipsTransportMD5: Bool = false
    ) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let targetByteCount = expectedByteCount ?? descriptor.byteCount
        guard size.map(Int64.init) == targetByteCount else { throw OfflineAudioError.incomplete }
        if !skipsTransportMD5, !descriptor.identity.contentMD5.isEmpty {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var digest = Insecure.MD5()
            while let data = try file.read(upToCount: 256 * 1024), !data.isEmpty { digest.update(data: data) }
            let checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard checksum == descriptor.identity.contentMD5.lowercased() else { throw OfflineAudioError.checksumMismatch }
        }
        guard let duration = decodedDuration(at: url), duration.isFinite, duration > 0 else {
            throw OfflineAudioError.invalidAudio
        }
        let durationMatches: Bool
        if descriptor.identity.source == CustomSourceDownload.source {
            if descriptor.duration >= 60 {
                durationMatches = duration >= descriptor.duration * 0.65 && duration <= descriptor.duration * 1.6
            } else {
                durationMatches = abs(duration - descriptor.duration) <= max(5, descriptor.duration * 0.35)
            }
        } else {
            durationMatches = abs(duration - descriptor.duration) <= max(2, descriptor.duration * 0.03)
        }
        guard durationMatches else {
            throw OfflineAudioError.invalidAudio
        }
    }

    static func decodedDuration(at url: URL) -> TimeInterval? {
        if let duration = decodeDurationWithAVAudioFile(url: url), duration.isFinite, duration > 0 {
            return duration
        }
        if let duration = decodeDurationWithAssetReader(url: url), duration.isFinite, duration > 0 {
            return duration
        }
        return nil
    }

    private static func decodeDurationWithAVAudioFile(url: URL) -> TimeInterval? {
        guard let audio = try? AVAudioFile(forReading: url),
              audio.processingFormat.sampleRate > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16_384) else {
            return nil
        }
        let maxFrames = Int64(audio.processingFormat.sampleRate * 4 * 3600)
        var frames: Int64 = 0
        while frames < maxFrames {
            do {
                try audio.read(into: buffer)
            } catch {
                break
            }
            if buffer.frameLength == 0 { break }
            frames += Int64(buffer.frameLength)
        }
        guard frames > 0 else { return nil }
        return Double(frames) / audio.processingFormat.sampleRate
    }

    private static func decodeDurationWithAssetReader(url: URL) -> TimeInterval? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var totalSeconds: TimeInterval = 0
        var sampleCount = 0
        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            sampleCount += 1
            let bufferDuration = CMSampleBufferGetDuration(sampleBuffer)
            if bufferDuration.isValid, bufferDuration.isNumeric {
                let seconds = CMTimeGetSeconds(bufferDuration)
                if seconds.isFinite && seconds > 0 {
                    totalSeconds += seconds
                }
            }
            CMSampleBufferInvalidate(sampleBuffer)
        }
        guard sampleCount > 0 else { return nil }
        if totalSeconds > 0 {
            return totalSeconds
        }
        guard reader.status == .completed else { return nil }
        let assetSeconds = CMTimeGetSeconds(asset.duration)
        return assetSeconds.isFinite && assetSeconds > 0 ? assetSeconds : nil
    }
}
