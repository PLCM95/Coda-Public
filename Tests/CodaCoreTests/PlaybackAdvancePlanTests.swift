import Foundation
import Testing
@testable import CodaCore

private func advanceTrack(_ id: Int) throws -> Track {
    try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject: ["id": id, "name": "Track \(id)", "dt": 3000]))
}

private func feed(hasMore: Bool) -> QishuiFeedState {
    QishuiFeedState(kind: .scene(QishuiListeningScene(title: "Scene", mode: "scene", sceneID: nil)),
                    startedAt: 0, hasMore: hasMore)
}

private func nextStep(count: Int = 3, at index: Int = 0, playNext: Bool = false, fm: Bool = false,
                      offline: Bool = false, repeatMode: RepeatMode = .off,
                      qishui: QishuiFeedState? = nil, loading: Bool = false) -> PlaybackAdvancePlan.Next {
    PlaybackAdvancePlan.next(queueCount: count, currentIndex: index, hasPlayNext: playNext, isFM: fm,
                             offlineHasCandidates: offline, repeatMode: repeatMode,
                             qishuiFeed: qishui, isLoadingQishuiFeed: loading)
}

@Suite("Next and previous track decisions")
struct PlaybackAdvancePlanTests {
    @Test func sourcesAreCheckedInPriorityOrder() {
        #expect(nextStep(playNext: true, fm: true, offline: true) == .offline)
        #expect(nextStep(playNext: true, fm: true) == .personalFM)
        #expect(nextStep(playNext: true) == .playNext)
        #expect(nextStep(at: 0) == .queue(index: 1))
        #expect(nextStep(count: 0) == .idle)
    }

    @Test func queueEndWrapsOnlyWithRepeatAll() {
        #expect(nextStep(at: 2) == .endOfQueue)
        #expect(nextStep(at: 2, repeatMode: .one) == .endOfQueue)
        #expect(nextStep(at: 2, repeatMode: .all) == .queue(index: 0))
    }

    @Test func qishuiStreamLoadsMoreInsteadOfWrapping() {
        let more = feed(hasMore: true)
        #expect(nextStep(at: 2, repeatMode: .all, qishui: more) == .loadMoreQishui(more))
        #expect(nextStep(at: 2, qishui: more, loading: true) == .waitForQishui)
        // hasMore == false falls back to a fresh session instead of ending.
        let exhausted = feed(hasMore: false)
        #expect(nextStep(at: 2, repeatMode: .all, qishui: exhausted) == .loadMoreQishui(exhausted))
        #expect(nextStep(at: 2, qishui: exhausted, loading: true) == .waitForQishui)
        #expect(nextStep(at: 0, qishui: more) == .queue(index: 1))
    }

    @Test func previousAlwaysChangesTrackAndWrapsOnlyWhenUseful() {
        #expect(PlaybackAdvancePlan.previousIndex(queueCount: 3, currentIndex: 2, isFM: false, repeatMode: .off) == 1)
        #expect(PlaybackAdvancePlan.previousIndex(queueCount: 3, currentIndex: 0, isFM: false, repeatMode: .off) == nil)
        #expect(PlaybackAdvancePlan.previousIndex(queueCount: 3, currentIndex: 0, isFM: false, repeatMode: .all) == 2)
        #expect(PlaybackAdvancePlan.previousIndex(queueCount: 1, currentIndex: 0, isFM: false, repeatMode: .all) == nil)
        #expect(PlaybackAdvancePlan.previousIndex(queueCount: 3, currentIndex: 2, isFM: true, repeatMode: .all) == nil)
        #expect(PlaybackAdvancePlan.previousIndex(queueCount: 0, currentIndex: 0, isFM: false, repeatMode: .all) == nil)
    }

    @Test func qishuiProtectedKeepsTheRecentWindowAndUpcoming() throws {
        // 250 played (current is the last), two still queued after a jump
        // back is not this shape: current at 247, upcoming 248/249.
        let queue = try (0..<250).map { try advanceTrack($0) }
        let protected = try PlaybackAdvancePlan.qishuiProtected(
            queue: queue, currentIndex: 247,
            playNext: [advanceTrack(900)], current: advanceTrack(247))
        // Recent window: 48...247 (200 songs), upcoming 248/249, play-next.
        #expect(protected.count == 203)
        #expect(protected.first?.id == 48)
        #expect(protected.suffix(3).map(\.id) == [248, 249, 900])
    }

