import Foundation
import os.log

/// Finds a full-length stream for a track from sources other than its own
/// platform's: the enabled custom sources (each script on each platform, a
/// tier at a time, `CustomAudioSource`) and the other enabled platforms' own
/// interfaces, Qishui among them, all asked at once. The first answer that
/// serves the expected tier wins (`QualityRace`).
enum AudioSourceResolver {
    enum Purpose {
        case playback
        /// Prefetch asks Qishui too, but only to warm its 64 KB header
        /// into the stream cache; the whole file is never downloaded
        /// for prefetch (see PlaybackSourceResolver/QueuePrefetcher).
        case prefetch
    }

    /// Why one source could not serve the song.
    struct Failure: Sendable, Equatable {
        let source: AudioSourceID
        let reason: String
    }

    struct Resolution {
        let source: ResolvedAudioSource?
        /// Sources that were tried and failed, plus the one returned.
        let attemptedSources: Set<AudioSourceID>
        /// One entry per source that failed, in the order they are preferred.
        var failures: [Failure] = []
    }

    /// A platform's own interface.
    static let sourceTimeout: TimeInterval = 10
    /// Imported scripts load, search and call their own servers in turn.
    static let importedTimeout: TimeInterval = 25
    /// Qishui fetches and decrypts the whole file before it answers.
    static let qishuiTimeout: TimeInterval = 20

    /// How many winning streams that cannot be decrypted are set aside, one
    /// after another, before the song gives up.
    static let decryptRetryLimit = 3

    private static let log = Logger(subsystem: "wow.caicai.coda", category: "audio-source")
    /// Every platform's own interface, in the platforms' order.
    /// Every served platform's own stream source; read anew as plugins come and go.
    private static var platformSources: [any AudioSource] { MusicProvider.allCases.compactMap { $0.descriptor.audioSource } }
    /// The platforms that fetch a whole file per request.
    private static var wholeFileSources: Set<AudioSourceID> {
        Set(MusicProvider.allCases.compactMap { $0.descriptor.audioSourceFetchesWholeFile ? $0.descriptor.audioSource?.id : nil })
    }

    /// How long one platform has to answer.
    static func timeout(for id: AudioSourceID) -> TimeInterval {
        wholeFileSources.contains(id) ? qishuiTimeout : sourceTimeout
    }

    /// The platforms the user has switched on, signed in or as a guest: the
    /// only ones asked for a stream. Tests replace it.
    nonisolated(unsafe) static var enabledPlatforms: @Sendable () async -> Set<MusicProvider> = {
        await MainActor.run { Set(AggregateMode.shared.browsingProviders) }
    }

    /// The other enabled platforms, asked at once for a track; never the
    /// track's own platform (asked as the official answer) or the custom
    /// sources. Prefetch includes whole-file platforms (Qishui) for
    /// header warming only; their files are not downloaded whole.
    static func platformCandidates(_ query: AudioSourceQuery, excluding excluded: Set<AudioSourceID>,
                                   purpose: Purpose = .playback) async -> [any AudioSource] {
        let origin = AudioSourceID(platform: query.origin)
        let enabled = await enabledPlatforms()
        var usable: [any AudioSource] = []
        let plugins = await MainActor.run { PluginManager.shared.foreignAudioSources }
        for source in plugins + platformSources where source.id != origin && !excluded.contains(source.id) {
            if let platform = source.id.platform, !enabled.contains(platform) { continue }
            if await source.isAvailable() { usable.append(source) }
        }
        return usable
    }

