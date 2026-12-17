import Foundation

/// The Qishui feed continuation as one state machine, extracted from
/// `PlayerService`: a background prefetch (three or fewer songs left), a
/// blocking wait (the queue ran dry), and a scene start, with retries, a
/// fresh-session fallback, and a failure cooldown.
///
/// Invalidation is by *session*, not by song: only replacing the queue,
/// switching scene, or resetting the player (`reset` / `startScene`) kills an
/// in-flight batch. Track changes, seeks and pauses merely drop the waiting
/// intent (and a pending scene start); the batch keeps loading in the
/// background, retries included, and appends when it lands — so skipping
/// around near the end of a feed no longer restarts the request cycle, and a
/// seek inside the last song never degrades into a blocking load.
///
/// The waiting path is bounded: each feed call gets a short timeout instead
/// of the plugin's 20 s, and the spinner gives up after `waitTimeout`,
/// downgrading to a background load rather than cancelling it. A background
/// cycle that finally fails cools down before the next prefetch, so a dead
/// feed is not re-asked eight times per song; reaching the queue's end (or
/// pressing play on a drained queue) always bypasses the cooldown.
@MainActor
final class QishuiFeedLoader {
    /// Why playback is blocked on a batch, and what success should do.
    /// `autoplay` is the intent captured when the wait began (auto-advance
    /// and resume-after-drain play the next song; a paused skip only selects
    /// it), so the outcome does not depend on whether a prefetch happened to
    /// be in flight. `drained` sticks once the queue is really empty.
    struct Waiting: Equatable {
        var userInitiated: Bool
        var autoplay: Bool
        var drained: Bool
    }

    /// The queue snapshot exclusions and dedupe are computed from. Read
    /// fresh at every attempt and again when a batch lands, so queue edits
    /// and track changes during a load are honoured.
    struct Context {
        var activeQueue: [Track]
        var currentIndex: Int
        var playNext: [Track]
        var currentTrack: Track?
        var progress: TimeInterval
        var isPlaying: Bool
    }

    /// One feed request. `played == nil` reports the loader's own history.
    typealias Fetch = (QishuiFeedState, [Track], [QishuiPlayedMedia]?, TimeInterval,
                       @escaping (Result<(tracks: [Track], state: QishuiFeedState), Error>) -> Void) -> Void

    // Budgets. A feed call is one plugin request; 8 s is plenty for it and
    // far below the plugin host's 20 s default. The wait cap bounds the
    // spinner even when every attempt hangs: 8+1+8+2+8 already spends 27 s.
    nonisolated static let attemptTimeout: TimeInterval = 8
    nonisolated static let waitTimeout: TimeInterval = 30
    nonisolated static let failureCooldown: TimeInterval = 120
    nonisolated static let maxRetries = 3
    nonisolated static let retryDelays: [TimeInterval] = [1, 2, 4]

    var contextProvider: () -> Context = {
        Context(activeQueue: [], currentIndex: -1, playNext: [], currentTrack: nil,
                progress: 0, isPlaying: false)
    }
    /// `isLoading` / `pendingScene` changed; the player mirrors them into
    /// its published state.
    var onStateChange: () -> Void = {}
    /// The newest cursor/requestCount, even from an empty batch.
    var onFeedState: (QishuiFeedState) -> Void = { _ in }
    /// Songs to append to the queue (and its shuffled twin).
    var onAppend: ([Track]) -> Void = { _ in }
    /// A cycle settled (appended or gave up): persist the queue/feed state.
    var onSettled: () -> Void = {}
    var onWaitingSuccess: (Waiting) -> Void = { _ in }
    var onWaitingFailure: (Waiting, String) -> Void = { _, _ in }
    /// The spinner timed out; the batch continues in the background.
    var onWaitTimeout: (Waiting) -> Void = { _ in }
    /// A background batch landed; re-check whether another is already due.
    var onBackgroundSuccess: () -> Void = {}
    var onSceneSuccess: ([Track], QishuiFeedState) -> Void = { _, _ in }
    var onSceneFailure: (String) -> Void = { _ in }