    @Test func qishuiAppendableUsesTheSameWindowAsExclusions() throws {
        // A song played longer ago than the window may come back; protected
        // and intra-batch repeats are dropped. This is the long-session
        // case that used to discard the whole batch.
        let queue = try (0..<250).map { try advanceTrack($0) }
        let protected = PlaybackAdvancePlan.qishuiProtected(
            queue: queue, currentIndex: 249, playNext: [], current: queue[249])
        let batch = try [10, 100, 100, 251].map { try advanceTrack($0) }
        let appendable = PlaybackAdvancePlan.qishuiAppendable(batch, protected: protected)
        #expect(appendable.map(\.id) == [10, 251])
    }

    @MainActor @Test func fmRefillRetriesThenReportsFailure() async throws {
        var calls = 0
        let failed = await PersonalFMRefill.load(fetch: { calls += 1; return [] },
                                                 retryDelay: .zero, isCurrent: { true })
        #expect(failed == .failed)
        #expect(calls == 3)

        calls = 0
        let track = try advanceTrack(7)
        let loaded = await PersonalFMRefill.load(fetch: {
            calls += 1
            if calls < 2 { throw URLError(.timedOut) }
            return [track]
        }, retryDelay: .zero, isCurrent: { true })
        #expect(loaded == .loaded([track]))
        #expect(calls == 2)

        let superseded = await PersonalFMRefill.load(fetch: { [track] }, retryDelay: .zero, isCurrent: { false })
        #expect(superseded == .superseded)
    }
}

/// Drives `QishuiFeedLoader` with a scripted fetch: completions are held
/// until the test releases them, so in-flight behaviour is observable.
@MainActor
private final class QishuiLoaderProbe {
    var queue: [Track] = []
    var currentIndex = -1
    var isPlaying = true
    var completions: [(Result<(tracks: [Track], state: QishuiFeedState), Error>) -> Void] = []
    var appended: [Int] = []
    var waitingSuccesses: [QishuiFeedLoader.Waiting] = []
    var waitingFailures: [String] = []
    var backgroundSuccesses = 0
    var waitTimeouts = 0
    var sceneSuccesses = 0

    func makeLoader(waitTimeout: TimeInterval = 5,
                    failureCooldown: TimeInterval = 10) -> QishuiFeedLoader {
        let loader = QishuiFeedLoader(attemptTimeout: 5, waitTimeout: waitTimeout,
                                      failureCooldown: failureCooldown,
                                      retryDelays: [0.01, 0.01, 0.01]) { [weak self] _, _, _, _, completion in
            self?.completions.append(completion)
        }
        loader.contextProvider = { [weak self] in
            guard let self else {
                return QishuiFeedLoader.Context(activeQueue: [], currentIndex: -1, playNext: [],
                                                currentTrack: nil, progress: 0, isPlaying: false)
            }
            return QishuiFeedLoader.Context(activeQueue: queue, currentIndex: currentIndex,
                                            playNext: [], currentTrack: queue.last,
                                            progress: 10, isPlaying: isPlaying)
        }
        loader.onAppend = { [weak self] in self?.appended += $0.map(\.id) }
        loader.onWaitingSuccess = { [weak self] in self?.waitingSuccesses.append($0) }
        loader.onWaitingFailure = { [weak self] _, message in self?.waitingFailures.append(message) }
        loader.onBackgroundSuccess = { [weak self] in self?.backgroundSuccesses += 1 }
        loader.onWaitTimeout = { [weak self] _ in self?.waitTimeouts += 1 }
        loader.onSceneSuccess = { [weak self] _, _ in self?.sceneSuccesses += 1 }
        return loader
    }

    func succeedNext(with ids: [Int], state: QishuiFeedState) throws {
        let tracks = try ids.map { try advanceTrack($0) }
        completions.removeFirst()(.success((tracks, state)))
    }

    func failNext() {
        completions.removeFirst()(.failure(URLError(.timedOut)))
    }
}

@Suite("Qishui feed loader")
struct QishuiFeedLoaderTests {
    @MainActor @Test func batchAndRetriesSurviveTrackChangesAndSeeks() async throws {
        let probe = QishuiLoaderProbe()
        probe.queue = try (0..<5).map { try advanceTrack($0) }
        probe.currentIndex = 4
        let loader = probe.makeLoader()
        #expect(loader.beginBackground(state: feed(hasMore: true)))
        probe.failNext()
        // Skipping and seeking during the retry delay must not cancel it.
        loader.noteTrackChanged()
        loader.noteSeek()
        try await Task.sleep(for: .milliseconds(80))
        #expect(probe.completions.count == 1)
        try probe.succeedNext(with: [9], state: feed(hasMore: true))
        #expect(probe.appended == [9])
        #expect(probe.backgroundSuccesses == 1)
        #expect(probe.waitingSuccesses.isEmpty)
        #expect(!loader.isLoadActive)
    }

