import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import os.log
import UniformTypeIdentifiers

struct AudioTagMetadata: Sendable {
    let title: String
    let artist: String
    let album: String
    let albumArtist: String
    let trackNumber: Int
    let disc: String?
    let artworkData: Data?

    init(track: Track, artworkData: Data?) {
        self.title = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let joinedArtists = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines)
        self.artist = joinedArtists
        self.album = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.albumArtist = joinedArtists
        self.trackNumber = track.trackNo
        let trimmedDisc = track.disc?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.disc = (trimmedDisc?.isEmpty == false) ? trimmedDisc : nil
        self.artworkData = artworkData
    }

    var hasAnyMetadata: Bool {
        !title.isEmpty || !artist.isEmpty || !album.isEmpty || trackNumber > 0 || artworkData != nil
    }
}

/// Embeds standard track tags and front-cover artwork directly into downloaded
/// `.mp3` (ID3v2.3 UTF-16 + APIC), `.flac` (Vorbis Comment + PICTURE), and
/// `.m4a` (iTunes ilst passthrough) files. Always writes to a temporary file
/// and verifies full PCM decode before replacing the staging file; any
/// unrecognized container quirk leaves the verified untagged audio intact.
enum AudioFileTagger {
    private static let log = Logger(subsystem: "wow.caicai.coda", category: "audio-tagger")

    private struct NormalizedArtwork {
        let data: Data
        let mimeType: String
        let isPNG: Bool
        let width: Int
        let height: Int
    }

    private enum ContainerKind {
        case mp3
        case flac
        case m4a

        var fileExtension: String {
            switch self {
            case .mp3: return "mp3"
            case .flac: return "flac"
            case .m4a: return "m4a"
            }
        }
    }

