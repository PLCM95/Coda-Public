import Foundation

/// Why a track cannot play, in words the listener can act on.
struct PlaybackFailure: Equatable, Sendable {
    /// The track's own platform, named in front of its answer.
    var platform: String?
    /// What the track's own platform answered.
    var official: String?
    /// Why nothing was asked, or what happened when no source answered.
    var reason: String?
    var sources: [AudioSourceResolver.Failure] = []

    /// The song and each thing that was tried, one per line.
    func message(for track: Track) -> String {
        ([String(localized: "《\(track.name)》无法播放")] + lines).joined(separator: "\n")
    }

    var lines: [String] {
        var lines: [String] = []
        if let official { lines.append(platform.map { Self.line($0, official) } ?? official) }
        if let reason { lines.append(reason) }
        if let custom = sources.first(where: { $0.source.isImported }) {
            lines.append(Self.line(custom.source.displayName, custom.reason))
        }
        // Platforms that failed the same way share a line.
        var grouped: [(reason: String, names: [String])] = []
        for failure in sources where !failure.source.isImported {
            if let index = grouped.firstIndex(where: { $0.reason == failure.reason }) {
                grouped[index].names.append(failure.source.displayName)
            } else {
                grouped.append((failure.reason, [failure.source.displayName]))
            }
        }
        lines += grouped.map { Self.line($0.names.joined(separator: "、"), $0.reason) }
        return lines
    }

    private static func line(_ name: String, _ reason: String) -> String {
        // Platform errors often open with the platform's own name.
        reason.hasPrefix(name) ? reason : "\(name)：\(reason)"
    }

    static func describe(_ error: Error) -> String {
        let error = ConnectivityFailure.unwrapped(error)
        if error is CancellationError { return String(localized: "请求被取消") }
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch value.code {
        case NSURLErrorTimedOut: return String(localized: "连接超时")
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return String(localized: "没有网络连接")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return String(localized: "找不到服务器（域名解析失败）")
        case NSURLErrorCannotConnectToHost: return String(localized: "无法连接服务器")
        case NSURLErrorNetworkConnectionLost: return String(localized: "网络连接中断")
        case NSURLErrorCancelled: return String(localized: "请求被取消")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            return String(localized: "服务器证书无效")
        case NSURLErrorBadServerResponse: return String(localized: "服务器响应异常")
        default: return value.localizedDescription
        }
    }
}

/// NetEase answers a refused song with a code and the song's fee type.
enum NeteaseRefusal {
    static func describe(code: Int?, fee: Int) -> String {
        switch fee {
        case 1: return String(localized: "VIP 专属，当前账号没有播放权限")
        case 4: return String(localized: "付费专辑，需要购买")
        default: break
        }
        switch code {
        case 404, -110, -105: return String(localized: "无版权或已下架")
        case 301: return String(localized: "需要登录")
        case let code? where code != 200: return String(localized: "播放请求被拒绝（\(code)）")
        default: return String(localized: "没有返回播放地址")
        }
    }
}

/// The one way every platform's track turns into something playable, on both
/// iOS and macOS. `PlaybackSourceMode` decides who is asked: the enabled
/// platforms, the track's own among them (official), the enabled custom
/// sources (third-party), or all of them in one race (automatic), each asked
/// for the expected tier. The platform's preview comes last. Every source
/// that fails leaves a reason.
@MainActor
enum PlaybackSourceResolver {
    struct Official: @unchecked Sendable {
        var data: SongURLData?
        var error: Error?

        var isConnectivityFailure: Bool { error.map(ConnectivityFailure.matches) ?? false }
    }

    struct Resolution {
        var url: URL?
        /// The platform's answer, when its stream is the one to play.
        var data: SongURLData?
        var external: ResolvedAudioSource?
        var attemptedSources: Set<AudioSourceID> = []
        var failure: PlaybackFailure
        /// The platform's answer, when it was asked: callers that resolve
        /// again reuse it instead of asking twice.
        var official: Official?

        var isTrial: Bool { external == nil && data?.freeTrialInfo != nil }
    }

    /// The failure shown when no source gave an address.
    static let noSourceFailure = PlaybackFailure(reason: String(localized: "没有可用的音源"))

    /// Once every platform has answered and the best falls short of the
    /// expected tier, how long the custom sources still have to beat it,
    /// rather than the rest of the race's window.
    static let catchUp: TimeInterval = 2.5

