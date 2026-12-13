import Foundation

@MainActor
final class StreamingAudioCacheWriter {
    private nonisolated let file: StreamingAudioCacheFile
    private var retainedLeaseID: UUID?
    private var cancelled = false

    private init(file: StreamingAudioCacheFile) { self.file = file }

    static func make(url: URL, track: Track, requestedQuality: String, servedQuality: String?,
                     source: AudioCacheSource, servedBitrate: Int? = nil,
                     origin: AudioCacheOrigin = AudioCacheOrigin(),
                     onProgress: (@MainActor @Sendable (Double) -> Void)? = nil,
                     onCompleted: (@MainActor @Sendable () -> Void)? = nil) async -> StreamingAudioCacheWriter? {
        let cache = AudioCache.shared
        let limit = await SettingsManager.shared.effectiveAudioCacheSizeMB()
        guard SettingsManager.shared.enableAudioCache, limit > 0 else { return nil }
        do {
            // The response MIME type supplies an extension for opaque CDN URLs.
            let ext = CachingAudioResourceLoader.fileExtension(for: url, contentType: nil) ?? "audio"
            let session = try await cache.beginWrite(trackID: track.id, requestedQuality: requestedQuality,
                servedQuality: servedQuality, source: source, servedBitrate: servedBitrate,
                origin: origin, fileExtension: ext, maximumSizeMB: limit)
            var box: StreamingAudioCacheWriter?
            do {
                let file = try StreamingAudioCacheFile(
                    fileURL: session.partialFileURL,
                    maximumBytes: Int64(limit) * 1_000_000,
                    onProgress: onProgress.map { callback in
                        { fraction in
                            Task { @MainActor in callback(fraction) }
                        }
                    }
                ) { result in
                    Task { @MainActor in
                        do {
                            let completed = try result.get()
                            guard SettingsManager.shared.enableAudioCache,
                                  let ext = fileExtension(url: url, contentType: completed.contentType) else {
                                try? await cache.discard(session)
                                return
                            }
                            switch try await cache.commitAndRetain(session, byteCount: completed.byteCount,
                                contentType: completed.contentType, fileExtension: ext) {
                            case .retained(let entry, let lease):
                                if let writer = box, !writer.cancelled {
                                    writer.retainedLeaseID = lease
                                    writer.file.attachCommittedFile(url: entry.fileURL, totalLength: completed.byteCount)
                                } else {
                                    try? await cache.release(lease)
                                }
                                await QueuePrefetcher.keepPlaybackData(track: track)
                                await DownloadManager.shared.refreshCachedTracks()
                                onCompleted?()
                            case .deferredDiscard, .rejectedForCurrentLimit:
                                try? await cache.discard(session)
                            }
                        } catch {
                            try? await cache.discard(session)
                        }
                    }
                }
                let writer = StreamingAudioCacheWriter(file: file)
                box = writer
                return writer
            } catch {
                try? await cache.discard(session)
                return nil
            }
        } catch {
            return nil
        }
    }

    private static func fileExtension(url: URL, contentType: String?) -> String? {
        if CachingAudioResourceLoader.resourceContentType(for: url.pathExtension) != nil {
            return url.pathExtension.lowercased()
        }
        return CachingAudioResourceLoader.fileExtension(for: URL(fileURLWithPath: "/audio"), contentType: contentType)
    }

    nonisolated func receive(_ chunk: HTTPAudioDataChunk) { file.receive(chunk) }
    nonisolated func readCached(from offset: Int64, maxLength: Int) -> CachedAudioSlice? {
        file.readCached(from: offset, maxLength: maxLength)
    }
    func cancel() {
        cancelled = true
        file.cancel()
        if let lease = retainedLeaseID {
            retainedLeaseID = nil
            Task { try? await AudioCache.shared.release(lease) }
        }
    }
    deinit {
        file.cancel()
        if let lease = retainedLeaseID {
            Task { try? await AudioCache.shared.release(lease) }
        }
    }
}