    private(set) var pendingScene: QishuiListeningScene?
    /// Playback is stuck at the end of the feed: pressing play advances
    /// (retrying the load) instead of replaying the last song.
    private(set) var drained = false

    /// Blocking load only (scene start or waiting): drives the spinner.
    var isLoading: Bool { pendingScene != nil || load?.waiting != nil }
    /// Any continuation batch in flight, background included.
    var isLoadActive: Bool { load != nil }
    /// A failed background cycle is cooling down; waiting loads bypass it.
    var isCoolingDown: Bool {
        cooldownUntil.map { ContinuousClock.now < $0 } ?? false
    }

    private struct Load {
        var state: QishuiFeedState
        var isFallback: Bool
        var retriesUsed: Int
        var waiting: Waiting?
        var waitDeadline: ContinuousClock.Instant?
    }

    private var load: Load?
    /// Bumped only when a session is invalidated; callbacks from an older
    /// generation are stale and must not append. Track changes and seeks do
    /// not touch it.
    private var generation = 0
    private var retryTask: Task<Void, Never>?
    private var waitTask: Task<Void, Never>?
    private var cooldownUntil: ContinuousClock.Instant?
    private var cooldownLogged = false

    private let continuation = QishuiQueueContinuation()
    private let attemptTimeout: TimeInterval
    private let waitTimeout: TimeInterval
    private let failureCooldown: TimeInterval
    private let retryDelays: [TimeInterval]
    private let fetchOverride: Fetch?

    init(attemptTimeout: TimeInterval = QishuiFeedLoader.attemptTimeout,
         waitTimeout: TimeInterval = QishuiFeedLoader.waitTimeout,
         failureCooldown: TimeInterval = QishuiFeedLoader.failureCooldown,
         retryDelays: [TimeInterval] = QishuiFeedLoader.retryDelays,
         fetch: Fetch? = nil) {
        self.attemptTimeout = attemptTimeout
        self.waitTimeout = waitTimeout
        self.failureCooldown = failureCooldown
        self.retryDelays = retryDelays
        self.fetchOverride = fetch
    }

    /// Remembers how much of a song was heard, reported with the next batch.
    func record(_ track: Track?, position: TimeInterval) {
        continuation.record(track, position: position)
    }

    // MARK: - Session invalidation

    /// The queue is being replaced: kill any batch or scene start and forget
    /// the played history and cooldown.
    func reset() {
        invalidate(reason: "reset")
        continuation.reset()
        drained = false
        cooldownUntil = nil
        onStateChange()
    }

    private func invalidate(reason: String) {
        if load != nil || pendingScene != nil {
            PlaybackDiagnostics.note("qishui feed cancel reason=\(reason) active=\(load != nil) "
                + "waiting=\(load?.waiting != nil) scene=\(pendingScene != nil)")
        }
        generation += 1
        retryTask?.cancel(); retryTask = nil
        waitTask?.cancel(); waitTask = nil
        continuation.cancel()
        load = nil
        pendingScene = nil
    }

    // MARK: - Playback events that only drop intent

    /// A different song is current (skip, jump, insert, auto-advance,
    /// AutoMix hand-over): a pending scene start is abandoned and a waiting
    /// skip no longer applies, but the batch itself keeps loading.
    func noteTrackChanged() {
        cancelScene(reason: "track change")
        downgradeWaiting(reason: "track change")
        drained = false
    }

    /// Pausing abandons a scene start and any waiting autoplay; the batch
    /// continues in the background and appends silently. `drained` is kept,
    /// so pressing play on a drained queue still advances.
    func notePaused() {
        cancelScene(reason: "pause")
        downgradeWaiting(reason: "pause")
    }

    /// Seeking inside the current song cancels the skip intent (and a scene
    /// start), never the batch; the caller re-checks the background prefetch
    /// afterwards so the last song does not degrade into a blocking load.
    func noteSeek() {
        cancelScene(reason: "seek")
        downgradeWaiting(reason: "seek")
        drained = false
    }

    /// Next/advance while a scene is loading abandons the scene and walks
    /// the old queue instead.
    func cancelScene() {
        cancelScene(reason: "advance")
    }