    /// Once an external winner already meets the goal (`QualityRace.Goal.meets`,
    /// so the spatial mix only counts as the sky mix), how much longer the
    /// track's own platform still gets to answer and take the start instead,
    /// and the cap that wait never passes from the race's start: a slow race
    /// that only produced its winner past the cap waits no longer at all.
    /// Playback only; prefetch keeps waiting for the own platform in full.
    static let officialGrace: TimeInterval = 0.5
    static let officialGraceCap: TimeInterval = 1.5

    /// Short-lived cache of successful playback resolutions, so skipping
    /// back to a track just played does not re-ask every source. Entries
    /// live three minutes (stream URLs outlive that comfortably) and are
    /// dropped as soon as a resolve runs with exclusions — the retry path
    /// a failed stream takes — so a dead URL is never served twice.
    private struct ResolutionCacheKey: Hashable {
        let trackID: Int
        let wanted: String
        let strict: Bool
        let spatial: Bool
        let mode: String
    }
    private static var resolutionCache: [ResolutionCacheKey: (resolution: Resolution, storedAt: Date)] = [:]
    private static let resolutionCacheLifetime: TimeInterval = 180
    private static let resolutionCacheCapacity = 200

    private static func cachedResolution(for key: ResolutionCacheKey) -> Resolution? {
        guard let entry = resolutionCache[key] else { return nil }
        guard Date().timeIntervalSince(entry.storedAt) < resolutionCacheLifetime else {
            resolutionCache[key] = nil
            return nil
        }
        return entry.resolution
    }