    /// The enabled custom sources alone. An encrypted winner that cannot be
    /// decrypted is set aside and the next one asked.
    static func resolve(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = []
    ) async -> Resolution {
        let source = CustomAudioSource()
        guard !excluded.contains(source.id), await source.isAvailable() else {
            return Resolution(source: nil, attemptedSources: [])
        }
        let query = AudioSourceQuery(track: track)
        var failures: [Failure] = []
        for _ in 0...decryptRetryLimit {
            let stream: AudioSourceStream
            switch await attempt(source, query: query, quality: quality, timeout: importedTimeout) {
            case .found(let found): stream = found
            case .failed(let reason):
                failures.append(.init(source: source.id, reason: reason))
                return Resolution(source: nil, attemptedSources: [source.id], failures: failures)
            }
            let winner = ResolvedAudioSource(id: source.id, stream: stream)
            do {
                // An encrypted file plays from a decrypted copy.
                return Resolution(source: try await winner.playable(), attemptedSources: [source.id], failures: failures)
            } catch {
                let reason = PlaybackFailure.describe(error)
                failures.append(.init(source: source.id, reason: reason))
                guard !Task.isCancelled, let pin = winner.pin else { break }
                // The next lookup skips this script, platform and tier, so
                // another one plays instead of the song being given up.
                PlaybackDiagnostics.note("  decrypt failed \(pin.sourceName)/\(pin.platform)/\(pin.token): \(reason)")
                await CustomSourceResults.shared.markUnplayable(query, pin)
            }
        }
        return Resolution(source: nil, attemptedSources: [source.id], failures: failures)
    }

    /// One source alone: the custom sources, another platform or Qishui, for
    /// a switch to that source or a tier change on it.
    static func resolve(_ track: Track, source id: AudioSourceID, quality: AudioQuality) async -> Resolution {
        if id == .custom { return await resolve(track, quality: quality) }
        let plugins = await MainActor.run { PluginManager.shared.foreignAudioSources }
        guard let source = (plugins + platformSources).first(where: { $0.id == id }), await source.isAvailable() else {
            return Resolution(source: nil, attemptedSources: [])
        }
        switch await attempt(source, query: AudioSourceQuery(track: track), quality: quality, timeout: timeout(for: id)) {
        case .found(let stream):
            return Resolution(source: ResolvedAudioSource(id: id, stream: stream), attemptedSources: [id])
        case .failed(let reason):
            return Resolution(source: nil, attemptedSources: [id], failures: [.init(source: id, reason: reason)])
        }
    }

    /// The tiers another platform offers for the track, for the source picker.
    /// A platform that refuses this account everything throws `PlaybackRestriction`.
    static func qualityOptions(for track: Track, source id: AudioSourceID) async throws -> [AudioQualityOption] {
        let plugins = await MainActor.run { PluginManager.shared.foreignAudioSources }
        guard let source = (plugins + platformSources).first(where: { $0.id == id }) else { return [] }
        do {
            return AudioQualityOption.unified(try await source.qualityOptions(AudioSourceQuery(track: track)))
        } catch let restriction as PlaybackRestriction {
            throw restriction
        } catch {
            return []
        }
    }

    enum Outcome: Sendable { case found(AudioSourceStream), failed(String) }

    /// One source's answer, with the reason when it has no stream.
    static func attempt(
        _ source: any AudioSource,
        query: AudioSourceQuery,
        quality: AudioQuality,
        timeout: TimeInterval
    ) async -> Outcome {
        // Imported scripts can be edited, replaced or recover at any time.
        let remembers = !source.id.isImported
        if remembers, let reason = await AudioSourceFailureMemory.shared.reason(source.id, query) { return .failed(reason) }
        do {
            let stream = try await withTimeout(timeout) { try await source.resolve(query, quality: quality) }
            guard let stream else { throw AudioSourceMiss.noMatch }
            return .found(stream)
        } catch {
            let reason = PlaybackFailure.describe(error)
            if !Task.isCancelled {
                if remembers, let miss = error as? AudioSourceMiss {
                    await AudioSourceFailureMemory.shared.remember(miss, source: source.id, query)
                }
                log.error("source=\(source.id.rawValue, privacy: .public) operation=resolve error=\(reason, privacy: .public)")
            }
            return .failed(reason)
        }
    }

    struct TimeoutError: LocalizedError {
        var errorDescription: String? { String(localized: "查找超时") }
    }

