import Foundation

struct QueuePrefetchRequest: Equatable {
    let currentTrackID: Int
    let tracks: [Track]
    let quality: String
    let pendingDownloadTrackIDs: Set<Int>
    let maxTracks: Int?
    let allowsExpensiveNetwork: Bool

    init(currentTrackID: Int, tracks: [Track], quality: String, pendingDownloadTrackIDs: Set<Int>,
         maxTracks: Int? = nil, allowsExpensiveNetwork: Bool = false) {
        self.currentTrackID = currentTrackID
        self.tracks = tracks
        self.quality = quality
        self.pendingDownloadTrackIDs = pendingDownloadTrackIDs
        self.maxTracks = maxTracks
        self.allowsExpensiveNetwork = allowsExpensiveNetwork
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentTrackID == rhs.currentTrackID && lhs.tracks == rhs.tracks
            && lhs.quality == rhs.quality
            && lhs.maxTracks == rhs.maxTracks
            && lhs.allowsExpensiveNetwork == rhs.allowsExpensiveNetwork
    }
}

/// Where one upcoming song can be fetched from.
struct QueuePrefetchSource {
    let url: URL
    let servedQuality: String?
    /// Zero when the server did not say.
    let byteCount: Int64
    let fileExtension: String?
    /// The source the cache records, as playback records it.
    var cacheSource: AudioCacheSource = .netease
    var servedBitrate: Int? = nil
    /// The source and goal the cache records with the file.
    var origin = AudioCacheOrigin()
    /// Which source served this address, so a slow transfer can exclude
    /// it and ask the others. Nil when unknown (test fixtures).
    var sourceID: AudioSourceID? = nil
}

/// Fills the song cache with the next few songs while the network is free, so
/// the queue keeps playing when it is not. One bounded worker; every await is
/// followed by a generation check so a late answer cannot start work for a
/// replaced queue or account.
@MainActor
final class QueuePrefetcher {
    typealias Resolver = (Track, String) async throws -> QueuePrefetchSource?
    typealias ExcludingResolver = (Track, String, Set<AudioSourceID>) async throws -> QueuePrefetchSource?
    typealias Downloader = (URLRequest) async throws -> (URL, URLResponse)
    private let cache: AudioCache
    private let resolver: Resolver
    private let excludingResolver: ExcludingResolver?
    private let download: Downloader
    private let cacheLimitMB: () async -> Int
    private let isDownloaded: @MainActor (Int) -> Bool
    private let completion: (Track) async -> Void
    private let limits: PrefetchLimits
    private var request: QueuePrefetchRequest?
    private var generation = 0
    private var worker: Task<Void, Never>?
    /// Identifies the current worker across a gate-cancel restart, where the
    /// generation (and request) deliberately stay the same.
    private var workerSequence = 0
    private var activeWorkerID: Int?
    /// The gate reopened while a gate-cancelled worker was still unwinding;
    /// start its replacement only once it has actually exited, so the same
    /// song is never downloaded twice at once.
    private var resumeAfterWorkerExit = false
    /// The worker a gate close cancelled, while it is still unwinding.
    private var gateCancelledWorkerID: Int?
    /// The network transfer in flight, if any. Only this phase yields when
    /// the download gate closes: resolving an address is cheap and a
    /// finished download being decrypted uses no bandwidth.
    private var downloading: (workerID: Int, trackID: Int)?
    private var pendingDownloadTrackIDs: Set<Int> = []
    private var windowBytes: Int64 = 0
    private var visitedTrackIDs: Set<Int> = []
    private var windowStopped = false
    /// Buffering holds the window: no new song is started, but nothing is
    /// thrown away either, so a seek or a song change does not restart it.
    /// Two stages: `resolveHeld` gates asking the sources for an address,
    /// `held` gates the download itself, so an address can be ready the
    /// moment the current song is buffered far enough to share bandwidth.
    private var held = false
    private var resolveHeld = false
    private var resolutions: [ResolutionKey: Resolution] = [:]
    private(set) var completedTrackIDs: [Int] = []

    private struct ResolutionKey: Hashable {
        let trackID: Int
        let quality: String
        var excluded: String = ""
    }

    /// One song's answer from the sources, shared by every worker that asks
    /// for it. A resolve races several scripts and platforms at once; one
    /// cut short by a seek, a song change or buffering would otherwise start
    /// over from scratch.
    private enum Resolution {
        case running(Task<QueuePrefetchSource?, Error>)
        case finished(QueuePrefetchSource?, at: TimeInterval)
    }

    /// How long an answer is reused. A stream address expires, so a found one
    /// is kept briefly; a song no source can prefetch is not asked again soon.
    static let foundLifetime: TimeInterval = 3 * 60
    static let missingLifetime: TimeInterval = 10 * 60