    private func cancelScene(reason: String) {
        guard pendingScene != nil else { return }
        PlaybackDiagnostics.note("qishui feed scene cancel reason=\(reason)")
        generation += 1
        continuation.cancel()
        pendingScene = nil
        onStateChange()
    }

    private func downgradeWaiting(reason: String) {
        guard var current = load, current.waiting != nil else { return }
        PlaybackDiagnostics.note("qishui feed wait downgraded reason=\(reason) "
            + "retries=\(current.retriesUsed) fallback=\(current.isFallback)")
        current.waiting = nil
        current.waitDeadline = nil
        load = current
        waitTask?.cancel(); waitTask = nil
        onStateChange()
    }

    // MARK: - Starting loads

    /// Starts a listening scene, replacing whatever session was running.
    func startScene(_ scene: QishuiListeningScene, excluding: [Track],
                    played: [QishuiPlayedMedia]) {
        invalidate(reason: "scene switch")
        drained = false
        cooldownUntil = nil
        pendingScene = scene
        onStateChange()
        let state = QishuiFeedState(kind: .scene(scene),
                                    startedAt: Int64(Date().timeIntervalSince1970))
        let generation = generation
        fetch(state, excluding, played, attemptTimeout) { [weak self] result in
            guard let self, generation == self.generation, self.pendingScene == scene else { return }
            self.pendingScene = nil
            self.onStateChange()
            switch result {
            case .success(let batch):
                PlaybackDiagnostics.note("qishui feed scene batch count=\(batch.tracks.count) "
                    + "hasMore=\(batch.state.hasMore)")
                self.onSceneSuccess(batch.tracks, batch.state)
            case .failure(let error):
                PlaybackDiagnostics.note("qishui feed scene failed error=\(error.localizedDescription)")
                self.onSceneFailure(error.localizedDescription)
            }
        }
    }

    /// Background prefetch. Returns false when a batch is already running, a
    /// scene is starting, or the failure cooldown is still in force.
    @discardableResult
    func beginBackground(state: QishuiFeedState) -> Bool {
        guard load == nil, pendingScene == nil else { return false }
        if let cooldownUntil, ContinuousClock.now < cooldownUntil {
            if !cooldownLogged {
                cooldownLogged = true
                let remaining = Int(ContinuousClock.now.duration(to: cooldownUntil).components.seconds)
                PlaybackDiagnostics.note("qishui feed prefetch cooldown remaining=\(remaining)s")
            }
            return false
        }
        startLoad(state: state, waiting: nil)
        return true
    }

    /// Playback reached the end of the queue: start a batch, or upgrade the
    /// in-flight background one to a wait. The wait deadline is set on first
    /// entry and never extended by re-pressing next. Cooldown never applies.
    func beginWaiting(state: QishuiFeedState, userInitiated: Bool, autoplay: Bool) {
        let context = contextProvider()
        let waiting = Waiting(userInitiated: userInitiated, autoplay: autoplay,
                              drained: !userInitiated || !context.isPlaying)
        guard var current = load else {
            startLoad(state: state, waiting: waiting)
            return
        }
        if let existing = current.waiting {
            // Merge intents: autoplay and drained only ever latch on.
            current.waiting = Waiting(userInitiated: userInitiated,
                                      autoplay: existing.autoplay || autoplay,
                                      drained: existing.drained || waiting.drained)
        } else {
            current.waiting = waiting
            current.waitDeadline = ContinuousClock.now + .seconds(waitTimeout)
            scheduleWaitDeadline()
        }
        load = current
        drained = current.waiting?.drained ?? drained
        PlaybackDiagnostics.note("qishui feed wait userInitiated=\(userInitiated) "
            + "autoplay=\(current.waiting?.autoplay ?? autoplay) drained=\(drained) "
            + "playing=\(context.isPlaying) retries=\(current.retriesUsed) fallback=\(current.isFallback)")
        onStateChange()
    }