    /// Returns at the deadline even when the operation ignores cancellation,
    /// e.g. while it waits for a shared script load or search.
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                let work = Task {
                    do { gate.finish(.success(try await operation())) }
                    catch { gate.finish(.failure(error)) }
                }
                let timer = Task {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    gate.finish(.failure(TimeoutError()))
                }
                gate.own([work], timer)
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var work: [Task<Void, Never>] = []
        private var timer: Task<Void, Error>?

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            // Cancelled before it began.
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func own(_ work: [Task<Void, Never>], _ timer: Task<Void, Error>) {
            lock.lock()
            self.work = work
            self.timer = timer
            let done = result != nil
            lock.unlock()
            if done { work.forEach { $0.cancel() }; timer.cancel() }
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            let tasks = work
            let timer = timer
            lock.unlock()
            tasks.forEach { $0.cancel() }
            timer?.cancel()
            waiting?.resume(with: value)
        }
    }
}

/// A source's definite answer that it cannot serve the song.
enum AudioSourceMiss: LocalizedError, Equatable {
    /// The platform has no copy of the same recording.
    case noMatch
    /// It has the recording but gave no full stream.
    case noStream(String)

    var errorDescription: String? {
        switch self {
        case .noMatch: return String(localized: "没有找到同一首歌")
        case .noStream(let reason): return reason
        }
    }

    /// Whether the platform has the song rarely changes; whether the account
    /// may play it can change at any moment.
    var lifetime: TimeInterval {
        switch self {
        case .noMatch: return 10 * 60
        case .noStream: return 60
        }
    }
}

/// Remembers, for a while, that a platform has no copy of a song, so skipping
/// back and forth does not search every platform again.
actor AudioSourceFailureMemory {
    static let shared = AudioSourceFailureMemory()

    private struct Key: Hashable {
        let source: AudioSourceID
        let query: AudioSourceQuery
    }

    private var misses: [Key: (reason: String, expiry: Date)] = [:]

    func reason(_ source: AudioSourceID, _ query: AudioSourceQuery) -> String? {
        let key = Key(source: source, query: query)
        guard let miss = misses[key] else { return nil }
        if miss.expiry > Date() { return miss.reason }
        misses[key] = nil
        return nil
    }

    func remember(_ miss: AudioSourceMiss, source: AudioSourceID, _ query: AudioSourceQuery) {
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value.expiry > now } }
        misses[Key(source: source, query: query)] = (PlaybackFailure.describe(miss), now.addingTimeInterval(miss.lifetime))
    }

    func removeAll() {
        misses.removeAll()
    }
}

/// Answers that arrive in any order, judged by the tier they serve: the first
/// one that meets the expected tier wins at once; otherwise the best one
/// (the earliest among equals) once every source has answered or the window
/// has passed, whichever comes first.
///
/// Entries start in the order given, `initial` at first; one more starts
/// when an answer fails or falls short of the goal, or when `hedge` seconds
/// pass without one, so a quota is spent only as far as needed.
///
/// A slow answer (`isSlow`: an encrypted file that has to be downloaded whole
/// before it plays) does not win at once even at the expected tier: for
/// `slowGrace` seconds the race looks on for one that plays straight away.
///
/// Stepped relaxation (`steppedRelaxationEnabled`): when no answer meets the
/// expected tier, the acceptable floor drops one tier `relaxFirstStep`
/// seconds into the race and one more every `relaxStepInterval` seconds, and
/// the best answer so far wins as soon as it reaches the floor, instead of
/// waiting out the whole window. An answer meeting the expected tier still
/// wins at once (a slow one after `slowGrace`, as before), and a relaxed
/// winner is not upgraded afterwards. The spatial goal does not relax: it
/// keeps waiting `spatialWindow` for the spatial mix.
enum QualityRace {
    /// How long a ready answer below the expected tier waits for a better one.
    static let window: TimeInterval = 6
    /// How long a ready answer that meets the tier waits for the spatial mix.
    static let spatialWindow: TimeInterval = 3
    /// How long a slow answer that meets the goal waits for a quick one.
    static let slowGrace: TimeInterval = 2
    /// How much earlier than the race around it a nested race ends, so its
    /// best answer arrives while the outer race is still waiting.
    static let nestedLead: TimeInterval = 0.2
    /// How often a waiting race looks at its deadline, which may be pulled in.
    static let deadlinePoll: Duration = .milliseconds(100)
    /// Stepped relaxation of the acceptable tier while the expected tier has
    /// not arrived. Turning this off restores the plain window behaviour.
    static let steppedRelaxationEnabled = true
    /// How long the expected tier is waited for before the floor first drops.
    static let relaxFirstStep: TimeInterval = 1
    /// How often the floor drops one more tier after that.
    static let relaxStepInterval: TimeInterval = 0.5