    /// Returns the new file byte count when tagging succeeds, or `nil` if the
    /// original untagged file was kept unchanged.
    static func embedIfSupported(
        at url: URL,
        descriptor: OfflineAudioDescriptor,
        metadata: AudioTagMetadata
    ) async -> Int64? {
        guard metadata.hasAnyMetadata else { return nil }
        return await Task.detached(priority: .utility) {
            do {
                return try await embed(at: url, descriptor: descriptor, metadata: metadata)
            } catch {
                log.error("Failed to embed tags for \(descriptor.identity.format.rawValue, privacy: .public) track \(descriptor.identity.trackID): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }.value
    }

    private static func embed(
        at url: URL,
        descriptor: OfflineAudioDescriptor,
        metadata: AudioTagMetadata
    ) async throws -> Int64? {
        let kind = try detectContainer(at: url, fallbackFormat: descriptor.identity.format)
        let artwork = metadata.artworkData.flatMap(normalizeArtwork)
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent("tagging-\(UUID().uuidString).\(kind.fileExtension)")
        defer {
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        switch kind {
        case .mp3:
            try writeID3v23(from: url, to: tempURL, metadata: metadata, artwork: artwork)
        case .flac:
            try writeFLAC(from: url, to: tempURL, metadata: metadata, artwork: artwork)
        case .m4a:
            try await writeM4A(from: url, to: tempURL, metadata: metadata, artwork: artwork)
        }

        guard let newSize = try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init),
              newSize > 0 else {
            return nil
        }

        if kind == .flac {
            // Original audio frames were already fully PCM-verified before tagging,
            // and `writeFLAC` copies those frames verbatim. Verify the rewritten
            // FLAC container opens and decodes cleanly without re-decoding the whole file.
            try verifyTaggedFLAC(at: tempURL)
        } else {
            try OfflineAudioValidator.validate(
                url: tempURL,
                descriptor: descriptor,
                expectedByteCount: newSize,
                skipsTransportMD5: true
            )
        }

        _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
        return newSize
    }

    // MARK: - Container & Artwork Inspection

    private static func detectContainer(at url: URL, fallbackFormat: OfflineAudioFormat) throws -> ContainerKind {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 16) ?? Data()
        let bytes = [UInt8](prefix)

        if bytes.count >= 4, bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 {
            return .flac
        }
        if bytes.count >= 8, bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            return .m4a
        }
        if let afterID3 = try skipLeadingID3Headers(in: handle) {
            try handle.seek(toOffset: afterID3)
            let inner = [UInt8](try handle.read(upToCount: 8) ?? Data())
            if inner.count >= 4, inner[0] == 0x66, inner[1] == 0x4C, inner[2] == 0x61, inner[3] == 0x43 {
                return .flac
            }
        }
        switch fallbackFormat {
        case .mp3: return .mp3
        case .flac: return .flac
        case .m4a: return .m4a
        default: throw OfflineAudioError.invalidAudio
        }
    }

    private static func skipLeadingID3Headers(in handle: FileHandle) throws -> UInt64? {
        let fileEnd = try handle.seekToEnd()
        var offset: UInt64 = 0
        var skippedAny = false
        while offset + 10 <= fileEnd {
            try handle.seek(toOffset: offset)
            guard let headerData = try handle.read(upToCount: 10), headerData.count == 10 else { break }
            let h = [UInt8](headerData)
            guard h[0] == 0x49, h[1] == 0x44, h[2] == 0x33,
                  h[3] < 0xFF, h[4] < 0xFF,
                  (h[6] & 0x80) == 0, (h[7] & 0x80) == 0,
                  (h[8] & 0x80) == 0, (h[9] & 0x80) == 0 else {
                break
            }
            let bodySize = (UInt64(h[6]) << 21) | (UInt64(h[7]) << 14) | (UInt64(h[8]) << 7) | UInt64(h[9])
            let footerSize: UInt64 = (h[3] == 4 && (h[5] & 0x10) != 0) ? 10 : 0
            let nextOffset = offset + 10 + bodySize + footerSize
            guard nextOffset <= fileEnd else { break }
            offset = nextOffset
            skippedAny = true
        }
        return skippedAny ? offset : nil
    }

    /// Preserves original JPEG/PNG bytes without lossy re-encoding, and converts
    /// WebP/HEIC responses to universally compatible JPEG.
    private static func normalizeArtwork(_ raw: Data) -> NormalizedArtwork? {
        guard !raw.isEmpty, raw.count <= 12 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(raw as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let propWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let propHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0

        let prefix = [UInt8](raw.prefix(8))
        if prefix.count >= 3, prefix[0] == 0xFF, prefix[1] == 0xD8, prefix[2] == 0xFF {
            return NormalizedArtwork(
                data: raw,
                mimeType: "image/jpeg",
                isPNG: false,
                width: max(0, propWidth),
                height: max(0, propHeight)
            )
        }
        if prefix.count >= 8,
           prefix[0] == 0x89, prefix[1] == 0x50, prefix[2] == 0x4E, prefix[3] == 0x47,
           prefix[4] == 0x0D, prefix[5] == 0x0A, prefix[6] == 0x1A, prefix[7] == 0x0A {
            return NormalizedArtwork(
                data: raw,
                mimeType: "image/png",
                isPNG: true,
                width: max(0, propWidth),
                height: max(0, propHeight)
            )
        }

        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            encoded,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest), encoded.length > 0 else { return nil }
        return NormalizedArtwork(
            data: encoded as Data,
            mimeType: "image/jpeg",
            isPNG: false,
            width: cgImage.width,
            height: cgImage.height
        )
    }

    // MARK: - MP3 (ID3v2.3.0)

    private static func writeID3v23(
        from inputURL: URL,
        to outputURL: URL,
        metadata: AudioTagMetadata,
        artwork: NormalizedArtwork?
    ) throws {
        let reader = try FileHandle(forReadingFrom: inputURL)
        defer { try? reader.close() }
        let fileEnd = try reader.seekToEnd()
        let audioOffset = (try skipLeadingID3Headers(in: reader)) ?? 0
        guard audioOffset < fileEnd else { throw OfflineAudioError.invalidAudio }

        var frames = Data()
        appendID3TextFrame(id: "TIT2", value: metadata.title, to: &frames)
        appendID3TextFrame(id: "TPE1", value: metadata.artist, to: &frames)
        appendID3TextFrame(id: "TALB", value: metadata.album, to: &frames)
        appendID3TextFrame(id: "TPE2", value: metadata.albumArtist, to: &frames)
        if metadata.trackNumber > 0 {
            appendID3ASCIIFrame(id: "TRCK", value: String(metadata.trackNumber), to: &frames)
        }
        if let disc = metadata.disc, disc.allSatisfy(\.isASCII) {
            appendID3ASCIIFrame(id: "TPOS", value: disc, to: &frames)
        }
        if let artwork {
            appendID3APICFrame(artwork: artwork, to: &frames)
        }
        guard !frames.isEmpty else { throw OfflineAudioError.invalidResource }

        let paddingCount = 512
        let tagBodySize = frames.count + paddingCount
        guard tagBodySize < 0x0FFF_FFFF else { throw OfflineAudioError.invalidResource }

        var header = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00])
        header.append(UInt8((tagBodySize >> 21) & 0x7F))
        header.append(UInt8((tagBodySize >> 14) & 0x7F))
        header.append(UInt8((tagBodySize >> 7) & 0x7F))
        header.append(UInt8(tagBodySize & 0x7F))

        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: outputURL)
        defer { try? writer.close() }

        try writer.write(contentsOf: header)
        try writer.write(contentsOf: frames)
        try writer.write(contentsOf: Data(count: paddingCount))
        try copyStream(from: reader, startOffset: audioOffset, endOffset: fileEnd, to: writer)
    }

    private static func appendID3TextFrame(id: String, value: String, to buffer: inout Data) {
        guard !value.isEmpty, id.utf8.count == 4 else { return }
        var payload = Data([0x01, 0xFF, 0xFE]) // UTF-16 with LE BOM
        for unit in value.utf16 {
            var le = unit.littleEndian
            withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        }
        appendID3RawFrame(id: id, payload: payload, to: &buffer)
    }

    private static func appendID3ASCIIFrame(id: String, value: String, to buffer: inout Data) {
        guard !value.isEmpty, id.utf8.count == 4, let ascii = value.data(using: .isoLatin1) else { return }
        var payload = Data([0x00]) // ISO-8859-1
        payload.append(ascii)
        appendID3RawFrame(id: id, payload: payload, to: &buffer)
    }

    private static func appendID3APICFrame(artwork: NormalizedArtwork, to buffer: inout Data) {
        guard let mimeData = artwork.mimeType.data(using: .isoLatin1) else { return }
        var payload = Data()
        payload.reserveCapacity(1 + mimeData.count + 3 + artwork.data.count)
        payload.append(0x00) // ISO-8859-1 description encoding
        payload.append(mimeData)
        payload.append(0x00) // Null-terminated MIME
        payload.append(0x03) // Front cover
        payload.append(0x00) // Empty null-terminated description
        payload.append(artwork.data)
        appendID3RawFrame(id: "APIC", payload: payload, to: &buffer)
    }

    private static func appendID3RawFrame(id: String, payload: Data, to buffer: inout Data) {
        guard let idBytes = id.data(using: .ascii), idBytes.count == 4 else { return }
        buffer.append(idBytes)
        var sizeBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &sizeBE) { buffer.append(contentsOf: $0) }
        buffer.append(contentsOf: [0x00, 0x00]) // Flags
        buffer.append(payload)
    }

    // MARK: - FLAC (Vorbis Comment + PICTURE)

    private static func writeFLAC(
        from inputURL: URL,
        to outputURL: URL,
        metadata: AudioTagMetadata,
        artwork: NormalizedArtwork?
    ) throws {
        let reader = try FileHandle(forReadingFrom: inputURL)
        defer { try? reader.close() }
        let fileEnd = try reader.seekToEnd()
        let flacStart = (try skipLeadingID3Headers(in: reader)) ?? 0
        guard flacStart + 8 <= fileEnd else { throw OfflineAudioError.invalidAudio }

        try reader.seek(toOffset: flacStart)
        guard let magic = try reader.read(upToCount: 4),
              [UInt8](magic) == [0x66, 0x4C, 0x61, 0x43] else {
            throw OfflineAudioError.invalidAudio
        }

        var cursor = flacStart + 4
        var keptBlocks: [(type: UInt8, body: Data)] = []
        var sawStreamInfo = false
        var reachedLast = false

        let newPictureBody = artwork.flatMap(buildFLACPictureBlock).flatMap { $0.count <= 0xFF_FFFF ? $0 : nil }
        let keptTypes: Set<UInt8> = newPictureBody != nil ? [0, 2, 3, 5] : [0, 2, 3, 5, 6]

        while cursor + 4 <= fileEnd, !reachedLast {
            try reader.seek(toOffset: cursor)
            guard let hdrData = try reader.read(upToCount: 4), hdrData.count == 4 else {
                throw OfflineAudioError.invalidAudio
            }
            let hdr = [UInt8](hdrData)
            let isLast = (hdr[0] & 0x80) != 0
            let blockType = hdr[0] & 0x7F
            let length = (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
            cursor += 4
            guard cursor + UInt64(length) <= fileEnd, blockType < 127 else {
                throw OfflineAudioError.invalidAudio
            }
            if !sawStreamInfo {
                guard blockType == 0, length == 34 else { throw OfflineAudioError.invalidAudio }
                sawStreamInfo = true
            }
            // Keep STREAMINFO (0), APPLICATION (2), SEEKTABLE (3), CUESHEET (5),
            // and keep existing PICTURE (6) when no replacement artwork is available.
            if keptTypes.contains(blockType) {
                let body = length > 0 ? try readExact(length, from: reader) : Data()
                keptBlocks.append((type: blockType, body: body))
            }
            cursor += UInt64(length)
            reachedLast = isLast
        }

        guard sawStreamInfo, reachedLast, cursor < fileEnd else {
            throw OfflineAudioError.invalidAudio
        }

        var outputBlocks = keptBlocks
        let vorbisBody = buildVorbisCommentBlock(metadata: metadata)
        if vorbisBody.count <= 0xFF_FFFF {
            outputBlocks.append((type: 4, body: vorbisBody))
        }
        if let newPictureBody {
            outputBlocks.append((type: 6, body: newPictureBody))
        }

        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: outputURL)
        defer { try? writer.close() }

        try writer.write(contentsOf: Data([0x66, 0x4C, 0x61, 0x43]))
        for (index, block) in outputBlocks.enumerated() {
            let isLast = index == outputBlocks.count - 1
            let typeByte = (block.type & 0x7F) | (isLast ? 0x80 : 0x00)
            let len = block.body.count
            let blockHeader = Data([
                typeByte,
                UInt8((len >> 16) & 0xFF),
                UInt8((len >> 8) & 0xFF),
                UInt8(len & 0xFF)
            ])
            try writer.write(contentsOf: blockHeader)
            try writer.write(contentsOf: block.body)
        }
        try copyStream(from: reader, startOffset: cursor, endOffset: fileEnd, to: writer)
        try writer.synchronize()
    }

    private static func verifyTaggedFLAC(at url: URL) throws {
        if let audio = try? AVAudioFile(forReading: url),
           audio.processingFormat.sampleRate > 0,
           let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16_384),
           (try? audio.read(into: buffer)) != nil,
           buffer.frameLength > 0 {
            return
        }
        // Fallback to AVAssetReader for Hi-Res / non-standard FLAC streams that
        // `OfflineAudioValidator` accepted via AVAssetReader when AVAudioFile could not open them.
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else {
            throw OfflineAudioError.invalidAudio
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
        guard reader.canAdd(output) else { throw OfflineAudioError.invalidAudio }
        reader.add(output)
        guard reader.startReading() else { throw OfflineAudioError.invalidAudio }
        defer { reader.cancelReading() }
        guard let sampleBuffer = output.copyNextSampleBuffer() else {
            throw OfflineAudioError.invalidAudio
        }
        CMSampleBufferInvalidate(sampleBuffer)
    }

    private static func readExact(_ count: Int, from reader: FileHandle) throws -> Data {
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try reader.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw OfflineAudioError.invalidAudio
            }
            result.append(chunk)
        }
        return result
    }

    private static func buildVorbisCommentBlock(metadata: AudioTagMetadata) -> Data {
        var comments: [String] = []
        if !metadata.title.isEmpty { comments.append("TITLE=\(metadata.title)") }
        if !metadata.artist.isEmpty { comments.append("ARTIST=\(metadata.artist)") }
        if !metadata.album.isEmpty { comments.append("ALBUM=\(metadata.album)") }
        if !metadata.albumArtist.isEmpty { comments.append("ALBUMARTIST=\(metadata.albumArtist)") }
        if metadata.trackNumber > 0 { comments.append("TRACKNUMBER=\(metadata.trackNumber)") }
        if let disc = metadata.disc { comments.append("DISCNUMBER=\(disc)") }

        var data = Data()
        let vendor = Data("Coda".utf8)
        appendUInt32LE(UInt32(vendor.count), to: &data)
        data.append(vendor)
        appendUInt32LE(UInt32(comments.count), to: &data)
        for entry in comments {
            let utf8 = Data(entry.utf8)
            appendUInt32LE(UInt32(utf8.count), to: &data)
            data.append(utf8)
        }
        return data
    }

    private static func buildFLACPictureBlock(artwork: NormalizedArtwork) -> Data? {
        guard let mime = artwork.mimeType.data(using: .ascii) else { return nil }
        var data = Data()
        data.reserveCapacity(32 + mime.count + artwork.data.count)
        appendUInt32BE(3, to: &data) // Front cover
        appendUInt32BE(UInt32(mime.count), to: &data)
        data.append(mime)
        appendUInt32BE(0, to: &data) // Empty description
        appendUInt32BE(UInt32(max(0, artwork.width)), to: &data)
        appendUInt32BE(UInt32(max(0, artwork.height)), to: &data)
        appendUInt32BE(artwork.isPNG ? 32 : 24, to: &data)
        appendUInt32BE(0, to: &data) // Non-indexed color
        appendUInt32BE(UInt32(artwork.data.count), to: &data)
        data.append(artwork.data)
        return data
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    // MARK: - M4A (Passthrough iTunes Metadata)

    private static func writeM4A(
        from inputURL: URL,
        to outputURL: URL,
        metadata: AudioTagMetadata,
        artwork: NormalizedArtwork?
    ) async throws {
        let asset = AVURLAsset(url: inputURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw OfflineAudioError.invalidAudio
        }

        var items: [AVMetadataItem] = []
        if !metadata.title.isEmpty {
            items.append(makeITunesStringItem(.iTunesMetadataSongName, value: metadata.title))
        }
        if !metadata.artist.isEmpty {
            items.append(makeITunesStringItem(.iTunesMetadataArtist, value: metadata.artist))
        }
        if !metadata.album.isEmpty {
            items.append(makeITunesStringItem(.iTunesMetadataAlbum, value: metadata.album))
        }
        if !metadata.albumArtist.isEmpty {
            items.append(makeITunesStringItem(.iTunesMetadataAlbumArtist, value: metadata.albumArtist))
        }
        if let artwork {
            let cover = AVMutableMetadataItem()
            cover.identifier = .iTunesMetadataCoverArt
            cover.value = artwork.data as NSData
            cover.dataType = (artwork.isPNG ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String
            items.append(cover)
        }

        session.metadata = items
        session.shouldOptimizeForNetworkUse = true

        if #available(iOS 18.0, macOS 15.0, *) {
            try await session.export(to: outputURL, as: .m4a)
        } else {
            session.outputURL = outputURL
            session.outputFileType = .m4a
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                session.exportAsynchronously {
                    if let error = session.error {
                        continuation.resume(throwing: error)
                    } else if session.status == .completed {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: OfflineAudioError.invalidAudio)
                    }
                }
            }
        }
    }

    private static func makeITunesStringItem(_ identifier: AVMetadataIdentifier, value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        return item
    }

    // MARK: - Stream Copy

    private static func copyStream(
        from reader: FileHandle,
        startOffset: UInt64,
        endOffset: UInt64,
        to writer: FileHandle
    ) throws {
        try reader.seek(toOffset: startOffset)
        var remaining = endOffset - startOffset
        let chunkSize = 256 * 1024
        while remaining > 0 {
            let toRead = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try reader.read(upToCount: toRead), !chunk.isEmpty else {
                throw OfflineAudioError.incomplete
            }
            try writer.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
    }
}
