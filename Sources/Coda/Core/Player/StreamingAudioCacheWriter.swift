import Foundation

@MainActor
final class StreamingAudioCacheWriter {
    private nonisolated let file: StreamingAudioCacheFile
    private let url: URL
    private var retainedLeaseID: UUID?
    private var fillTask: Task<Void, Never>?
    private var fillRetryCount = 0
    private var rangeRequestsUnsupported = false
    private var cancelled = false

    private init(file: StreamingAudioCacheFile, url: URL) {
        self.file = file
        self.url = url
    }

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
                    },
                    inactivityTimeout: 6,
                    onStalled: {
                        Task { @MainActor in
                            box?.fillMissingRangesIfNeeded()
                        }
                    }
                ) { result in
                    Task { @MainActor in
                        do {
                            let completed = try result.get()
                            guard SettingsManager.shared.enableAudioCache else {
                                try? await cache.discard(session)
                                return
                            }
                            let ext = fileExtension(url: url, contentType: completed.contentType,
                                                    partialFileURL: session.partialFileURL)
                            switch try await cache.commitAndRetain(session, byteCount: completed.byteCount,
                                contentType: completed.contentType, fileExtension: ext) {
                            case .retained(let entry, let lease):
                                if let writer = box, !writer.cancelled {
                                    writer.fillTask?.cancel()
                                    writer.fillTask = nil
                                    writer.retainedLeaseID = lease
                                    writer.file.attachCommittedFile(url: entry.fileURL, totalLength: completed.byteCount)
                                } else {
                                    try? await cache.release(lease)
                                }
                                await DownloadManager.shared.refreshCachedTracks()
                                onCompleted?()
                                await QueuePrefetcher.keepPlaybackData(track: track)
                            case .deferredDiscard, .rejectedForCurrentLimit:
                                try? await cache.discard(session)
                            }
                        } catch {
                            try? await cache.discard(session)
                        }
                    }
                }
                let writer = StreamingAudioCacheWriter(file: file, url: url)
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

    private static func fileExtension(url: URL, contentType: String?, partialFileURL: URL) -> String {
        if CachingAudioResourceLoader.resourceContentType(for: url.pathExtension) != nil {
            return url.pathExtension.lowercased()
        }
        if let fromContentType = CachingAudioResourceLoader.fileExtension(
            for: URL(fileURLWithPath: "/audio"), contentType: contentType) {
            return fromContentType
        }
        if let header = try? WholeFileDownload.audioHeader(of: partialFileURL),
           let sniffed = WholeFileDownload.fileExtension(header: header) {
            return sniffed
        }
        return "audio"
    }

    nonisolated func receive(_ chunk: HTTPAudioDataChunk) { file.receive(chunk) }
    nonisolated func readCached(from offset: Int64, maxLength: Int) -> CachedAudioSlice? {
        file.readCached(from: offset, maxLength: maxLength)
    }
    /// Backfills missing byte ranges when a large lossless stream stalls
    /// near the end (upstream 0.1.703), so the cache can finalize instead
    /// of sitting at ~95% forever. Conservative deviations from upstream:
    /// only while playback is actually running (checked before every
    /// chunk, so pausing mid-fill stops further requests and keeps what
    /// was already filled; the chunk in flight when pausing still lands,
    /// its bytes are already paid for), a validator mismatch stops the
    /// fill instead of feeding `write` a chunk that would fail the whole
    /// cache file, and each chunk downloads to a temporary file first so
    /// a server ignoring Range and returning the whole file (200) never
    /// loads it into memory — only a validated 206 of at most one chunk
    /// is read back.
    /// All file writes still funnel through the cache file's serial queue,
    /// shared with the live stream, so fills cannot race it.
    func fillMissingRangesIfNeeded() {
        guard !cancelled, retainedLeaseID == nil, fillTask == nil,
              !rangeRequestsUnsupported, PlayerService.shared.isPlaying else { return }
        guard file.missingRangesSnapshot() != nil else { return }
        let targetURL = url
        let file = self.file
        fillTask = Task { [weak self] in
            var shouldRetry = false
            defer {
                if let self {
                    self.fillTask = nil
                    if shouldRetry, !self.cancelled, !self.rangeRequestsUnsupported,
                       self.retainedLeaseID == nil, self.fillRetryCount < 3 {
                        self.fillRetryCount += 1
                        let attempt = self.fillRetryCount
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: UInt64(attempt * 2) * 1_000_000_000)
                            self?.fillMissingRangesIfNeeded()
                        }
                    }
                }
            }
            let chunkSize: Int64 = 2 * 1024 * 1024
            do {
                while let snapshot = file.missingRangesSnapshot(), let missing = snapshot.ranges.first {
                    try Task.checkCancellation()
                    // Pause stops the fill before the next request;
                    // chunks already filled stay in the cache file.
                    guard PlayerService.shared.isPlaying else { return }
                    let cursor = missing.lowerBound
                    let end = min(cursor + chunkSize, missing.upperBound)
                    var request = URLRequest(url: targetURL, timeoutInterval: 30)
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                    request.setValue("bytes=\(cursor)-\(end - 1)", forHTTPHeaderField: "Range")
                    request.setValue("*/*", forHTTPHeaderField: "Accept")
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    // Download to a temporary file, not into memory: a
                    // server ignoring Range answers 200 with the whole
                    // file, which must never be buffered whole.
                    let (temporary, response) = try await URLSession.shared.download(for: request)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    try Task.checkCancellation()
                    guard let http = response as? HTTPURLResponse else {
                        throw URLError(.badServerResponse)
                    }
                    // Range unsupported, or the signed URL has expired:
                    // retrying the same URL cannot fix either.
                    if [401, 403, 405, 416, 501].contains(http.statusCode) {
                        self?.rangeRequestsUnsupported = true
                        return
                    }
                    let validator = http.value(forHTTPHeaderField: "ETag")
                        ?? http.value(forHTTPHeaderField: "Last-Modified")
                        ?? snapshot.validator
                    if let existing = snapshot.validator, let incoming = validator,
                       existing != incoming {
                        self?.rangeRequestsUnsupported = true
                        return
                    }
                    if http.statusCode == 206 {
                        // The returned range must stay inside the chunk
                        // asked for, and the downloaded file must match
                        // it exactly, before anything is read into memory.
                        guard let range = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                              range.total == snapshot.totalLength,
                              range.start == cursor,
                              range.last >= range.start,
                              range.last < end,
                              let fileSize = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                              Int64(fileSize) == range.last - range.start + 1 else {
                            throw URLError(.badServerResponse)
                        }
                        let data = try Data(contentsOf: temporary)
                        guard Int64(data.count) == range.last - range.start + 1 else {
                            throw URLError(.badServerResponse)
                        }
                        file.receive(HTTPAudioDataChunk(
                            data: data,
                            offset: cursor,
                            totalLength: snapshot.totalLength,
                            contentType: snapshot.contentType,
                            validator: validator
                        ))
                        self?.fillRetryCount = 0
                    } else if http.statusCode == 200 {
                        // Server ignored the Range header. The whole file
                        // sits in the temporary download, unread; filling
                        // by ranges cannot work against this server.
                        self?.rangeRequestsUnsupported = true
                        return
                    } else {
                        throw URLError(.badServerResponse)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                PlaybackDiagnostics.note("cache fill failed \(error.localizedDescription)")
                shouldRetry = true
            }
        }
    }

    private static func parseContentRange(_ header: String?) -> (start: Int64, last: Int64, total: Int64)? {
        guard let header, header.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let last = Int64(bounds[1]) else { return nil }
        return (start, last, total)
    }

    func cancel() {
        cancelled = true
        fillTask?.cancel()
        fillTask = nil
        file.cancel()
        if let lease = retainedLeaseID {
            retainedLeaseID = nil
            Task { try? await AudioCache.shared.release(lease) }
        }
    }
    deinit {
        fillTask?.cancel()
        file.cancel()
        if let lease = retainedLeaseID {
            Task { try? await AudioCache.shared.release(lease) }
        }
    }
}