    @MainActor @Test func waitingIntentDropsOnTrackChangeButBatchAppends() async throws {
        let probe = QishuiLoaderProbe()
        probe.queue = try (0..<5).map { try advanceTrack($0) }
        probe.currentIndex = 4
        let loader = probe.makeLoader()
        loader.beginWaiting(state: feed(hasMore: true), userInitiated: true, autoplay: true)
        #expect(loader.isLoading)
        loader.noteTrackChanged()
        #expect(!loader.isLoading)
        #expect(loader.isLoadActive)
        try probe.succeedNext(with: [9], state: feed(hasMore: true))
        #expect(probe.appended == [9])
        #expect(probe.waitingSuccesses.isEmpty)
        #expect(probe.backgroundSuccesses == 1)
    }

    @MainActor @Test func waitTimeoutDowngradesInsteadOfCancelling() async throws {
        let probe = QishuiLoaderProbe()
        probe.queue = try (0..<5).map { try advanceTrack($0) }
        probe.currentIndex = 4
        let loader = probe.makeLoader(waitTimeout: 0.05)
        loader.beginWaiting(state: feed(hasMore: true), userInitiated: false, autoplay: true)
        #expect(loader.drained)
        try await Task.sleep(for: .milliseconds(120))
        #expect(probe.waitTimeouts == 1)
        #expect(!loader.isLoading)
        #expect(loader.isLoadActive)
        #expect(loader.drained)
        try probe.succeedNext(with: [9], state: feed(hasMore: true))
        #expect(probe.appended == [9])
        #expect(probe.waitingSuccesses.isEmpty)
    }

    @MainActor @Test func pausedSkipWaitingKeepsSelectOnlyIntent() async throws {
        let probe = QishuiLoaderProbe()
        probe.queue = try (0..<5).map { try advanceTrack($0) }
        probe.currentIndex = 4
        probe.isPlaying = false
        let loader = probe.makeLoader()
        #expect(loader.beginBackground(state: feed(hasMore: true)))
        loader.beginWaiting(state: feed(hasMore: true), userInitiated: true, autoplay: false)
        try probe.succeedNext(with: [9], state: feed(hasMore: true))
        #expect(probe.waitingSuccesses == [
            QishuiFeedLoader.Waiting(userInitiated: true, autoplay: false, drained: true)
        ])
    }

    @MainActor @Test func backgroundFailureCoolsDownButWaitingBypasses() async throws {
        let probe = QishuiLoaderProbe()
        probe.queue = try (0..<5).map { try advanceTrack($0) }
        probe.currentIndex = 4
        let loader = probe.makeLoader()
        #expect(loader.beginBackground(state: feed(hasMore: true)))
        // Primary 1+3 retries, then fallback 1+3 retries: eight requests,
        // then the cycle gives up silently.
        for _ in 0..<8 {
            while probe.completions.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            probe.failNext()
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(!loader.isLoadActive)
        #expect(probe.waitingFailures.isEmpty)
        // No per-song repeat of the eight requests while songs remain...
        #expect(!loader.beginBackground(state: feed(hasMore: true)))
        #expect(probe.completions.isEmpty)
        // ...but reaching the end always tries again.
        loader.beginWaiting(state: feed(hasMore: true), userInitiated: false, autoplay: true)
        #expect(probe.completions.count == 1)
        try probe.succeedNext(with: [9], state: feed(hasMore: true))
        #expect(probe.waitingSuccesses.count == 1)
        #expect(probe.waitingSuccesses.first?.autoplay == true)
    }

    @MainActor @Test func resetAndSceneCancelInvalidateInFlightWork() async throws {
        let probe = QishuiLoaderProbe()
        probe.queue = try (0..<5).map { try advanceTrack($0) }
        probe.currentIndex = 4
        let loader = probe.makeLoader()
        #expect(loader.beginBackground(state: feed(hasMore: true)))
        loader.reset()
        try probe.succeedNext(with: [9], state: feed(hasMore: true))
        #expect(probe.appended.isEmpty)

        loader.startScene(QishuiListeningScene(title: "Scene", mode: "scene", sceneID: nil),
                          excluding: [], played: [])
        #expect(loader.pendingScene != nil)
        loader.noteTrackChanged()
        #expect(loader.pendingScene == nil)
        try probe.succeedNext(with: [10], state: feed(hasMore: true))
        #expect(probe.sceneSuccesses == 0)
        #expect(probe.appended.isEmpty)
    }
}
