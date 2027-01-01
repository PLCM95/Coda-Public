import Foundation

@MainActor
final class StreamingAudioCacheWriter {
    /// Master switch for the segmented (multi-connection) fill. Setting
    /// it to `false` restores the single-connection sequential fill.
    nonisolated static let segmentedFillEnabled = true
    /// Segmented fill only for files larger than this; smaller files
    /// keep the sequential fill.
    private nonisolated static let segmentedFillMinimumTotalLength: Int64 = 8 * 1024 * 1024
    private nonisolated static let segmentedChunkSize: Int64 = 4 * 1024 * 1024
    private nonisolated static let sequentialChunkSize: Int64 = 2 * 1024 * 1024
    private nonisolated static let segmentedMaxConcurrency = 2

    private nonisolated let file: StreamingAudioCacheFile
    private let url: URL
    /// The cache write session and limit, for reserving budget before
    /// any fill download starts.
    private let session: AudioCacheWriteSession
    private let maximumSizeMB: Int
    private var retainedLeaseID: UUID?
    private var fillTask: Task<Void, Never>?
    private var fillWatchdog: Task<Void, Never>?
    private var fillRetryCount = 0
    private var rangeRequestsUnsupported = false
    private var cancelled = false

    private init(file: StreamingAudioCacheFile, url: URL,
                 session: AudioCacheWriteSession, maximumSizeMB: Int) {
        self.file = file
        self.url = url
        self.session = session
        self.maximumSizeMB = maximumSizeMB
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
                let writer = StreamingAudioCacheWriter(file: file, url: url, session: session, maximumSizeMB: limit)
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
    /// only while playback is actually running and not buffering
    /// (re-checked before every request launch — probe, sequential
    /// chunks and retries alike — so pausing or buffering mid-fill
    /// stops further requests without relying on the watchdog to
    /// cancel, and keeps what was already filled; chunks in flight
    /// when pausing still land,
    /// their bytes are already paid for), a validator mismatch stops the
    /// fill instead of feeding `write` a chunk that would fail the whole
    /// cache file, and each chunk downloads to a temporary file first so
    /// a server ignoring Range and returning the whole file (200) never
    /// loads it into memory — only a validated 206 of at most one chunk
    /// is read back.
    /// All file writes still funnel through the cache file's serial queue,
    /// shared with the live stream, so fills cannot race it.
    ///
    /// Segmented fill: for files over 8 MiB the missing ranges are split
    /// into 4 MiB chunks ordered nearest the (estimated) playhead first.
    /// The first request is always a small single-connection probe
    /// (256 KB, beta3's first segment size); only after it proves the
    /// server honours Range (validated 206) do the rest run with up to
    /// two low-priority connections — and only while playing without
    /// buffering, so the fill never steals bandwidth from a starving
    /// stream. Buffering mid-round stops launching altogether — the
    /// sequential path is gated the same way, it does not finish the
    /// round single-connection into a buffering stream; pausing stops
    /// launching altogether too. Any chunk answering 200, a changed
    /// validator, or
    /// 401/403/405/501 latches the whole fill off
    /// (`rangeRequestsUnsupported`); 416 parks this round without
    /// latching; 400/408/429/5xx (except 501) and network failures
    /// retry the chunk a few times with short delays, then the round
    /// is abandoned to the existing backoff retry. `segmentedFillEnabled = false` restores the plain
    /// single-connection 2 MiB sequential fill.
    /// The fill only ever writes the current track's `.part` file within
    /// its known total length, so the cache budget stays governed by
    /// `SettingsManager.effectiveAudioCacheSizeMB()`: the writer is only
    /// created under that limit, `StreamingAudioCacheFile` rejects a
    /// total length above it, and commit/enforce in `AudioCache` hold
    /// the retained cache to it. No prefetching is added here.
    func fillMissingRangesIfNeeded() {
        guard !cancelled, retainedLeaseID == nil, fillTask == nil,
              !rangeRequestsUnsupported, PlayerService.shared.isPlaying,
              !PlayerService.shared.isBuffering else { return }
        guard file.missingRangesSnapshot() != nil else { return }
        let targetURL = url
        let file = self.file
        fillTask = Task { [weak self] in
            var shouldRetry = false
            defer {
                if let self {
                    // The watchdog exits on its own once fillTask is
                    // nil; cancelling it here would also kill a pending
                    // seek re-plan it is about to trigger.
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
            do {
                while let snapshot = file.missingRangesSnapshot() {
                    try Task.checkCancellation()
                    // Reserve the whole file against the budget before
                    // downloading anything: concurrent writers must not
                    // each pass a check and together exceed the limit.
                    // No room (leased files included) means no fill.
                    guard let self,
                          await AudioCache.shared.reserveWrite(
                            self.session, totalBytes: snapshot.totalLength,
                            maximumSizeMB: self.maximumSizeMB) else { return }
                    // Pause or buffering stops the fill before the
                    // next request (the reserve above suspended, so
                    // the gate is re-read here, on the main actor);
                    // chunks already filled stay in the cache file.
                    guard PlayerService.shared.isPlaying,
                          !PlayerService.shared.isBuffering else { return }
                    if self?.cancelled == true || self?.retainedLeaseID != nil { return }
                    let segmented = Self.segmentedFillEnabled
                        && snapshot.totalLength > Self.segmentedFillMinimumTotalLength
                    let chunkSize = segmented ? Self.segmentedChunkSize : Self.sequentialChunkSize
                    var chunks = ByteRangePlanner.split(snapshot.ranges, chunkSize: chunkSize)
                    if segmented,
                       let playhead = Self.estimatedPlayheadOffset(totalLength: snapshot.totalLength) {
                        // Stable sort: equal distances keep low-offset order.
                        chunks.sort {
                            Self.distance(from: playhead, to: $0) < Self.distance(from: playhead, to: $1)
                        }
                    }
                    guard let firstChunk = chunks.first else { return }
                    // Small probe first: proving Range support must not
                    // cost a full 4 MiB download.
                    let probe: Range<Int64>
                    if segmented, firstChunk.count > 256_000 {
                        probe = firstChunk.lowerBound..<(firstChunk.lowerBound + 256_000)
                        chunks[0] = (firstChunk.lowerBound + 256_000)..<firstChunk.upperBound
                    } else {
                        probe = firstChunk
                        chunks.removeFirst()
                    }
                    var provenValidator = snapshot.validator
                    // Single-connection probe: proves Range support (and
                    // the validator) before any concurrency is allowed.
                    switch try await Self.downloadChunkWithRetry(
                        chunk: probe, url: targetURL, snapshot: snapshot,
                        expectedValidator: provenValidator) {
                    case .parked:
                        return
                    case .latchUnsupported:
                        self?.rangeRequestsUnsupported = true
                        return
                    case .filled(let range, let data, let validator):
                        guard Self.accept(range: range, data: data, validator: validator,
                                          provenValidator: &provenValidator,
                                          snapshot: snapshot, file: file) else {
                            self?.rangeRequestsUnsupported = true
                            return
                        }
                        self?.fillRetryCount = 0
                    }
                    let remaining = chunks
                    if remaining.isEmpty { continue }
                    // Buffering must not compete with the live stream:
                    // no concurrency, and the sequential tail re-gates
                    // before its first chunk, so a buffering stream
                    // gets no new request from either path.
                    let allowConcurrency = segmented
                        && PlayerService.shared.isPlaying
                        && !PlayerService.shared.isBuffering
                    switch try await Self.fillRemainingChunks(
                        remaining, url: targetURL, snapshot: snapshot,
                        provenValidator: provenValidator, file: file,
                        allowConcurrency: allowConcurrency) {
                    case .completed(let madeProgress):
                        if madeProgress { self?.fillRetryCount = 0 }
                        // A chunk may have been served short; re-snapshot
                        // and plan whatever is still missing. Every round
                        // fills at least the probe, so this terminates.
                        continue
                    case .latchUnsupported(let madeProgress):
                        if madeProgress { self?.fillRetryCount = 0 }
                        self?.rangeRequestsUnsupported = true
                        return
                    case .gateClosed(let madeProgress):
                        if madeProgress { self?.fillRetryCount = 0 }
                        return
                    case .parked(let madeProgress):
                        if madeProgress { self?.fillRetryCount = 0 }
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                PlaybackDiagnostics.note("cache fill failed \(error.localizedDescription)")
                shouldRetry = true
            }
        }
        // Watchdog: buffering or pausing mid-fill cancels in-flight
        // chunk downloads too, not just new launches, so the fill never
        // competes with a starving live stream. A playhead jump (seek)
        // also cancels and re-plans, so chunk priority re-orders around
        // the new position instead of finishing the old plan.
        let startPlayhead = Self.estimatedPlayheadOffset(
            totalLength: file.missingRangesSnapshot()?.totalLength ?? 0)
        fillWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, self.fillTask != nil else { return }
                let player = PlayerService.shared
                var replan = false
                if !player.isPlaying || player.isBuffering {
                    replan = false
                } else if let startPlayhead,
                          let total = file.missingRangesSnapshot()?.totalLength,
                          let now = Self.estimatedPlayheadOffset(totalLength: total),
                          abs(now - startPlayhead) > Self.segmentedChunkSize {
                    replan = true
                } else {
                    continue
                }
                self.fillTask?.cancel()
                if replan {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    self.fillMissingRangesIfNeeded()
                }
                return
            }
        }
    }

    /// One chunk's download result. `filled` carries the exact range the
    /// server returned (possibly shorter than asked) so the caller can
    /// check its validator against the round's proven one before the
    /// bytes reach the cache file.
    private enum FillChunkOutcome: Sendable {
        case filled(range: Range<Int64>, data: Data, validator: String?)
        /// 200, a changed validator, or 401/403/405/501: range fill
        /// cannot work against this response; latch the whole fill off.
        case latchUnsupported
        /// 416: park this round without latching; a later round may
        /// find the range satisfiable again.
        case parked
    }

    private enum FillChunkError: Error {
        /// 400/408/429/5xx (except 501): worth retrying the chunk.
        case retryableHTTP(Int)
    }

    private enum FillRoundOutcome: Sendable {
        case completed(madeProgress: Bool)
        case latchUnsupported(madeProgress: Bool)
        /// Playback paused or buffering; stop launching, keep what landed.
        case gateClosed(madeProgress: Bool)
        case parked(madeProgress: Bool)
    }

    private struct ConcurrentFillResult: Sendable {
        enum State: Sendable { case allLaunched, bufferingFallback, gateClosed, latchUnsupported, parked }
        var nextIndex: Int
        var provenValidator: String?
        var madeProgress: Bool
        var state: State
    }

    /// Whether any part of `chunk` is still missing (the live stream
    /// may have filled it while this round was planned): already-filled
    /// ranges are never re-requested.
    private nonisolated static func stillMissing(
        _ chunk: Range<Int64>, file: StreamingAudioCacheFile) -> Bool {
        guard let snapshot = file.missingRangesSnapshot() else { return false }
        return snapshot.ranges.contains {
            $0.lowerBound < chunk.upperBound && chunk.lowerBound < $0.upperBound
        }
    }

    @MainActor
    private static func playbackGate() -> (isPlaying: Bool, isBuffering: Bool) {
        (PlayerService.shared.isPlaying, PlayerService.shared.isBuffering)
    }

    /// Byte offset of the playhead estimated from progress/duration, for
    /// ordering chunks only; nil when either is unknown, in which case
    /// chunks keep low-offset-first order.
    @MainActor
    private static func estimatedPlayheadOffset(totalLength: Int64) -> Int64? {
        let player = PlayerService.shared
        guard player.duration > 0, player.progress > 0 else { return nil }
        let fraction = min(max(player.progress / player.duration, 0), 1)
        return Int64(Double(totalLength) * fraction)
    }

    private nonisolated static func distance(from offset: Int64, to range: Range<Int64>) -> Int64 {
        if offset < range.lowerBound { return range.lowerBound - offset }
        if offset >= range.upperBound { return offset - range.upperBound + 1 }
        return 0
    }

    /// Hands a validated chunk to the cache file, unless its validator
    /// disagrees with the round's proven one — feeding that to `write`
    /// would fail the whole cache file, so the caller latches instead.
    private nonisolated static func accept(range: Range<Int64>, data: Data, validator: String?,
                               provenValidator: inout String?,
                               snapshot: StreamingAudioCacheFile.MissingRangesSnapshot,
                               file: StreamingAudioCacheFile) -> Bool {
        // Cross-request splicing requires one strong validator proven
        // by the live stream and matched by every fill chunk. Missing
        // or weak validators never splice.
        guard let proven = provenValidator, let validator, proven == validator else { return false }
        file.receive(HTTPAudioDataChunk(
            data: data,
            offset: range.lowerBound,
            totalLength: snapshot.totalLength,
            contentType: snapshot.contentType,
            validator: validator
        ))
        return true
    }

    /// Fills the chunks after the probe: concurrently (at most
    /// `segmentedMaxConcurrency` connections) when allowed, otherwise
    /// one at a time. Runs off the main actor; only the gate reads hop
    /// back. Throws on a chunk failure that survived its one retry,
    /// abandoning the round to the caller's backoff retry.
    private nonisolated static func fillRemainingChunks(
        _ chunks: [Range<Int64>], url: URL,
        snapshot: StreamingAudioCacheFile.MissingRangesSnapshot,
        provenValidator: String?, file: StreamingAudioCacheFile,
        allowConcurrency: Bool
    ) async throws -> FillRoundOutcome {
        var index = 0
        var proven = provenValidator
        var madeProgress = false
        if allowConcurrency, chunks.count > 1 {
            let result = try await fillConcurrently(
                chunks, url: url, snapshot: snapshot,
                provenValidator: proven, file: file)
            index = result.nextIndex
            proven = result.provenValidator
            madeProgress = result.madeProgress
            switch result.state {
            case .parked:
                return .parked(madeProgress: madeProgress)
            case .latchUnsupported:
                return .latchUnsupported(madeProgress: madeProgress)
            case .gateClosed:
                return .gateClosed(madeProgress: madeProgress)
            case .allLaunched, .bufferingFallback:
                break
            }
        }
        // Sequential tail: the whole round when concurrency is not
        // allowed, or whatever was not launched when buffering began.
        // Gated exactly like the concurrent launches: re-read playing
        // and buffering on the main actor before every chunk, so the
        // tail never starts a request into a buffering stream and
        // never depends on the watchdog cancelling it after the fact.
        while index < chunks.count {
            try Task.checkCancellation()
            let gate = await playbackGate()
            guard gate.isPlaying, !gate.isBuffering else {
                return .gateClosed(madeProgress: madeProgress)
            }
            // The live stream may have completed the file meanwhile.
            guard file.missingRangesSnapshot() != nil else {
                return .completed(madeProgress: madeProgress)
            }
            let chunk = chunks[index]
            index += 1
            guard stillMissing(chunk, file: file) else { continue }
            switch try await downloadChunkWithRetry(
                chunk: chunk, url: url, snapshot: snapshot, expectedValidator: proven) {
            case .parked:
                return .parked(madeProgress: madeProgress)
            case .latchUnsupported:
                return .latchUnsupported(madeProgress: madeProgress)
            case .filled(let range, let data, let validator):
                guard accept(range: range, data: data, validator: validator,
                             provenValidator: &proven, snapshot: snapshot, file: file) else {
                    return .latchUnsupported(madeProgress: madeProgress)
                }
                madeProgress = true
            }
        }
        return .completed(madeProgress: madeProgress)
    }

    /// The concurrent phase. Launching is gated per chunk: pausing stops
    /// launching (in-flight chunks still land), buffering stops launching
    /// and reports `bufferingFallback`; the caller's sequential tail
    /// re-gates before launching anything, so it only continues once
    /// buffering has cleared. A latch answer cancels the rest, drains the
    /// group (accepting any already-validated chunks), and reports
    /// `latchUnsupported`. A chunk failure that survived its retry is
    /// thrown out of the group, which cancels and awaits the rest.
    private nonisolated static func fillConcurrently(
        _ chunks: [Range<Int64>], url: URL,
        snapshot: StreamingAudioCacheFile.MissingRangesSnapshot,
        provenValidator: String?, file: StreamingAudioCacheFile
    ) async throws -> ConcurrentFillResult {
        // Re-check the gate at the door: it may have closed since the
        // caller decided concurrency was allowed.
        let gate = await playbackGate()
        if !gate.isPlaying {
            return ConcurrentFillResult(nextIndex: 0, provenValidator: provenValidator,
                                        madeProgress: false, state: .gateClosed)
        }
        if gate.isBuffering {
            return ConcurrentFillResult(nextIndex: 0, provenValidator: provenValidator,
                                        madeProgress: false, state: .bufferingFallback)
        }
        return try await withThrowingTaskGroup(of: FillChunkOutcome.self) { group in
            var nextIndex = 0
            var inFlight = 0
            var proven = provenValidator
            var madeProgress = false
            var stopState: ConcurrentFillResult.State?
            var latched = false

            while nextIndex < chunks.count, inFlight < segmentedMaxConcurrency {
                let chunk = chunks[nextIndex]
                nextIndex += 1
                inFlight += 1
                group.addTask {
                    try await downloadChunkWithRetry(
                        chunk: chunk, url: url, snapshot: snapshot,
                        expectedValidator: provenValidator)
                }
            }
            while inFlight > 0 {
                let outcome: FillChunkOutcome
                do {
                    guard let next = try await group.next() else { break }
                    outcome = next
                } catch {
                    inFlight -= 1
                    // While draining after a latch, cancelled children
                    // throwing is expected; anything else abandons the
                    // round and the group cancels the rest.
                    if latched { continue }
                    throw error
                }
                inFlight -= 1
                switch outcome {
                case .parked:
                    if stopState == nil { stopState = .parked }
                case .latchUnsupported:
                    if !latched {
                        latched = true
                        group.cancelAll()
                    }
                case .filled(let range, let data, let validator):
                    if accept(range: range, data: data, validator: validator,
                              provenValidator: &proven, snapshot: snapshot, file: file) {
                        madeProgress = true
                    } else if !latched {
                        latched = true
                        group.cancelAll()
                    }
                }
                if latched { continue }
                // Refill the window, gated: never launch into a pause or
                // a buffering stream, and stop once nothing is missing.
                while stopState == nil, nextIndex < chunks.count,
                      inFlight < segmentedMaxConcurrency {
                    try Task.checkCancellation()
                    let gate = await playbackGate()
                    if !gate.isPlaying {
                        stopState = .gateClosed
                        break
                    }
                    if gate.isBuffering {
                        stopState = .bufferingFallback
                        break
                    }
                    if file.missingRangesSnapshot() == nil {
                        stopState = .allLaunched
                        nextIndex = chunks.count
                        break
                    }
                    let chunk = chunks[nextIndex]
                    nextIndex += 1
                    inFlight += 1
                    group.addTask {
                        try await downloadChunkWithRetry(
                            chunk: chunk, url: url, snapshot: snapshot,
                            expectedValidator: provenValidator)
                    }
                }
            }
            return ConcurrentFillResult(
                nextIndex: nextIndex, provenValidator: proven,
                madeProgress: madeProgress,
                state: latched ? .latchUnsupported : (stopState ?? .allLaunched))
        }
    }

    /// A few short-delay retries per chunk for network failures and
    /// retryable HTTP statuses (beta3 retries a segment several times
    /// at failures×0.12s); validation failures and latch answers are
    /// not retried here (the round's backoff retry covers the former,
    /// the latch ends the fill for the latter). Every attempt — the
    /// first launch and each retry, on the probe, sequential and
    /// concurrent paths alike — re-reads the playback gate on the
    /// main actor immediately before starting its request, so no new
    /// request starts while paused or buffering even if the gate
    /// closed after the caller checked it; the watchdog only has to
    /// cancel requests already in flight.
    private nonisolated static func downloadChunkWithRetry(
        chunk: Range<Int64>, url: URL,
        snapshot: StreamingAudioCacheFile.MissingRangesSnapshot,
        expectedValidator: String?
    ) async throws -> FillChunkOutcome {
        var attempt = 0
        while true {
            let gate = await playbackGate()
            guard gate.isPlaying, !gate.isBuffering else { throw CancellationError() }
            do {
                return try await downloadChunk(
                    chunk: chunk, url: url, snapshot: snapshot,
                    expectedValidator: expectedValidator)
            } catch let error as URLError
                where error.code == .badServerResponse || error.code == .cancelled {
                throw error
            } catch {
                attempt += 1
                guard attempt < 4 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 120_000_000)
                // The next loop iteration re-gates before relaunching.
            }
        }
    }

    /// Downloads one chunk to a temporary file and validates it exactly
    /// as the sequential fill always has: latch statuses, validator
    /// agreement, and for 206 a Content-Range inside the chunk asked for
    /// whose length matches the downloaded file byte for byte, before
    /// anything is read into memory. The temporary file is removed on
    /// every path after the download returns (latch, validation failure,
    /// cancellation); a download cancelled in flight never hands its
    /// temporary file over, so the session cleans that up itself.
    private nonisolated static func downloadChunk(
        chunk: Range<Int64>, url: URL,
        snapshot: StreamingAudioCacheFile.MissingRangesSnapshot,
        expectedValidator: String?
    ) async throws -> FillChunkOutcome {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("bytes=\(chunk.lowerBound)-\(chunk.upperBound - 1)",
                         forHTTPHeaderField: "Range")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // Download to a temporary file, not into memory: a server
        // ignoring Range answers 200 with the whole file, which must
        // never be buffered whole.
        let (temporary, response) = try await downloadLowPriority(request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 416 {
            return .parked
        }
        // Signed URL expired or method unsupported: retrying the same
        // URL cannot fix either.
        if [401, 403, 405, 501].contains(http.statusCode) {
            return .latchUnsupported
        }
        if http.statusCode == 400 || http.statusCode == 408
            || http.statusCode == 429
            || (500...599).contains(http.statusCode) {
            throw FillChunkError.retryableHTTP(http.statusCode)
        }
        let incomingValidator = HTTPAudioDataRange.strongETag(
            http.value(forHTTPHeaderField: "ETag"))
        // The validator must be the strong ETag the live stream (same
        // writer URL) already proved; a missing/weak/changed one — a
        // CDN or signature change serving different bytes — latches.
        guard let expectedValidator, incomingValidator == expectedValidator else {
            return .latchUnsupported
        }
        if http.statusCode == 206 {
            // The returned range must stay inside the chunk asked for,
            // and the downloaded file must match it exactly, before
            // anything is read into memory.
            guard let contentRange = parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                  contentRange.total == snapshot.totalLength,
                  contentRange.start == chunk.lowerBound,
                  contentRange.last >= contentRange.start,
                  contentRange.last < chunk.upperBound,
                  let fileSize = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  Int64(fileSize) == contentRange.last - contentRange.start + 1 else {
                throw URLError(.badServerResponse)
            }
            let data = try Data(contentsOf: temporary)
            guard Int64(data.count) == contentRange.last - contentRange.start + 1 else {
                throw URLError(.badServerResponse)
            }
            return .filled(
                range: contentRange.start..<(contentRange.last + 1),
                data: data,
                validator: incomingValidator)
        } else if http.statusCode == 200 {
            // Server ignored the Range header. The whole file sits in
            // the temporary download, unread; filling by ranges cannot
            // work against this server.
            return .latchUnsupported
        } else {
            throw URLError(.badServerResponse)
        }
    }

    /// Download-task wrapper so fill traffic runs at low priority and
    /// never competes with the live stream. The completion handler
    /// moves the temporary file to a name we own before resuming,
    /// because the session deletes its own temporary file on return.
    private nonisolated static func downloadLowPriority(
        _ request: URLRequest) async throws -> (URL, URLResponse) {
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: URLSessionDownloadTask?
            private var cancelled = false
            func set(_ task: URLSessionDownloadTask) {
                lock.lock()
                self.task = task
                let shouldCancel = cancelled
                lock.unlock()
                if shouldCancel { task.cancel() }
            }
            func cancel() {
                lock.lock()
                cancelled = true
                let task = self.task
                lock.unlock()
                task?.cancel()
            }
        }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = URLSession.shared.downloadTask(with: request) { temporary, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let temporary, let response else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                        return
                    }
                    let destination = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                    do {
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        continuation.resume(returning: (destination, response))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                task.priority = URLSessionTask.lowPriority
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    private nonisolated static func parseContentRange(_ header: String?) -> (start: Int64, last: Int64, total: Int64)? {
        guard let header, header.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let last = Int64(bounds[1]) else { return nil }
        return (start, last, total)
    }

    func cancel() {
        cancelled = true
        fillWatchdog?.cancel()
        fillWatchdog = nil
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