    /// When a race stops waiting for a better tier. It can be pulled in, never
    /// pushed out. A race nested in another (the custom sources inside
    /// playback's race) follows the outer one's, `nestedLead` earlier, so the
    /// two never wait for each other's window.
    final class Deadline: @unchecked Sendable {
        private let lock = NSLock()
        private var end: ContinuousClock.Instant
        private let outer: Deadline?
        private let lead: Duration

        init(after seconds: TimeInterval, within outer: Deadline? = nil, lead: TimeInterval = QualityRace.nestedLead) {
            end = ContinuousClock.now + .seconds(max(0, seconds))
            self.outer = outer
            self.lead = .seconds(lead)
        }

        var instant: ContinuousClock.Instant {
            lock.lock()
            let own = end
            lock.unlock()
            guard let outer else { return own }
            return min(own, outer.instant - lead)
        }

        func pull(to instant: ContinuousClock.Instant) {
            lock.lock()
            end = min(end, instant)
            lock.unlock()
        }
    }

    /// A track-change guard bound to one playback resolution: the owner
    /// creates one generation per resolution, every race that resolution
    /// runs (the outer race and the custom sources' nested rounds alike)
    /// shares it, and starting the next playback resolution `advance()`s
    /// the previous one. Advancing retires the generation for good: a race
    /// that starts after the advance snapshots the new value yet is still
    /// not current, so a superseded resolution can never submit a winner,
    /// not even from a retry race it starts late. A race with no shared
    /// generation makes its own private one and advances that when the
    /// race task is cancelled; cancelling a race never advances a shared
    /// generation, so calling off a nested round (an outer winner, a
    /// timeout) cannot poison the resolution's other races or its retry.
    final class Generation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var retired = false