    private func startLoad(state: QishuiFeedState, waiting: Waiting?) {
        generation += 1
        cooldownUntil = nil
        let context = contextProvider()
        continuation.record(context.currentTrack, position: context.progress)
        if let waiting {
            drained = waiting.drained
            PlaybackDiagnostics.note("qishui feed wait userInitiated=\(waiting.userInitiated) "
                + "autoplay=\(waiting.autoplay) drained=\(waiting.drained) playing=\(context.isPlaying)")
        }
        if state.hasMore {
            load = Load(state: state, isFallback: false, retriesUsed: 0, waiting: waiting,
                        waitDeadline: waiting == nil ? nil : ContinuousClock.now + .seconds(waitTimeout))
        } else {
            // The session says it is exhausted; do not stop, open a fresh one.
            PlaybackDiagnostics.note("qishui feed hasMore=false requestCount=\(state.requestCount) -> fallback session")
            load = Load(state: Self.fallbackState(from: state), isFallback: true, retriesUsed: 0,
                        waiting: waiting,
                        waitDeadline: waiting == nil ? nil : ContinuousClock.now + .seconds(waitTimeout))
        }
        if waiting != nil { scheduleWaitDeadline() }
        onStateChange()
        attempt()
    }

    /// A fresh feed session for the same scene/radio, used when the current
    /// session fails repeatedly or reports no more songs.
    private static func fallbackState(from state: QishuiFeedState) -> QishuiFeedState {
        QishuiFeedState(kind: state.kind, startedAt: Int64(Date().timeIntervalSince1970),
                        requestCount: 0, cursor: "", hasMore: true)
    }

    // MARK: - Attempts