    private static func storeResolution(_ resolution: Resolution, for key: ResolutionCacheKey) {
        if resolutionCache.count >= resolutionCacheCapacity,
           let oldest = resolutionCache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            resolutionCache[oldest] = nil
        }
        resolutionCache[key] = (resolution, Date())
    }

    /// The own platform's answer with a hard ceiling: a hung platform
    /// request must not stall playback start (or, now that it races the
    /// other sources, the decision between them).
    private static func officialWithTimeout(_ track: Track,
                                            qualityOverride: AudioQuality? = nil) async -> Official {
        do {
            return try await AudioSourceResolver.withTimeout(8) {
                await Self.official(track, qualityOverride: qualityOverride)
            }
        } catch {
            return Official(error: error)
        }
    }

    /// Asks the track's own platform.
    static func official(_ track: Track, qualityOverride: AudioQuality? = nil) async -> Official {
        let settings = SettingsManager.shared
        // A quality override (prefetch downgrade after a slow CDN) asks for
        // exactly that tier: no spatial mix, no always-highest climb back.
        let preferSpatial = qualityOverride == nil && settings.preferSpatialAudio
        let quality = qualityOverride ?? settings.preferredPlaybackQuality
        let alwaysHighest = qualityOverride == nil && settings.alwaysHighestAudioQuality
        let trackID = track.id
        do {
            // Query the spatial mix and the expected tier concurrently so songs
            // without spatial audio don't pay two sequential network round-trips.
            if preferSpatial, quality != .sky {
                let spatialTask = Task {
                    try? await MusicLibrary.preferredSongURL(id: trackID, quality: .sky, alwaysHighest: false)
                }
                let preferredTask = Task {
                    try await MusicLibrary.preferredSongURL(id: trackID, quality: quality, alwaysHighest: alwaysHighest)
                }
                return try await withTaskCancellationHandler {
                    if let spatial = await spatialTask.value,
                       spatial.resolvedAudioQuality == .sky, spatial.freeTrialInfo == nil, spatial.url?.isEmpty == false {
                        preferredTask.cancel()
                        return Official(data: spatial)
                    }
                    return Official(data: try await preferredTask.value)
                } onCancel: {
                    spatialTask.cancel()
                    preferredTask.cancel()
                }
            }
            return Official(data: try await MusicLibrary.preferredSongURL(
                id: trackID, quality: quality, alwaysHighest: alwaysHighest))
        } catch {
            return Official(error: error)
        }
    }

    /// The generations of the playback resolutions in flight, by track.
    /// A playback resolution for another track advances (retires) them, so a
    /// resolution superseded by a track change submits nothing: its races
    /// stop handing out winners (`QualityRace.Generation`), its result is
    /// dropped below instead of returned, and it never reaches the cache.
    /// A same-track resolution (a retry, a quality switch) joins it
    /// without retiring the previous one, whose caller still guards on
    /// its own generation. Prefetch binds a fresh, unshared generation
    /// instead, so warming the next track neither retires the playing
    /// resolution nor is retired by it.
    private static var activePlayback: [(trackID: Int, generation: QualityRace.Generation)] = []

    /// - Parameter official: the platform's answer when the caller already has
    ///   it; pass a failed one to go straight to the other sources.
    ///
    /// Official mode asks every enabled platform at once, the track's own
    /// among them; automatic mode adds the custom sources to the same race;
    /// third-party mode asks only the custom sources. The first answer
    /// serving the expected tier plays (`QualityRace`).
    static func resolve(_ track: Track, official known: Official? = nil,
                        excluding excluded: Set<AudioSourceID> = [],
                        purpose: AudioSourceResolver.Purpose = .playback,
                        goalOverride: QualityRace.Goal? = nil) async -> Resolution {
        let generation = QualityRace.Generation()
        if purpose == .playback {
            // A track change retires every resolution still in flight
            // for another track, however many same-track ones overlap.
            for active in activePlayback where active.trackID != track.id {
                active.generation.advance()
            }
            activePlayback.removeAll { $0.trackID != track.id }
            activePlayback.append((track.id, generation))
        }
        let snapshot = generation.snapshot()
        // Bound for the whole resolution: the outer race, the custom
        // sources' nested rounds and any decrypt retry all share this
        // generation through task-local inheritance.
        let resolution = await QualityRace.$boundGeneration.withValue(generation) {
            await resolveBound(track, official: known, excluding: excluded,
                               purpose: purpose, goalOverride: goalOverride,
                               generation: generation, snapshot: snapshot)
        }
        if purpose == .playback {
            activePlayback.removeAll { $0.generation === generation }
        }
        // Superseded (or cancelled) while resolving: submit nothing. The
        // caller already guards on its own track generation; this keeps a
        // stale answer from being returned or cached at all.
        guard generation.isCurrent(snapshot), !Task.isCancelled else {
            return cancelledResolution(track)
        }
        return resolution
    }

    private static func resolveBound(_ track: Track, official known: Official?,
                                     excluding excluded: Set<AudioSourceID>,
                                     purpose: AudioSourceResolver.Purpose,
                                     goalOverride: QualityRace.Goal?,
                                     generation: QualityRace.Generation,
                                     snapshot: Int) async -> Resolution {
        let goal = goalOverride ?? QualityRace.Goal.current
        let wanted = goal.wanted
        let mode = SettingsManager.shared.playbackSourceMode
        let cacheKey = ResolutionCacheKey(trackID: track.id, wanted: wanted.rawValue,
                                          strict: goal.strict, spatial: goal.spatial, mode: mode.rawValue)
        if purpose == .playback {
            if excluded.isEmpty, known == nil, let cached = cachedResolution(for: cacheKey) {
                PlaybackDiagnostics.note("resolve cache hit \(track.id)")
                return cached
            }
            // A resolve with exclusions is a retry after something failed;
            // whatever was cached for this track is suspect now.
            if !excluded.isEmpty { resolutionCache[cacheKey] = nil }
        }
        let start = Date()
        PlaybackDiagnostics.note("resolve start \(PlaybackDiagnostics.name(track)) mode=\(mode.rawValue) wanted=\(wanted.rawValue)"
            + "\(goal.strict ? " strict" : "")\(goal.spatial ? " spatial" : "") "
            + "excluded=\(excluded.map(\.rawValue).sorted()) known=\(known.map { $0.error == nil ? "ok" : "failed" } ?? "none") "
            + "purpose=\(purpose == .playback ? "playback" : "prefetch")")
        var resolution: Resolution
        switch mode {
        case .custom:
            // An encrypted file arrives decrypted (`AudioSourceResolver`).
            resolution = await resolveCustom(track, excluding: excluded, wanted: wanted)
        case .official:
            resolution = await resolveRace(track, official: known, excluding: excluded.union([.custom]),
                                           purpose: purpose, goal: goal,
                                           qualityOverride: goalOverride?.wanted)
        case .auto:
            resolution = await resolveRace(track, official: known, excluding: excluded, purpose: purpose, goal: goal,
                                           qualityOverride: goalOverride?.wanted)
        }
        // A platform's own encrypted file (e.g. QQ Music's mflac, Qishui's
        // encrypted MP4, Bodian's mflac): QMC and fast-start Qishui streams
        // decrypt on the fly; non-fast-start Qishui falls back to a local copy.
        if resolution.external == nil, let officialURL = resolution.url, ContentDecryption.isEncrypted(officialURL) {
            if purpose == .prefetch, ContentDecryption.scheme(of: officialURL) == .qishui {
                // Prefetch warms the Qishui header only; never the
                // whole-file fallback, and QueuePrefetcher will not
                // download the file into the cache either.
                _ = await EncryptedAudio.resolveQishuiStream(for: officialURL)
            } else {
            do {
                resolution.url = try await ContentDecryption.prepareForPlayback(officialURL)
            } catch {
                let reason = PlaybackFailure.describe(error)
                PlaybackDiagnostics.note("  official decrypt failed: \(reason)")
                resolution.failure.official = reason
                resolution.url = nil
                resolution.data = nil
                if !Task.isCancelled, mode != .custom {
                    var nextExcluded = excluded
                    if let ownID = AudioSourceID(platform: track.provider) { nextExcluded.insert(ownID) }
                    let retry = await resolveRace(track, official: Official(error: error),
                                                  excluding: mode == .official ? nextExcluded.union([.custom]) : nextExcluded,
                                                  purpose: purpose, goal: goal)
                    resolution.failure.sources += retry.failure.sources
                    resolution.attemptedSources.formUnion(retry.attemptedSources)
                    if let external = retry.external {
                        if ContentDecryption.isEncrypted(external.url) {
                            if let playable = try? await external.playable() {
                                resolution.external = playable
                                resolution.url = playable.url
                            }
                        } else {
                            resolution.external = external
                            resolution.url = external.url
                        }
                    }
                }
            }
            }
        }
        // A custom source's encrypted file plays from a decrypted copy; one
        // that cannot be decrypted is set aside and the custom sources are
        // asked again without it.
        if let external = resolution.external, ContentDecryption.isEncrypted(external.url) {
            if purpose == .prefetch, ContentDecryption.scheme(of: external.url) == .qishui {
                // Header warming only (see the official branch above);
                // a non-fast-start file simply stays unwarmed.
                _ = await EncryptedAudio.resolveQishuiStream(for: external.url)
            } else {
            do {
                let playable = try await external.playable()
                resolution.external = playable
                resolution.url = playable.url
            } catch {
                let reason = PlaybackFailure.describe(error)
                PlaybackDiagnostics.note("  decrypt failed: \(reason)")
                if let pin = external.pin {
                    await CustomSourceResults.shared.markUnplayable(AudioSourceQuery(track: track), pin)
                }
                resolution.failure.sources.append(.init(source: external.id, reason: reason))
                resolution.external = nil
                resolution.url = nil
                resolution.data = nil
                if external.id == .custom, !Task.isCancelled {
                    let retry = await AudioSourceResolver.resolve(track, quality: wanted, excluding: excluded)
                    resolution.failure.sources += retry.failures
                    resolution.attemptedSources.formUnion(retry.attemptedSources)
                    if let source = retry.source {
                        resolution.external = source
                        resolution.url = source.url
                    }
                }
            }
            }
        }
        let chosen: String
        if let external = resolution.external {
            chosen = "\(external.id.rawValue) \(external.quality?.rawValue ?? "?")"
                + (external.pin.map { " pin=\($0.sourceName)/\($0.platform)/\($0.token)" } ?? "")
        } else if resolution.url != nil {
            chosen = resolution.isTrial ? "official trial" : "official \(resolution.data?.level ?? "?")"
        } else {
            chosen = "none"
        }
        PlaybackDiagnostics.note("resolve end \(track.id) -> \(chosen) in \(String(format: "%.1f", Date().timeIntervalSince(start)))s "
            + "attempted=\(resolution.attemptedSources.map(\.rawValue).sorted()) failures=\(resolution.failure.lines)")
        if purpose == .playback, resolution.url != nil, !Task.isCancelled,
           generation.isCurrent(snapshot) {
            storeResolution(resolution, for: cacheKey)
        }
        return resolution
    }

    /// Only the custom sources; the platforms are never asked.
    private static func resolveCustom(_ track: Track, excluding excluded: Set<AudioSourceID>,
                                      wanted: AudioQuality) async -> Resolution {
        var failure = PlaybackFailure()
        guard await CustomAudioSource().isAvailable() else {
            failure.sources = [.init(source: .custom, reason: CustomSourceDownload.Failure.noSource.localizedDescription)]
            return Resolution(failure: failure)
        }
        let replacement = await AudioSourceResolver.resolve(track, quality: wanted, excluding: excluded)
        failure.sources = replacement.failures
        return Resolution(url: replacement.source?.url, external: replacement.source,
                          attemptedSources: replacement.attemptedSources, failure: failure)
    }

    private enum Candidate: @unchecked Sendable {
        case official(Official)
        case other(AudioSourceID, AudioSourceStream)

        /// An encrypted file plays only once it is downloaded whole. The
        /// custom sources' own race has already waited for a quick one.
        var isSlow: Bool {
            switch self {
            case .official(let value):
                return value.data?.url.flatMap(URL.init(string:)).map(ContentDecryption.requiresWholeFileDecryption) ?? false
            case .other(let id, let stream):
                return id != .custom && ContentDecryption.requiresWholeFileDecryption(stream.url)
            }
        }
    }

    private struct RaceOutcome: Sendable {
        let winner: Int?
        let answers: [QualityRace.Answer<Candidate>?]
    }

    /// Whichever of the own platform and the external race answers first.
    private enum FirstAnswer: Sendable {
        case official(Official)
        case race(RaceOutcome)
    }

    /// The first of a few unstructured tasks to finish resumes the waiter;
    /// later finishes are dropped. The `TimeoutGate`/`DetachedWait` pattern:
    /// no task group or `async let` (group child-result delivery can abort
    /// in newer-compiler builds), and a cancelled waiter resumes at once
    /// instead of waiting for a task that ignores cancellation.
    private final class AnswerGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var tasks: [Task<Void, Never>] = []

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            // Cancelled before it began.
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func own(_ tasks: [Task<Void, Never>]) {
            lock.lock()
            self.tasks = tasks
            let done = result != nil
            lock.unlock()
            if done { tasks.forEach { $0.cancel() } }
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            let tasks = tasks
            lock.unlock()
            tasks.forEach { $0.cancel() }
            waiting?.resume(with: value)
        }
    }

    /// Waits for the first task `spawn` starts to finish `gate`, or returns
    /// nil as soon as the caller is cancelled. Cancelling a spawned wrapper
    /// does not cancel the task it awaits; the caller cancels those itself.
    private static func firstAnswer<T: Sendable>(
        _ gate: AnswerGate<T>, spawn: @Sendable () -> [Task<Void, Never>]
    ) async -> T? {
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    gate.start(continuation)
                    gate.own(spawn())
                }
            } onCancel: {
                gate.finish(.failure(CancellationError()))
            }
        } catch {
            return nil
        }
    }

    private static func cancelledResolution(_ track: Track) -> Resolution {
        Resolution(failure: PlaybackFailure(platform: platformName(track),
                                            reason: PlaybackFailure.describe(CancellationError())))
    }

    /// A Qishui candidate that answered has its 64 KB header fetched
    /// into the stream cache right away, detached: the race keeps its
    /// exact semantics (relaxation, winner choice), a losing candidate
    /// costs one small header already cached for a later play, and a
    /// winner no longer waits for the header after the race. Failure
    /// is silent; prepare-for-playback retries on the winning path.
    private nonisolated static func prewarmQishuiHeaderIfNeeded(_ url: URL) {
        guard ContentDecryption.scheme(of: url) == .qishui else { return }
        Task.detached(priority: .utility) {
            _ = await EncryptedAudio.resolveQishuiStream(for: url)
        }
    }

    /// Prefers the track's own platform first: if it returns a full stream that
    /// satisfies `goal`, plays it immediately without querying other platforms
    /// or custom sources. Otherwise (failed, trial-only, or below `goal`),
    /// races the other enabled platforms and (unless excluded) custom sources
    /// for a better stream. When the own platform already has a lower-tier full
    /// stream, an external source replaces it only if it delivers a strictly
    /// higher quality tier; ties stay on the own platform. The one exception
    /// to waiting for the own platform: an external winner that already meets
    /// the goal only waits the short `officialGrace` for it (playback only),
    /// so a slow own platform no longer holds up a start that is already
    /// served at the expected tier.
    ///
    /// The track's own platform is asked only while it is enabled, unless the
    /// caller already has its answer (`known`).
    private static func resolveRace(_ track: Track, official known: Official?, excluding excluded: Set<AudioSourceID>,
                                    purpose: AudioSourceResolver.Purpose, goal: QualityRace.Goal,
                                    qualityOverride: AudioQuality? = nil) async -> Resolution {
        let wanted = goal.wanted
        let query = AudioSourceQuery(track: track)
        let enabled = await AudioSourceResolver.enabledPlatforms()
        let asksOwn = known != nil || (AudioSourceID(platform: track.provider).map(excluded.contains) != true
            && enabled.contains(track.provider))
        let raceStart = Date()

        // Ask the track's own platform and run the race side by side
        // instead of serially: the own request used to be awaited in full
        // before the other sources were even asked, so a slow or refusing
        // own platform added its whole round trip to every start. The own
        // answer keeps its priority — it wins outright when it satisfies
        // the goal, and an external winner still replaces it only on a
        // strictly higher tier (the comparison below is unchanged) — but
        // once an external winner meets the goal, the own platform only
        // gets the short grace below instead of its full timeout.
        let officialTask: Task<Official, Never>? = (asksOwn && known == nil)
            ? Task { await Self.officialWithTimeout(track, qualityOverride: qualityOverride) } : nil

        let others = await AudioSourceResolver.platformCandidates(query, excluding: excluded, purpose: purpose)
        let otherEntries: [@Sendable () async -> QualityRace.Answer<Candidate>] = others.map { source in
            {
                switch await AudioSourceResolver.attempt(source, query: query, quality: wanted,
                                                         timeout: AudioSourceResolver.timeout(for: source.id)) {
                case .found(let stream):
                    Self.prewarmQishuiHeaderIfNeeded(stream.url)
                    return .found(.other(source.id, stream), stream.quality)
                case .failed(let reason): return .failed(reason, nil)
                }
            }
        }
        // The race starts with the full window; if the own platform turns
        // out to hold a lower-tier full stream, the deadline is pulled in
        // to the catch-up window once its answer lands (the serial code
        // gave the race that window from its start, after the own answer).
        let deadline = QualityRace.Deadline(after: goal.spatial ? QualityRace.spatialWindow : QualityRace.window)
        // The custom sources race their scripts and platforms a tier at a
        // time (`CustomAudioSource`) and answer as one entry here.
        let custom = CustomAudioSource()
        let usesCustom = excluded.contains(.custom) ? false : await custom.isAvailable()
        let customEntries: [@Sendable () async -> QualityRace.Answer<Candidate>] = usesCustom ? [{
            do {
                let stream = try await AudioSourceResolver.withTimeout(AudioSourceResolver.importedTimeout) {
                    try await custom.resolve(query, goal: goal, store: .shared, within: deadline)
                }
                guard let stream else { return .failed(AudioSourceMiss.noMatch.localizedDescription, nil) }
                Self.prewarmQishuiHeaderIfNeeded(stream.url)
                return .found(.other(.custom, stream), stream.quality)
            } catch {
                return .failed(PlaybackFailure.describe(error), nil)
            }
        }] : []

        let otherPlatformCount = others.count
        let entries = otherEntries + customEntries
        let ids: [AudioSourceID] = others.map(\.id) + (usesCustom ? [.custom] : [])
        let names = ids.map(\.rawValue)
        let timed: [@Sendable () async -> QualityRace.Answer<Candidate>] = zip(names, entries).map { name, entry in
            {
                let answer = await entry()
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(raceStart))
                switch answer {
                case .found(_, let quality): PlaybackDiagnostics.note("  \(name) found \(quality?.rawValue ?? "?") at \(elapsed)s")
                case .failed(let reason, _): PlaybackDiagnostics.note("  \(name) failed at \(elapsed)s: \(reason)")
                }
                return answer
            }
        }
        let raceTask: Task<RaceOutcome, Never>? = entries.isEmpty ? nil : Task {
            let outcome = await QualityRace.run(
                timed, goal: goal, deadline: deadline,
                catchUp: otherPlatformCount > 0 ? (otherPlatformCount, catchUp) : nil, isSlow: { $0.isSlow })
            return RaceOutcome(winner: outcome.winner, answers: outcome.answers)
        }

        // Decide on whichever answers first, rather than always awaiting
        // the own platform: awaiting the race first would delay a fast own
        // answer behind the race's whole window, and awaiting the own
        // platform first is what held up starts the race had already
        // served. Only a goal-meeting external winner cuts the own wait
        // short, and only for playback with the own platform actually
        // asked — a known answer, an excluded or disabled own platform
        // (no `officialTask`) and prefetch all keep the old behavior of
        // waiting for the own platform in full and comparing as below.
        var answered = known
        var outcome: RaceOutcome?
        let graceEligible = purpose == .playback && officialTask != nil
        if let officialTask, let raceTask {
            let gate = AnswerGate<FirstAnswer>()
            let first = await Self.firstAnswer(gate) {
                [Task {
                    let answer = await officialTask.value
                    gate.finish(.success(.official(answer)))
                },
                 Task {
                    let raceOutcome = await raceTask.value
                    gate.finish(.success(.race(raceOutcome)))
                }]
            }
            guard let first else {
                officialTask.cancel()
                raceTask.cancel()
                return Self.cancelledResolution(track)
            }
            switch first {
            case .official(let answer):
                if Task.isCancelled {
                    raceTask.cancel()
                    return Self.cancelledResolution(track)
                }
                answered = answer
            case .race(let raceOutcome):
                outcome = raceOutcome
                var winnerMeetsGoal = false
                if case .found(_, let served)? = raceOutcome.winner.flatMap({ raceOutcome.answers[$0] }) {
                    winnerMeetsGoal = goal.meets(served)
                }
                if graceEligible, winnerMeetsGoal {
                    let grace = min(Self.officialGrace,
                                    Self.officialGraceCap - Date().timeIntervalSince(raceStart))
                    if grace > 0 {
                        // The own platform gets the grace, no more: if it
                        // answers inside it, the comparison below decides
                        // (it must meet the goal itself to take the start,
                        // so a tier-only answer cannot steal a spatial
                        // winner); if the grace runs out, the external
                        // winner plays and the own request is cancelled.
                        // Its late answer is dropped by the finished gate
                        // and `answered` stays nil, so a retry asks the
                        // own platform again instead of reusing it.
                        let graceGate = AnswerGate<Official?>()
                        let graceAnswer = await Self.firstAnswer(graceGate) {
                            [Task {
                                let answer = await officialTask.value
                                graceGate.finish(.success(answer))
                            },
                             Task {
                                try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                                graceGate.finish(.success(nil))
                            }]
                        }
                        guard let graceAnswer else {
                            officialTask.cancel()
                            raceTask.cancel()
                            return Self.cancelledResolution(track)
                        }
                        if Task.isCancelled {
                            officialTask.cancel()
                            raceTask.cancel()
                            return Self.cancelledResolution(track)
                        }
                        answered = graceAnswer
                        if answered == nil {
                            officialTask.cancel()
                            PlaybackDiagnostics.note("  official grace expired (\(String(format: "%.2f", grace))s), external winner plays")
                        }
                    } else {
                        // The race itself took past the cap (a slow source):
                        // no grace left to give.
                        officialTask.cancel()
                        PlaybackDiagnostics.note("  official grace already past cap, external winner plays")
                    }
                } else {
                    // No goal-meeting winner (or no grace for this
                    // purpose): wait for the own platform in full, as
                    // before, and let the comparison below decide.
                    answered = await withTaskCancellationHandler {
                        await officialTask.value
                    } onCancel: {
                        officialTask.cancel()
                    }
                    if Task.isCancelled {
                        raceTask.cancel()
                        return Self.cancelledResolution(track)
                    }
                }
            }
        } else if let officialTask {
            answered = await withTaskCancellationHandler {
                await officialTask.value
            } onCancel: {
                officialTask.cancel()
            }
            if Task.isCancelled {
                return Self.cancelledResolution(track)
            }
        } else if Task.isCancelled {
            raceTask?.cancel()
            return Self.cancelledResolution(track)
        }
        let official = answered ?? Official()
        let officialURL = official.data?.url.flatMap { track.playbackURL($0) }
        let officialFullStream = officialURL != nil && official.data?.freeTrialInfo == nil
        let officialQuality = officialFullStream
            ? (official.data?.resolvedAudioQuality?.rawValue ?? official.data?.level).flatMap(AudioQuality.init(rawValue:))
            : nil
        // No log when the grace cut the own platform off: it never answered.
        if asksOwn, answered != nil {
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(raceStart))
            if officialFullStream {
                PlaybackDiagnostics.note("  official found \(officialQuality?.rawValue ?? "?") at \(elapsed)s")
            } else {
                let failReason = reason(official, url: officialURL, track: track) ?? ""
                PlaybackDiagnostics.note("  official failed at \(elapsed)s: \(failReason)")
            }
        }
        var failure = PlaybackFailure(platform: platformName(track),
                                      official: answered.flatMap { reason($0, url: officialURL, track: track) })

        // If the track's own platform already satisfies the expected quality tier
        // (having already checked its own spatial mix when preferSpatialAudio is on),
        // play it immediately; the race running beside it is called off. The
        // exception is the grace path, where the race has already produced a
        // goal-meeting winner: there a tier-only own answer (a hires stream
        // against a spatial winner) must not steal the start, and the rank
        // comparison below decides instead.
        var raceWinnerMeetsGoal = false
        if let outcome, case .found(_, let served)? = outcome.winner.flatMap({ outcome.answers[$0] }) {
            raceWinnerMeetsGoal = goal.meets(served)
        }
        if officialFullStream && (goal.meets(officialQuality) || goal.meetsTier(officialQuality))
            && !(graceEligible && raceWinnerMeetsGoal && !goal.meets(officialQuality)) {
            raceTask?.cancel()
            PlaybackDiagnostics.note("  race winner=official (own platform satisfied goal)")
            return Resolution(url: officialURL, data: official.data, attemptedSources: [],
                              failure: failure, official: answered)
        }

        guard let raceTask else {
            if officialFullStream || officialURL != nil {
                return Resolution(url: officialURL, data: official.data, attemptedSources: [],
                                  failure: failure, official: answered)
            }
            return Resolution(failure: asksOwn ? failure : noSourceFailure, official: answered)
        }

        let raceOutcome: RaceOutcome
        if let outcome {
            raceOutcome = outcome
        } else {
            if officialFullStream {
                deadline.pull(to: ContinuousClock.now + .seconds(catchUp))
            }
            raceOutcome = await withTaskCancellationHandler {
                await raceTask.value
            } onCancel: {
                raceTask.cancel()
            }
        }
        let (winner, answers) = (raceOutcome.winner, raceOutcome.answers)
        PlaybackDiagnostics.note("  race winner=\(winner.map { names[$0] } ?? "none") unanswered=\(answers.indices.filter { answers[$0] == nil }.map { names[$0] })")

        // Only sources that failed, and the one that plays, count as tried: a
        // source that answered but lost the race is still there if the
        // winner's stream will not play.
        var attempted = Set<AudioSourceID>()
        for (index, id) in ids.enumerated() {
            guard case .failed(let reason, _)? = answers[index] else { continue }
            attempted.insert(id)
            failure.sources.append(.init(source: id, reason: reason))
        }
        if case .found(.other(let id, let stream), let served)? = winner.flatMap({ answers[$0] }) {
            // Keep the track's own full stream unless the external source delivers strictly higher quality.
            if !officialFullStream || qualityTierRank(served, goal: goal) > qualityTierRank(officialQuality, goal: goal) {
                attempted.insert(id)
                return Resolution(url: stream.url, external: ResolvedAudioSource(id: id, stream: stream),
                                  attemptedSources: attempted, failure: failure, official: answered)
            }
            PlaybackDiagnostics.note("  keeping official (\(officialQuality?.rawValue ?? "?")) over \(id.rawValue) (\(served?.rawValue ?? "?"))")
        }
        if officialFullStream {
            return Resolution(url: officialURL, data: official.data, attemptedSources: attempted,
                              failure: failure, official: answered)
        }
        // None has a full stream: the platform's preview, if it gave one.
        return Resolution(url: officialURL, data: officialURL == nil ? nil : official.data,
                          attemptedSources: attempted, failure: failure, official: answered)
    }

    private static func qualityTierRank(_ served: AudioQuality?, goal: QualityRace.Goal) -> Int {
        if goal.meets(served) { return 200 }
        if goal.meetsTier(served) { return 100 }
        return served.map(DownloadSourceSearch.rank) ?? -1
    }

    static func platformName(_ track: Track) -> String {
        (track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? .netease).name
    }

    private static func reason(_ official: Official, url: URL?, track: Track) -> String? {
        if let error = official.error { return PlaybackFailure.describe(error) }
        if official.data?.freeTrialInfo != nil { return String(localized: "仅提供试听片段") }
        guard url == nil else { return nil }
        if let reason = track.playability(privilege: nil, isLoggedIn: AccountStore.shared.isLoggedIn,
                                          vipType: AccountStore.shared.vipType).reason { return reason }
        if track.platformSong == nil {
            return NeteaseRefusal.describe(code: official.data?.code, fee: official.data?.fee ?? 0)
        }
        return String(localized: "没有返回播放地址")
    }
}