        func snapshot() -> Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.value
        }

        func advance() {
            self.lock.lock()
            self.value += 1
            self.retired = true
            self.lock.unlock()
        }

        func isCurrent(_ snapshot: Int) -> Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return !self.retired && self.value == snapshot
        }
    }

    /// The generation of the playback resolution running in this task, set
    /// by `PlaybackSourceResolver` around the whole resolution. Child
    /// tasks inherit it, so the custom sources' nested races share the
    /// resolution's generation without it being threaded through every
    /// resolver in between. Nil outside a playback resolution (prefetch
    /// binds its own, unshared one the same way).
    @TaskLocal static var boundGeneration: Generation?

    /// The lowest tier rank a relaxed race accepts `elapsed` seconds in:
    /// the needed rank until `relaxFirstStep`, then one rank lower every
    /// `relaxStepInterval`, never below the lowest tier.
    private static func relaxedFloor(neededRank: Int, elapsed: TimeInterval) -> Int {
        guard elapsed >= Self.relaxFirstStep else { return neededRank }
        let stepsDown = 1 + Int((elapsed - Self.relaxFirstStep) / Self.relaxStepInterval)
        return max(0, neededRank - stepsDown)
    }

    enum Answer<T: Sendable>: Sendable {
        case found(T, AudioQuality?)
        /// The reason, and whatever the source returned that still matters.
        case failed(String, T?)
    }

    /// What a race is after: the slider's tier, whether the master tier must
    /// be the master tier (the "母带" stop) rather than the best on offer (the
    /// "最高" stop, met by high-resolution lossless, where custom sources top
    /// out), and whether the spatial mix is wanted first.
    struct Goal: Sendable, Equatable, Codable {
        var wanted: AudioQuality
        var strict = false
        var spatial = false

        /// Whether an answer that was the best for this goal is also the best
        /// for `other`: the same kind of goal, asking no higher a tier.
        func covers(_ other: Goal) -> Bool {
            strict == other.strict && spatial == other.spatial
                && DownloadSourceSearch.rank(wanted) >= DownloadSourceSearch.rank(other.wanted)
        }

        @MainActor static var current: Goal {
            let settings = SettingsManager.shared
            return Goal(wanted: settings.preferredPlaybackQuality, strict: !settings.alwaysHighestAudioQuality,
                        spatial: settings.preferSpatialAudio)
        }

        /// The lowest tier rank that meets this goal's tier: the wanted tier
        /// itself when strict, otherwise no higher than high-resolution
        /// lossless, where custom sources top out.
        var neededRank: Int {
            let wantedRank = DownloadSourceSearch.rank(self.wanted)
            return self.strict ? wantedRank : min(wantedRank, DownloadSourceSearch.rank(.hires))
        }

        /// The tier alone; the spatial mix is judged separately.
        func meetsTier(_ served: AudioQuality?) -> Bool {
            guard let served else { return false }
            return DownloadSourceSearch.rank(served) >= self.neededRank
        }

        /// Wins at once: the spatial mix when it is wanted, else the tier.
        func meets(_ served: AudioQuality?) -> Bool {
            spatial ? served == .sky : meetsTier(served)
        }
    }

    static func meets(_ served: AudioQuality?, wanted: AudioQuality) -> Bool {
        Goal(wanted: wanted).meets(served)
    }

    private enum Event<T: Sendable>: Sendable {
        case answered(Int, Answer<T>)
        case windowEnded
        /// No answer came for a while: start one more entry.
        case hedge(Int)
        /// A slow answer has waited long enough for a quick one.
        case graceEnded
        /// The acceptable floor drops one more tier.
        case relax
    }

    /// Set from a race's cancellation handler, which may run on another
    /// thread, and read once the race has joined its entries: a cancelled
    /// race submits no winner, without advancing a shared generation.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Collects race events from unstructured tasks into a stream.
    private final class EventSink<T: Sendable>: @unchecked Sendable {
        var continuation: AsyncStream<Event<T>>.Continuation?
        private(set) var tasks: [Task<Void, Never>] = []

        func spawn(_ work: @escaping @Sendable () async -> Event<T>) {
            tasks.append(Task { [weak self] in
                let event = await work()
                self?.continuation?.yield(event)
            })
        }

        func finish() {
            tasks.forEach { $0.cancel() }
            continuation?.finish()
        }
    }

    static func run<T: Sendable>(
        _ entries: [@Sendable () async -> Answer<T>],
        wanted: AudioQuality,
        window: TimeInterval = QualityRace.window,
        initial: Int = .max,
        hedge: TimeInterval? = nil,
        slowGrace: TimeInterval = QualityRace.slowGrace,
        isSlow: (@Sendable (T) -> Bool)? = nil,
        generation: Generation? = nil
    ) async -> (winner: Int?, answers: [Answer<T>?]) {
        await run(entries, goal: Goal(wanted: wanted), window: window, initial: initial, hedge: hedge,
                  slowGrace: slowGrace, isSlow: isSlow, generation: generation)
    }

    /// When nothing wins at once: the spatial mix if it was wanted and came,
    /// then the first answer meeting the tier, then the highest tier.
    ///
    /// - Parameters:
    ///   - deadline: what the race goes by instead of `window`, when it is
    ///     shared with a race nested in one of the entries.
    ///   - catchUp: once the first `lead` entries have all answered and one
    ///     of them has a stream, the others have at most `seconds` more to
    ///     beat it, rather than the rest of the window.
    ///   - generation: the owning resolution's generation, advanced by
    ///     the owner when the next playback resolution supersedes it; a
    ///     race whose generation has moved on submits no winner. Without
    ///     one, the task's `boundGeneration` is shared the same way, and
    ///     with neither the race makes a private generation that
    ///     cancelling the race task advances. Cancelling a race never
    ///     advances a shared generation.
    static func run<T: Sendable>(
        _ entries: [@Sendable () async -> Answer<T>],
        goal: Goal,
        window: TimeInterval = QualityRace.window,
        deadline shared: Deadline? = nil,
        initial: Int = .max,
        hedge: TimeInterval? = nil,
        catchUp: (lead: Int, seconds: TimeInterval)? = nil,
        slowGrace: TimeInterval = QualityRace.slowGrace,
        isSlow: (@Sendable (T) -> Bool)? = nil,
        generation: Generation? = nil
    ) async -> (winner: Int?, answers: [Answer<T>?]) {
        guard !entries.isEmpty else { return (nil, []) }
        let deadline = shared ?? Deadline(after: window)
        // An explicit generation wins over the bound one; either is shared
        // with the owning resolution and must survive this race being
        // called off. Only a generation made here is private to the race.
        let sharedGeneration = generation ?? Self.boundGeneration
        let activeGeneration = sharedGeneration ?? Generation()
        let generationSnapshot = activeGeneration.snapshot()
        // The owning resolution was already superseded: ask nobody.
        guard activeGeneration.isCurrent(generationSnapshot) else {
            return (nil, Array(repeating: nil, count: entries.count))
        }
        let cancelled = CancelFlag()
        let raceStart = ContinuousClock.now
        // Stepped relaxation applies to the tier alone; the spatial goal
        // keeps its spatial window, and a goal already at the lowest tier
        // has nothing to relax to.
        let relaxes = Self.steppedRelaxationEnabled && !goal.spatial && goal.neededRank > 0
        // Unstructured tasks feeding a stream, not a task group: group
        // child-result delivery can abort in newer-compiler builds.
        let sink = EventSink<T>()
        let stream = AsyncStream<Event<T>> { sink.continuation = $0 }
        var pending = 0
        func spawn(_ work: @escaping @Sendable () async -> Event<T>) {
            pending += 1
            sink.spawn(work)
        }
        // One relaxation tick at a time, until the floor reaches the lowest
        // tier; the tick only wakes the race, the floor itself is judged
        // from the elapsed time, so an answer landing after a drop wins on
        // arrival rather than at the next tick.
        var relaxStep = 0
        func spawnRelaxTick() {
            guard relaxes, relaxStep < goal.neededRank else { return }
            let delay = relaxStep == 0 ? QualityRace.relaxFirstStep : QualityRace.relaxStepInterval
            relaxStep += 1
            spawn {
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                return .relax
            }
        }
        var started = 0
        var hedgeRound = 0
        for index in 0..<min(max(1, initial), entries.count) {
            let entry = entries[index]
            spawn { .answered(index, await entry()) }
            started += 1
        }
        if let hedge, started < entries.count {
            let round = hedgeRound
            spawn {
                try? await Task.sleep(nanoseconds: UInt64(max(0, hedge) * 1_000_000_000))
                return .hedge(round)
            }
        }
        spawn {
            // The deadline may be pulled in while the race waits.
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let left = deadline.instant - clock.now
                if left <= .zero { break }
                try? await Task.sleep(for: min(left, QualityRace.deadlinePoll))
            }
            return .windowEnded
        }
        spawnRelaxTick()

        var answers: [Answer<T>?] = Array(repeating: nil, count: entries.count)
        var remaining = entries.count
        var best: (index: Int, rank: Int, tierRank: Int?)?
        var windowEnded = false
        var graceStarted = false
        var graceEnded = false
        var leadAnswered = 0
        var caughtUp = false
        var outcome: (winner: Int?, answers: [Answer<T>?])?
        await withTaskCancellationHandler {
            race: for await event in stream {
                pending -= 1
                // The track moved on: submit nothing from this race.
                guard activeGeneration.isCurrent(generationSnapshot) else { break race }
                var startNext = 0
                switch event {
                case .answered(let index, let answer):
                    answers[index] = answer
                    remaining -= 1
                    if let catchUp, index < catchUp.lead { leadAnswered += 1 }
                    if case .found(let value, let served) = answer {
                        let slow = isSlow?(value) == true
                        if goal.meets(served), !slow { outcome = (index, answers); break race }
                        // Only reached with the spatial mix wanted, or for a
                        // slow answer: one meeting the goal, then the tier,
                        // outranks every other one; a quick one beats a slow
                        // one of the same rank.
                        var rank = goal.meets(served) ? 200 : goal.meetsTier(served) ? 100
                            : (served.map(DownloadSourceSearch.rank) ?? -1) * 2
                        if !slow { rank += 1 }
                        if best == nil || rank > best!.rank {
                            best = (index, rank, served.map(DownloadSourceSearch.rank))
                        }
                        if slow, goal.meets(served), !graceStarted {
                            graceStarted = true
                            spawn {
                                try? await Task.sleep(nanoseconds: UInt64(max(0, slowGrace) * 1_000_000_000))
                                return .graceEnded
                            }
                            // Look for a quick one while the slow one waits.
                            startNext += 1
                        }
                    }
                    // A failure or an answer short of the goal: look further.
                    startNext += 1
                case .windowEnded:
                    windowEnded = true
                case .graceEnded:
                    graceEnded = true
                case .hedge(let round):
                    startNext = round == hedgeRound ? 1 : 0
                case .relax:
                    spawnRelaxTick()
                }
                if graceEnded, let best, best.rank >= 200 { outcome = (best.index, answers); break race }
                // Stepped relaxation: the best answer so far wins once it
                // reaches the dropped floor, without waiting out the window
                // or starting further entries. A goal-meeting answer (rank
                // 200, the slow one still in its grace) never wins this way.
                if relaxes, let best, best.rank < 200, let tierRank = best.tierRank {
                    let elapsed = raceStart.duration(to: ContinuousClock.now).components
                    let seconds = TimeInterval(elapsed.seconds)
                        + TimeInterval(elapsed.attoseconds) / 1_000_000_000_000_000_000
                    if tierRank >= QualityRace.relaxedFloor(neededRank: goal.neededRank, elapsed: seconds) {
                        outcome = (best.index, answers)
                        break race
                    }
                }
                if let catchUp, !caughtUp, best != nil, leadAnswered >= min(catchUp.lead, entries.count) {
                    caughtUp = true
                    deadline.pull(to: ContinuousClock.now + .seconds(max(0, catchUp.seconds)))
                }
                for _ in 0..<startNext where started < entries.count && !(windowEnded && best != nil) {
                    let index = started
                    let entry = entries[index]
                    spawn { .answered(index, await entry()) }
                    started += 1
                    hedgeRound += 1
                    if let hedge, started < entries.count {
                        let round = hedgeRound
                        spawn {
                            try? await Task.sleep(nanoseconds: UInt64(max(0, hedge) * 1_000_000_000))
                            return .hedge(round)
                        }
                    }
                }
                if let best, windowEnded || remaining == 0 { outcome = (best.index, answers); break race }
                if remaining == 0 || pending == 0 { break race }
            }
        } onCancel: {
            // Only end the stream here: onCancel can run on another thread,
            // and the post-loop finish() cancels the tasks on this thread.
            // The flag keeps this race from submitting a winner. A private
            // generation is advanced as well; a shared one is not, since
            // this race being called off (an outer winner, a timeout) says
            // nothing about the owning resolution, whose other races and
            // retry must stay current. Only the owner advances a shared
            // generation, when the next playback resolution supersedes it.
            cancelled.set()
            if sharedGeneration == nil { activeGeneration.advance() }
            sink.continuation?.finish()
        }
        sink.finish()
        // Join every spawned task before returning, as the task group this
        // replaced guaranteed: entry closures may mutate state the caller
        // reads next (CustomAudioSource's per-round EntryState), so no
        // loser may still be running here. Cancelled entries finish
        // promptly: they check cancellation per step and their waits
        // resume on cancel.
        for task in sink.tasks { await task.value }
        // Submit the winner only if this race was not called off and its
        // generation is still the current one.
        guard !cancelled.isSet, activeGeneration.isCurrent(generationSnapshot) else { return (nil, answers) }
        return outcome ?? (best?.index, answers)
    }
}