    private func attempt() {
        guard let current = load else { return }
        let generation = generation
        let context = contextProvider()
        // One protected window for both sides of the request: what the
        // server is told to exclude is exactly what dedupe drops on return,
        // so a long session cannot have every returned song discarded as a
        // duplicate the server was never told about.
        let protected = PlaybackAdvancePlan.qishuiProtected(
            queue: context.activeQueue, currentIndex: context.currentIndex,
            playNext: context.playNext, current: context.currentTrack)
        var timeout = attemptTimeout
        if let deadline = current.waitDeadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            timeout = min(timeout, max(0.5, Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18))
        }
        PlaybackDiagnostics.note("qishui feed attempt fallback=\(current.isFallback) "
            + "retries=\(current.retriesUsed) requestCount=\(current.state.requestCount) "
            + "hasMore=\(current.state.hasMore) excluded=\(protected.count) "
            + "waiting=\(current.waiting != nil) timeout=\(Int(timeout))s")
        fetch(current.state, protected, nil, timeout) { [weak self] result in
            guard let self, generation == self.generation, self.load != nil else { return }
            switch result {
            case .success(let batch):
                self.handleSuccess(batch, attemptState: current.state)
            case .failure(let error):
                PlaybackDiagnostics.note("qishui feed failed error=\(error.localizedDescription) "
                    + "requestCount=\(current.state.requestCount) hasMore=\(current.state.hasMore) "
                    + "retries=\(current.retriesUsed) fallback=\(current.isFallback)")
                self.handleFailure(state: current.state, message: error.localizedDescription,
                                   allowRetry: true)
            }
        }
    }

    private func handleSuccess(_ batch: (tracks: [Track], state: QishuiFeedState),
                               attemptState: QishuiFeedState) {
        guard var current = load else { return }
        // Keep the newest cursor/requestCount even for an empty batch, so a
        // later attempt continues from there.
        current.state = batch.state
        load = current
        onFeedState(batch.state)
        let context = contextProvider()
        let protected = PlaybackAdvancePlan.qishuiProtected(
            queue: context.activeQueue, currentIndex: context.currentIndex,
            playNext: context.playNext, current: context.currentTrack)
        let appendable = PlaybackAdvancePlan.qishuiAppendable(batch.tracks, protected: protected)
        PlaybackDiagnostics.note("qishui feed batch count=\(batch.tracks.count) appended=\(appendable.count) "
            + "hasMore=\(batch.state.hasMore) requestCount=\(attemptState.requestCount)->\(batch.state.requestCount) "
            + "cursorChanged=\(batch.state.cursor != attemptState.cursor) "
            + "retries=\(current.retriesUsed) fallback=\(current.isFallback)")
        guard !appendable.isEmpty else {
            // An empty (or all-protected) batch from an exhausted session
            // goes straight to the fallback; otherwise it retries like a
            // failure, advancing the cursor each time.
            handleFailure(state: batch.state,
                          message: String(localized: "汽水暂时没有新的推荐歌曲"),
                          allowRetry: batch.state.hasMore)
            return
        }
        cooldownUntil = nil
        onAppend(appendable)
        let waiting = finishLoad()
        onSettled()
        if let waiting {
            onWaitingSuccess(waiting)
        } else {
            onBackgroundSuccess()
        }
    }

    /// One attempt failed or came back empty: retry up to three times
    /// (1s/2s/4s apart), then open a fresh session, then give up. The retry
    /// budget lives in the load, so it survives track changes and seeks. A
    /// background give-up stays silent and cools down; only a queue that is
    /// actually waiting reports.
    private func handleFailure(state: QishuiFeedState, message: String, allowRetry: Bool) {
        guard var current = load else { return }
        if allowRetry, current.retriesUsed < Self.maxRetries {
            let delay = retryDelays[min(current.retriesUsed, retryDelays.count - 1)]
            PlaybackDiagnostics.note("qishui feed retry \(current.retriesUsed + 1)/\(Self.maxRetries) "
                + "in \(delay)s fallback=\(current.isFallback)")
            current.state = state
            current.retriesUsed += 1
            load = current
            let generation = generation
            retryTask?.cancel()
            retryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, generation == self.generation,
                      self.load != nil else { return }
                self.retryTask = nil
                self.attempt()
            }
            return
        }
        if !current.isFallback {
            PlaybackDiagnostics.note("qishui feed exhausted retries=\(current.retriesUsed) -> fallback session")
            current.state = Self.fallbackState(from: state)
            current.isFallback = true
            current.retriesUsed = 0
            load = current
            attempt()
            return
        }
        cooldownUntil = ContinuousClock.now + .seconds(failureCooldown)
        cooldownLogged = false
        let waiting = finishLoad()
        if let waiting { drained = waiting.drained }
        PlaybackDiagnostics.note("qishui feed gave up waiting=\(waiting != nil) "
            + "cooldown=\(Int(failureCooldown))s message=\(message)")
        onSettled()
        if let waiting {
            onWaitingFailure(waiting, message)
        }
    }

    /// Clears the load (and its timers) before any callback, so a callback
    /// that immediately advances or re-checks the prefetch sees an idle
    /// loader. Returns the waiting intent it carried.
    private func finishLoad() -> Waiting? {
        let waiting = load?.waiting
        load = nil
        retryTask?.cancel(); retryTask = nil
        waitTask?.cancel(); waitTask = nil
        onStateChange()
        return waiting
    }

    /// The spinner's total budget. On expiry the wait downgrades to a
    /// background load — the batch is not cancelled — and `drained` stays as
    /// it was, so pressing play re-enters the wait on the same batch.
    private func scheduleWaitDeadline() {
        waitTask?.cancel()
        let generation = generation
        let timeout = waitTimeout
        waitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled, generation == self.generation,
                  var current = self.load, let waiting = current.waiting else { return }
            PlaybackDiagnostics.note("qishui feed wait timeout after \(Int(timeout))s "
                + "drained=\(waiting.drained) retries=\(current.retriesUsed) fallback=\(current.isFallback) "
                + "-> background")
            current.waiting = nil
            current.waitDeadline = nil
            self.load = current
            self.drained = waiting.drained
            self.waitTask = nil
            self.onStateChange()
            self.onWaitTimeout(waiting)
        }
    }

    private func fetch(_ state: QishuiFeedState, _ excluding: [Track],
                       _ played: [QishuiPlayedMedia]?, _ timeout: TimeInterval,
                       completion: @escaping (Result<(tracks: [Track], state: QishuiFeedState), Error>) -> Void) {
        if let fetchOverride {
            fetchOverride(state, excluding, played, timeout, completion)
        } else {
            continuation.load(state, excluding: excluding, played: played,
                              timeout: timeout, completion: completion)
        }
    }
}