    init(cache: AudioCache = .shared, limits: PrefetchLimits = .init(),
         cacheLimitMB: @escaping () async -> Int = { await SettingsManager.shared.effectiveAudioCacheSizeMB() },
         isDownloaded: @escaping @MainActor (Int) -> Bool = { DownloadManager.shared.isDownloaded(trackID: $0) },
         resolver: @escaping Resolver = QueuePrefetcher.resolveSongURL,
         excludingResolver: ExcludingResolver? = QueuePrefetcher.resolveSongURLExcluding,
         download: @escaping Downloader = QueuePrefetcher.downloadLowPriority,
         completion: @escaping (Track) async -> Void = QueuePrefetcher.keepPlaybackData) {
        self.cache = cache
        self.limits = limits
        self.cacheLimitMB = cacheLimitMB
        self.isDownloaded = isDownloaded
        self.resolver = resolver
        self.excludingResolver = excludingResolver
        self.download = download
        self.completion = completion
    }

    /// Prefetch yields to playback: a background-service-type session and a
    /// low task priority, so the playing stream wins the bandwidth. The
    /// completion-handler form is used to get the task handle for priority;
    /// its temporary file is moved out before the handler returns.
    private static let lowPrioritySession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .background
        return URLSession(configuration: configuration)
    }()

    /// URLSession task priority for prefetch transfers (0...1): playback wins.
    private static let downloadTaskPriority: Float = 0.1

    static func downloadLowPriority(_ request: URLRequest) async throws -> (URL, URLResponse) {
        // Keyed requests go through the resumable transfer: partial bytes
        // survive cancellation and the speed watchdog can trip.
        if let key = request.value(forHTTPHeaderField: "X-Coda-Prefetch-Key") {
            var stripped = request
            stripped.setValue(nil, forHTTPHeaderField: "X-Coda-Prefetch-Key")
            let expected = request.value(forHTTPHeaderField: "X-Coda-Prefetch-Bytes")
                .flatMap(Int64.init) ?? 0
            stripped.setValue(nil, forHTTPHeaderField: "X-Coda-Prefetch-Bytes")
            return try await PrefetchTransfer(request: stripped, key: key,
                                              expectedBytes: expected).run()
        }
        let taskBox = PrefetchTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = lowPrioritySession.downloadTask(with: request) { url, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let url, let response else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                        return
                    }
                    let kept = TemporaryFiles.scratchFileURL()
                    do {
                        try FileManager.default.moveItem(at: url, to: kept)
                        continuation.resume(returning: (kept, response))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                task.priority = Self.downloadTaskPriority
                if taskBox.install(task), !Task.isCancelled { task.resume() } else { task.cancel() }
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    /// Fill the cache ahead of time when the network permits (unmetered by default,
    /// or cellular when explicitly enabled by the user) and Low Power Mode is off.
    nonisolated static func permits(network: DownloadNetworkState, lowPower: Bool, allowsExpensive: Bool = false) -> Bool {
        network.connected && (allowsExpensive || !network.expensive) && !network.constrained && !lowPower
    }

    /// - Parameters:
    ///   - held: the download gate is closed (buffering, current song not
    ///     buffered far enough, or low water). Closing it also cancels a
    ///     transfer already in flight, so prefetch yields the bandwidth at
    ///     once instead of finishing the song it started; the window keeps
    ///     its place and accounting, and the interrupted song is fetched
    ///     again when the gate reopens. Cancelling (rather than suspending
    ///     the URLSession task) is the steadier yield: a suspended task
    ///     holds its connection, may be failed by the server during a long
    ///     hold, and would need the task handle plumbed through the
    ///     downloader seam; the cost is re-downloading the partial song,
    ///     whose address is still cached from the first attempt.
    ///   - resolveHeld: the resolve gate is closed; not even addresses are
    ///     asked for yet. Nil (the default) follows `held`, so a plain
    ///     buffering hold stops resolving too; pass it explicitly to let
    ///     addresses be resolved while downloads wait.
    func update(_ next: QueuePrefetchRequest?, held: Bool = false, resolveHeld: Bool? = nil) {
        let resolveHeld = resolveHeld ?? held
        // Pending explicit downloads are handled by the background session.
        let pending = next?.pendingDownloadTrackIDs ?? []
        let pendingChanged = pending != pendingDownloadTrackIDs
        pendingDownloadTrackIDs = pending
        let released = (self.held && !held) || (self.resolveHeld && !resolveHeld)
        let downloadGateClosed = !self.held && held
        self.held = held
        self.resolveHeld = resolveHeld
        if next == request {
            if downloadGateClosed { cancelDownloadForGate() }
            // An active worker rechecks eligibility after its current song.
            // An idle window resumes with its original byte/track accounting.
            // A worker still unwinding from a gate cancel is replaced by
            // `workerDidExit` once it is gone, never overlapped.
            if pendingChanged || released, let next, !windowStopped, !resolveHeld {
                if worker == nil { startWorker(next) }
                else if released, gateCancelledWorkerID == activeWorkerID {
                    resumeAfterWorkerExit = true
                }
            }
            return
        }
        cancel()
        request = next
        completedTrackIDs = []
        windowBytes = 0
        visitedTrackIDs = next.map { Set([$0.currentTrackID]) } ?? []
        windowStopped = false
        guard let next else { return }
        forgetResolutions(keeping: Set(next.tracks.map(\.id)), quality: next.quality)
        guard !resolveHeld else { return }
        startWorker(next)
    }

    func cancel() {
        generation += 1
        request = nil
        worker?.cancel()
        worker = nil
        activeWorkerID = nil
        resumeAfterWorkerExit = false
        gateCancelledWorkerID = nil
        downloading = nil
    }

    /// The download gate just closed on the same window: stop the transfer
    /// in flight and un-visit its song so reopening fetches it again. The
    /// request, byte accounting and completed songs all stay; the resolved
    /// address stays cached, so the retry does not ask the sources again.
    private func cancelDownloadForGate() {
        resumeAfterWorkerExit = false
        guard let downloading, let worker else { return }
        gateCancelledWorkerID = downloading.workerID
        visitedTrackIDs.remove(downloading.trackID)
        PlaybackDiagnostics.note("prefetch download yield track=\(downloading.trackID) gate closed")
        worker.cancel()
    }

    private func startWorker(_ request: QueuePrefetchRequest) {
        let ticket = generation
        workerSequence += 1
        let workerID = workerSequence
        activeWorkerID = workerID
        worker = Task { [weak self] in
            guard let self else { return }
            await self.run(request, ticket: ticket, workerID: workerID)
            self.workerDidExit(workerID)
        }
    }

    private func workerDidExit(_ workerID: Int) {
        guard activeWorkerID == workerID else { return }
        activeWorkerID = nil
        worker = nil
        if gateCancelledWorkerID == workerID { gateCancelledWorkerID = nil }
        if downloading?.workerID == workerID { downloading = nil }
        guard resumeAfterWorkerExit else { return }
        resumeAfterWorkerExit = false
        guard let request, !held, !resolveHeld, !windowStopped else { return }
        startWorker(request)
    }

    private func isCurrent(_ ticket: Int) -> Bool { ticket == generation && !Task.isCancelled }

    /// The song's answer: a recent one, the one already being asked for, or a
    /// new resolve that outlives the worker that started it.
    private func resolve(_ track: Track, quality: String,
                         excluding excluded: Set<AudioSourceID> = []) async throws -> QueuePrefetchSource? {
        let key = ResolutionKey(trackID: track.id, quality: quality,
                                excluded: excluded.map(\.rawValue).sorted().joined(separator: ","))
        let now = ProcessInfo.processInfo.systemUptime
        let task: Task<QueuePrefetchSource?, Error>
        switch resolutions[key] {
        case .finished(let source, let time)?
            where now - time < (source == nil ? Self.missingLifetime : Self.foundLifetime):
            return source
        case .running(let running)?:
            task = running
        default:
            let resolver = resolver
            let excludingResolver = excludingResolver
            task = Task {
                if !excluded.isEmpty, let excludingResolver {
                    return try await excludingResolver(track, quality, excluded)
                }
                return try await resolver(track, quality)
            }
            resolutions[key] = .running(task)
        }
        do {
            let source = try await task.value
            if case .running(let running)? = resolutions[key], running == task {
                resolutions[key] = .finished(source, at: ProcessInfo.processInfo.systemUptime)
            }
            return source
        } catch {
            // A cancelled worker leaves the shared answer running for its
            // replacement; only a failed answer itself is forgotten.
            if case .running(let running)? = resolutions[key], running == task, !Task.isCancelled {
                resolutions[key] = nil
            }
            throw error
        }
    }

    /// An address that failed to download is not offered again.
    private func forgetResolution(of trackID: Int, quality: String,
                                  excluding excluded: Set<AudioSourceID> = []) {
        let key = ResolutionKey(trackID: trackID, quality: quality,
                                excluded: excluded.map(\.rawValue).sorted().joined(separator: ","))
        resolutions[key] = nil
    }

    /// One tier below `quality`, for the slow-CDN downgrade. Spatial and
    /// master tiers step down to lossless, lossless to exhigh, and so on.
    static func downgradedQuality(_ quality: String) -> String? {
        switch AudioQuality(rawValue: quality) {
        case .jymaster, .sky, .jyeffect, .hires: return AudioQuality.lossless.rawValue
        case .lossless: return AudioQuality.exhigh.rawValue
        case .exhigh: return AudioQuality.higher.rawValue
        case .higher: return AudioQuality.standard.rawValue
        case .standard, nil: return nil
        }
    }

    /// Drops the answers for songs that left the window, stopping those
    /// still being asked for: the queue moved on without them.
    private func forgetResolutions(keeping trackIDs: Set<Int>, quality: String) {
        for (key, resolution) in resolutions where !trackIDs.contains(key.trackID) || key.quality != quality {
            if case .running(let task) = resolution { task.cancel() }
            resolutions[key] = nil
        }
    }

    private func run(_ request: QueuePrefetchRequest, ticket: Int, workerID: Int) async {
        var effectiveLimits = limits
        if let maxTracks = request.maxTracks {
            effectiveLimits.tracks = max(0, maxTracks)
        }
        let tracks = effectiveLimits.window(request.tracks)
        while let track = tracks.first(where: { !visitedTrackIDs.contains($0.id) && !pendingDownloadTrackIDs.contains($0.id) }) {
            guard isCurrent(ticket) else { return }
            if isDownloaded(track.id) { visitedTrackIDs.insert(track.id); continue }
            do {
                if let cached = try await cache.entry(for: track.id, goal: Self.goal(request.quality)) {
                    guard isCurrent(ticket) else { return }
                    guard cached.metadata.byteCount <= limits.bytes - windowBytes else { windowStopped = true; return }
                    visitedTrackIDs.insert(track.id)
                    windowBytes += cached.metadata.byteCount
                    continue
                }
                guard isCurrent(ticket) else { return }
                // Resolve gate: wait for the release (`update`); the song is
                // not visited yet, so the resumed worker picks it up again.
                guard !resolveHeld else { return }
                switch try await fetch(track, request: request, ticket: ticket, workerID: workerID) {
                case .stored(let stored):
                    windowBytes += stored
                    await completion(track)
                    if isCurrent(ticket) { completedTrackIDs.append(track.id) }
                case .skipped:
                    continue
                case .windowStopped:
                    windowStopped = true
                    return
                case .held:
                    return
                }
            } catch {
                // A gate-cancelled (or replaced) worker returns here with its
                // song already un-visited by `cancelDownloadForGate`, so the
                // reopened gate fetches it again. Any other failure consumes
                // the song's slot: leaving it unvisited would reselect it
                // immediately and spin on the same error and log line.
                guard isCurrent(ticket) else { return }
                visitedTrackIDs.insert(track.id)
                PlaybackDiagnostics.note("prefetch download stop track=\(track.id) \(PlaybackFailure.describe(error))")
                // Network trouble ends this window rather than retrying on a
                // playback timer; an unavailable song only consumes its slot.
                if error is URLError { windowStopped = true; return }
            }
        }
    }

    private enum FetchOutcome {
        case stored(Int64)
        case skipped
        case windowStopped
        case held
    }

    /// One song, with the slow-CDN ladder: the first transfer that trips
    /// the watchdog (see `PrefetchTransfer`) excludes its source and asks
    /// the others at the same tier; a second slow transfer downgrades one
    /// tier and asks again. Partial bytes are kept on disk keyed by song
    /// and tier, so every retry — and a later window or gate reopening —
    /// resumes instead of starting over. A song that is still slow after
    /// the ladder consumes its slot like any other failure.
    private func fetch(_ track: Track, request: QueuePrefetchRequest,
                       ticket: Int, workerID: Int) async throws -> FetchOutcome {
        var quality = request.quality
        var excluded: Set<AudioSourceID> = []
        var slowTrips = 0
        while true {
            guard let source = try await resolve(track, quality: quality, excluding: excluded) else {
                visitedTrackIDs.insert(track.id)
                return .skipped
            }
            guard isCurrent(ticket) else { return .held }
            // A better copy is already cached: nothing to fetch. Every
            // skip below marks the song visited, or the loop would pick
            // the same song again at once, forever.
            guard try await cache.keeps(trackID: track.id, served: source.servedQuality) else {
                visitedTrackIDs.insert(track.id)
                return .skipped
            }
            guard isCurrent(ticket) else { return .held }
            // Became an explicit download meanwhile: leave it unvisited
            // (the loop predicate excludes pending songs, so this still
            // makes progress) and pick it up if that download is dropped.
            guard !pendingDownloadTrackIDs.contains(track.id) else { return .skipped }
            let limitMB = await cacheLimitMB()
            guard isCurrent(ticket) else { return .held }
            // A song the cache could never hold is skipped; one the window
            // has no room for ends the window.
            guard CachingAudioResourceLoader.canCache(contentLength: max(source.byteCount, 1), maximumSizeMB: limitMB) else {
                visitedTrackIDs.insert(track.id)
                return .skipped
            }
            guard source.byteCount <= limits.bytes - windowBytes else { return .windowStopped }
            // Download gate: the address is cached for a few minutes, so
            // waiting here costs nothing when the gate opens.
            guard !held else { return .held }
            visitedTrackIDs.insert(track.id)
            PlaybackDiagnostics.note("prefetch download start track=\(track.id) quality=\(quality)"
                + (excluded.isEmpty ? "" : " excluding=\(excluded.map(\.rawValue).sorted())"))
            do {
                let stored = try await store(source, track: track, quality: quality, limitMB: limitMB,
                                             allowsExpensiveNetwork: request.allowsExpensiveNetwork,
                                             ticket: ticket, workerID: workerID)
                guard isCurrent(ticket) else { return .held }
                guard let stored else {
                    PlaybackDiagnostics.note("prefetch download stop track=\(track.id) not kept")
                    return .skipped
                }
                PlaybackDiagnostics.note("prefetch download complete track=\(track.id) bytes=\(stored)")
                return .stored(stored)
            } catch let slow as PrefetchSlowError {
                guard isCurrent(ticket) else { throw slow }
                slowTrips += 1
                forgetResolution(of: track.id, quality: quality, excluding: excluded)
                PlaybackDiagnostics.note("prefetch slow track=\(track.id) source=\(source.sourceID?.rawValue ?? "?") "
                    + "bytes=\(slow.bytes) in \(Int(slow.seconds))s trip=\(slowTrips)")
                if slowTrips == 1 {
                    // Switch source at the same tier.
                    if let sourceID = source.sourceID { excluded.insert(sourceID) }
                    continue
                }
                if slowTrips == 2, let downgraded = Self.downgradedQuality(quality) {
                    // Downgrade one tier; the slow source stays excluded.
                    quality = downgraded
                    PlaybackDiagnostics.note("prefetch downgrade track=\(track.id) to=\(quality)")
                    continue
                }
                throw slow
            } catch {
                if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    forgetResolution(of: track.id, quality: quality, excluding: excluded)
                }
                throw error
            }
        }
    }

    /// Downloads one song into the cache. Returns its byte count, or nil when
    /// the cache would not keep it: too large for the limit, cleared meanwhile,
    /// or of a type it cannot name.
    private func store(_ source: QueuePrefetchSource, track: Track, quality: String, limitMB: Int,
                       allowsExpensiveNetwork: Bool, ticket: Int, workerID: Int) async throws -> Int64? {
        let fileManager = FileManager.default
        let temporary: URL
        let contentType: String?
        var decryptedExtension: String?
        if source.url.isFileURL {
            // A decrypted copy is already on disk; the cache keeps its own,
            // since the decrypted copies are pruned on their own schedule.
            temporary = TemporaryFiles.scratchFileURL()
            try fileManager.copyItem(at: source.url, to: temporary)
            contentType = nil
        } else {
            let lock = try ContentDecryption.fileLock(for: source.url)
            let remoteURL = ContentDecryption.remote(source.url)
            var urlRequest = URLRequest(url: NeteaseCDNHost.preferred(for: remoteURL))
            // Partial-resume identity for the default downloader: partial
            // bytes are kept per song+tier across restarts, gate holds and
            // source switches. Injected downloaders ignore these headers.
            urlRequest.setValue("\(track.id)|\(quality)|\(source.servedQuality ?? "")",
                                forHTTPHeaderField: "X-Coda-Prefetch-Key")
            if source.byteCount > 0 {
                urlRequest.setValue("\(source.byteCount)", forHTTPHeaderField: "X-Coda-Prefetch-Bytes")
            }
            urlRequest.allowsExpensiveNetworkAccess = allowsExpensiveNetwork
            urlRequest.allowsConstrainedNetworkAccess = false
            if lock != nil {
                urlRequest.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
                for (field, value) in EncryptedAudio.downloadHeaders(for: remoteURL) {
                    urlRequest.setValue(value, forHTTPHeaderField: field)
                }
            }
            downloading = (workerID: workerID, trackID: track.id)
            let downloaded: URL
            let response: URLResponse
            do {
                (downloaded, response) = try await downloadWithFailover(urlRequest, ticket: ticket)
            } catch {
                if downloading?.workerID == workerID { downloading = nil }
                throw error
            }
            if downloading?.workerID == workerID { downloading = nil }
            let http = response as? HTTPURLResponse
            guard let http, (200..<300).contains(http.statusCode) else {
                try? fileManager.removeItem(at: downloaded)
                throw URLError(.badServerResponse)
            }
            if let lock {
                defer { try? fileManager.removeItem(at: downloaded) }
                let plain = TemporaryFiles.scratchFileURL()
                let decrypt = Task.detached(priority: .utility) { try lock.decryptFile(downloaded, to: plain) }
                let container = try await withTaskCancellationHandler { try await decrypt.value } onCancel: { decrypt.cancel() }
                temporary = plain
                decryptedExtension = container.fileExtension
                contentType = nil
            } else {
                temporary = downloaded
                contentType = http.mimeType ?? http.value(forHTTPHeaderField: "Content-Type")
            }
        }
        var kept = false
        defer { if !kept { try? fileManager.removeItem(at: temporary) } }
        guard isCurrent(ticket) else { return nil }
        let byteCount = Int64((try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard byteCount > 0 else { throw URLError(.zeroByteResource) }
        guard CachingAudioResourceLoader.canCache(contentLength: byteCount, maximumSizeMB: limitMB) else { return nil }
        let fileExtension = decryptedExtension.flatMap({ Self.sanitized($0) })
            ?? source.fileExtension.flatMap({ Self.sanitized($0) })
            ?? CachingAudioResourceLoader.fileExtension(for: source.url, contentType: contentType)
            ?? (try? WholeFileDownload.audioHeader(of: temporary)).flatMap(WholeFileDownload.fileExtension(header:))
            ?? "audio"
        let session = try await cache.beginWrite(trackID: track.id, requestedQuality: quality, servedQuality: source.servedQuality,
                                                 source: source.cacheSource, servedBitrate: source.servedBitrate,
                                                 origin: source.origin, fileExtension: fileExtension, maximumSizeMB: limitMB)
        do {
            try fileManager.removeItem(at: session.partialFileURL)
            try fileManager.moveItem(at: temporary, to: session.partialFileURL)
            kept = true
        } catch {
            try? await cache.discard(session)
            throw error
        }
        switch try await cache.commitAndRetain(session, byteCount: byteCount, contentType: contentType) {
        case .retained(_, let lease):
            try? await cache.release(lease)
            return byteCount
        case .deferredDiscard, .rejectedForCurrentLimit:
            try? await cache.discard(session)
            return nil
        }
    }

    private func downloadWithFailover(_ request: URLRequest, ticket: Int, canRetry: Bool = true) async throws -> (URL, URLResponse) {
        do {
            let result = try await download(request)
            if let url = result.1.url { NeteaseCDNHost.markReachable(url) }
            return result
        } catch {
            // The async download API does not expose the response on failure.
            // A timeout could be mid-body, so only report definite connection
            // failures here rather than poisoning a host that already answered.
            guard isCurrent(ticket), (error as NSError).code != NSURLErrorTimedOut,
                  let url = request.url,
                  let twin = NeteaseCDNHost.failover(from: url, after: error), canRetry else { throw error }
            var retry = request
            retry.url = twin
            return try await downloadWithFailover(retry, ticket: ticket, canRetry: false)
        }
    }

    private static func sanitized(_ fileExtension: String) -> String? {
        let value = fileExtension.lowercased()
        guard !value.isEmpty, value.count <= 10, value.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) else { return nil }
        return CachingAudioResourceLoader.resourceContentType(for: value) == nil ? nil : value
    }

    /// The stream playback would choose for the song (`PlaybackSourceResolver`).
    /// A Qishui winner only warms its header (inside the resolve) and is
    /// not downloaded into the cache. Trial fragments are left
    /// to playback, which knows how to fall back. An encrypted custom-source
    /// file arrives as its decrypted local copy, which the cache takes as it is.
    static func resolveSongURL(track: Track, quality: String) async throws -> QueuePrefetchSource? {
        try await resolveSongURL(track: track, quality: quality, excluding: [])
    }

    static func resolveSongURLExcluding(track: Track, quality: String,
                                        excluding excluded: Set<AudioSourceID>) async throws -> QueuePrefetchSource? {
        try await resolveSongURL(track: track, quality: quality, excluding: excluded)
    }

    private static func resolveSongURL(track: Track, quality: String,
                                       excluding excluded: Set<AudioSourceID>) async throws -> QueuePrefetchSource? {
        await MainActor.run { PlatformCatalogStore.shared.restore(track) }
        // Behind playback in the custom sources' queue (`CustomSourcePriority`).
        // The goal carries the requested tier so a downgrade really asks
        // for the lower tier instead of climbing back to the preferred one.
        // Only a downgraded tier overrides the goal; the ordinary request
        // keeps the exact playback goal (spatial preference included).
        let goalOverride: QualityRace.Goal? = await MainActor.run {
            quality == SettingsManager.shared.preferredPlaybackQuality.rawValue
                ? nil
                : QualityRace.Goal(wanted: AudioQuality(rawValue: quality) ?? .exhigh, strict: true)
        }
        let resolution = await CustomSourcePriority.$current.withValue(.prefetch) {
            await PlaybackSourceResolver.resolve(track, excluding: excluded, purpose: .prefetch,
                                                 goalOverride: goalOverride)
        }
        // Qishui: header already warmed by the resolve; prefetch never
        // downloads the whole encrypted file into the cache.
        if let resolvedURL = resolution.external?.url ?? resolution.url,
           ContentDecryption.scheme(of: resolvedURL) == .qishui {
            return nil
        }
        if let source = resolution.external {
            let byteCount = source.url.isFileURL
                ? Int64((try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) : 0
            return .init(url: source.url, servedQuality: source.quality?.rawValue, byteCount: byteCount,
                         fileExtension: source.url.pathExtension.isEmpty ? nil : source.url.pathExtension,
                         cacheSource: .external(source.displayName), servedBitrate: source.bitrate,
                         origin: AudioCacheOrigin(sourceID: source.id, pin: source.pin, bestFor: Self.goal(quality)),
                         sourceID: source.id)
        }
        guard let data = resolution.data, !resolution.isTrial, let url = resolution.url else { return nil }
        let byteCount = url.isFileURL
            ? Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            : Int64(max(data.size, 0))
        let ext = url.isFileURL && !url.pathExtension.isEmpty ? url.pathExtension : data.type
        return .init(url: url, servedQuality: data.level, byteCount: byteCount, fileExtension: ext,
                     cacheSource: .netease, servedBitrate: data.br > 0 ? data.br : nil,
                     origin: AudioCacheOrigin(bestFor: Self.goal(quality)),
                     sourceID: AudioSourceID(platform: track.provider))
    }

    /// The goal prefetch fills the cache for: the playback goal, at the
    /// request's tier. Prefetch runs only while "always highest" is off.
    static func goal(_ quality: String) -> QualityRace.Goal {
        var goal = QualityRace.Goal.current
        if let wanted = AudioQuality(rawValue: quality) { goal.wanted = wanted }
        return goal
    }

    /// Track metadata and artwork a cached song shows offline, like a download.
    static func keepPlaybackData(track: Track) async {
        await OfflineMetadataStore.shared.keepPlaybackData(track: track, scope: DownloadManager.scope)
        await DownloadManager.shared.refreshCachedTracks()
    }
}

/// A prefetch transfer tripped the speed watchdog: the CDN node is
/// delivering far below realtime, so waiting would take minutes. Partial
/// bytes stay on disk for the retry.
struct PrefetchSlowError: Error {
    let bytes: Int64
    let seconds: Double
}

/// Resumable prefetch download with a speed watchdog.
///
/// Bytes append to a `.part` file keyed by song+tier under Caches, with a
/// sidecar recording the total length and ETag. A later attempt — gate
/// reopening, a new window, a source switch at the same tier — sends
/// `Range`/`If-Range` and appends only on a verified `206`; a `200`
/// restarts from zero (appending a full body would corrupt the file),
/// and a `416` with a complete partial finalizes it. The watchdog trips
/// when, after a grace period, throughput stays below a floor or no data
/// arrives at all, so a hung CDN node costs seconds, not minutes.
private final class PrefetchTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let key: String
    private let expectedBytes: Int64
    private let partialURL: URL
    private let metadataURL: URL
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var response: HTTPURLResponse?
    private var existingBytes: Int64 = 0
    private var receivedBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var beganAt = ProcessInfo.processInfo.systemUptime
    private var lastDataAt = ProcessInfo.processInfo.systemUptime
    private var slowTripped = false
    private var cancelled = false
    private var finished = false
    private var watchdog: DispatchSourceTimer?

    /// Grace before the watchdog judges throughput, the floor it must
    /// beat, and the no-data stall that trips it outright.
    private static let graceSeconds: Double = 15
    private static let floorBytesPerSecond: Double = 48 * 1024
    private static let stallSeconds: Double = 12

    init(request: URLRequest, key: String, expectedBytes: Int64) {
        self.request = request
        self.key = key
        self.expectedBytes = expectedBytes
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodaPrefetchPartial", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = Self.stableName(for: key)
        partialURL = directory.appendingPathComponent("\(name).part")
        metadataURL = directory.appendingPathComponent("\(name).json")
        super.init()
        Self.prunePartials(in: directory)
    }

    private static func stableName(for key: String) -> String {
        // FNV-1a: stable across launches, no crypto needed for a filename.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    private static func prunePartials(in directory: URL) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let modified, modified < cutoff { try? manager.removeItem(at: file) }
        }
    }

    private struct Metadata: Codable {
        var totalBytes: Int64
        var eTag: String?
    }

    private func loadMetadata() -> Metadata? {
        guard let data = try? Data(contentsOf: metadataURL) else { return nil }
        return try? JSONDecoder().decode(Metadata.self, from: data)
    }

    private func saveMetadata(total: Int64, eTag: String?) {
        let metadata = Metadata(totalBytes: total, eTag: eTag)
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: metadataURL)
        }
    }

    func run() async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                let alreadyCancelled = cancelled
                lock.unlock()
                if alreadyCancelled {
                    finish(.failure(CancellationError()))
                    return
                }
                start()
            }
        } onCancel: {
            cancel()
        }
    }

    private func start() {
        lock.lock()
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            finish(.failure(CancellationError()))
            return
        }
        var request = request
        let manager = FileManager.default
        existingBytes = Int64((try? partialURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        let metadata = loadMetadata()
        if let metadata, metadata.totalBytes > 0 { totalBytes = metadata.totalBytes }
        if expectedBytes > 0, totalBytes == 0 { totalBytes = expectedBytes }
        // The source now reports a different total than the partial was
        // fetched under: a different encode, whose bytes must not be
        // appended to. Start clean.
        if existingBytes > 0, let metadata, metadata.totalBytes > 0,
           expectedBytes > 0, expectedBytes != metadata.totalBytes {
            truncatePartial()
            existingBytes = 0
            totalBytes = expectedBytes
        }
        // A partial at or past the known total cannot be appended to;
        // the Range request below answers 416 and finalizes, or the
        // server disagrees and we restart clean.
        if existingBytes > 0 {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            if let eTag = metadata?.eTag {
                request.setValue(eTag, forHTTPHeaderField: "If-Range")
            }
        }
        if !manager.fileExists(atPath: partialURL.path) {
            manager.createFile(atPath: partialURL.path, contents: nil)
        }
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .background
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        lock.lock()
        self.session = session
        let dataTask = session.dataTask(with: request)
        dataTask.priority = 0.1
        task = dataTask
        beganAt = ProcessInfo.processInfo.systemUptime
        lastDataAt = beganAt
        lock.unlock()
        startWatchdog()
        dataTask.resume()
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "wow.caicai.coda.prefetch-watchdog"))
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        watchdog = timer
        timer.resume()
    }

    private func watchdogTick() {
        lock.lock()
        let done = finished
        let elapsed = ProcessInfo.processInfo.systemUptime - beganAt
        let received = receivedBytes
        let stalled = ProcessInfo.processInfo.systemUptime - lastDataAt
        let nearComplete = totalBytes > 0 && existingBytes + received >= totalBytes - 512 * 1024
        let task = task
        lock.unlock()
        guard !done, !nearComplete, elapsed >= Self.graceSeconds else { return }
        let rate = Double(received) / max(elapsed, 1)
        guard rate < Self.floorBytesPerSecond || stalled >= Self.stallSeconds else { return }
        lock.lock()
        slowTripped = true
        lock.unlock()
        task?.cancel()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        lock.lock()
        self.response = http
        lock.unlock()
        switch http.statusCode {
        case 206:
            // Append only when the range starts exactly where we left off.
            let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let start = Self.contentRangeStart(range)
            guard start == existingBytes else {
                completionHandler(.cancel)
                truncatePartial()
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            if let total = Self.contentRangeTotal(range) { totalBytes = total }
            openHandle(append: true)
            saveMetadata(total: totalBytes, eTag: http.value(forHTTPHeaderField: "ETag"))
            completionHandler(.allow)
        case 200:
            // Full body: restart from zero rather than append.
            if http.expectedContentLength > 0 { totalBytes = http.expectedContentLength }
            truncatePartial()
            existingBytes = 0
            openHandle(append: false)
            saveMetadata(total: totalBytes, eTag: http.value(forHTTPHeaderField: "ETag"))
            completionHandler(.allow)
        case 416:
            completionHandler(.cancel)
            let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            if let total = Self.contentRangeTotal(range), existingBytes >= total, total > 0 {
                totalBytes = total
                finishSuccess(http)
            } else {
                truncatePartial()
                finish(.failure(URLError(.badServerResponse)))
            }
        default:
            // Let the caller see the refusal status; no body is kept.
            completionHandler(.cancel)
            let empty = TemporaryFiles.scratchFileURL()
            FileManager.default.createFile(atPath: empty.path, contents: nil)
            finish(.success((empty, http)))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        receivedBytes += Int64(data.count)
        lastDataAt = ProcessInfo.processInfo.systemUptime
        let handle = handle
        lock.unlock()
        try? handle?.write(contentsOf: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let slow = slowTripped
        let wasCancelled = cancelled
        let received = receivedBytes
        let elapsed = ProcessInfo.processInfo.systemUptime - beganAt
        let http = response
        lock.unlock()
        closeHandle()
        if slow {
            finish(.failure(PrefetchSlowError(bytes: existingBytes + received, seconds: elapsed)))
            return
        }
        if let error {
            // Partial bytes stay for the next attempt.
            if wasCancelled || (error as? URLError)?.code == .cancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        guard let http else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        // A short body is not a complete song: keep the partial and fail,
        // so the retry resumes instead of caching a truncated file.
        let size = Int64((try? partialURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if totalBytes > 0, size < totalBytes {
            finish(.failure(URLError(.networkConnectionLost)))
            return
        }
        finishSuccess(http)
    }

    // MARK: - Finishing

    private func finishSuccess(_ http: HTTPURLResponse) {
        closeHandle()
        // A 416-finalized partial is a complete file; report it as the 200
        // it stands for, or the caller's status check would discard it.
        let http = (200..<300).contains(http.statusCode) ? http
            : HTTPURLResponse(url: http.url ?? request.url ?? partialURL, statusCode: 200,
                              httpVersion: nil,
                              headerFields: http.mimeType.map { ["Content-Type": $0] }) ?? http
        let kept = TemporaryFiles.scratchFileURL()
        do {
            try FileManager.default.moveItem(at: partialURL, to: kept)
            try? FileManager.default.removeItem(at: metadataURL)
            finish(.success((kept, http)))
        } catch {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        let session = session
        self.session = nil
        let watchdog = watchdog
        self.watchdog = nil
        lock.unlock()
        watchdog?.cancel()
        session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    private func openHandle(append: Bool) {
        closeHandle()
        let handle = try? FileHandle(forWritingTo: partialURL)
        if append { handle?.seekToEndOfFile() } else { handle?.truncateFile(atOffset: 0) }
        lock.lock()
        self.handle = handle
        lock.unlock()
    }

    private func closeHandle() {
        lock.lock()
        let handle = handle
        self.handle = nil
        lock.unlock()
        try? handle?.synchronize()
        try? handle?.close()
    }

    private func truncatePartial() {
        closeHandle()
        try? FileManager.default.removeItem(at: partialURL)
        FileManager.default.createFile(atPath: partialURL.path, contents: nil)
        try? FileManager.default.removeItem(at: metadataURL)
    }

    /// `bytes 100-199/500` → 100; `bytes */500` → nil.
    private static func contentRangeStart(_ value: String) -> Int64? {
        guard value.hasPrefix("bytes ") else { return nil }
        let rest = value.dropFirst(6)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[..<dash])
    }

    private static func contentRangeTotal(_ value: String) -> Int64? {
        guard let slash = value.lastIndex(of: "/") else { return nil }
        return Int64(value[value.index(after: slash)...])
    }
}

/// Hands the download task to the cancellation handler, which may run on
/// any thread while the task is being installed. The lock serializes the
/// two, and a cancellation that wins the race is remembered so the task is
/// cancelled instead of resumed when it is installed a moment later.
private final class PrefetchTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false

    /// Returns false when cancellation already arrived; the caller must
    /// cancel the task rather than resume it.
    func install(_ task: URLSessionDownloadTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        self.task = task
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}
