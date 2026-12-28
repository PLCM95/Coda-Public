import Combine
import Foundation
#if os(iOS)
import ActivityKit
import UIKit
#endif

/// Entry point the app target can call across the module boundary.
/// `PlayerService` itself is internal to CodaCore, so the app shell goes
/// through this instead of touching it directly. There is no tap handler:
/// tapping the activity opens the app by system default, landing wherever
/// the user left off.
public enum LiveActivityBootstrap {
    /// Starts mirroring playback into the Live Activity. Safe to call once
    /// at launch; repeated calls re-attach harmlessly.
    @MainActor
    public static func start() {
        LiveActivityManager.shared.attach(to: PlayerService.shared)
    }

    /// The banner's 词 button deep-links here (`coda://lyrics`); every
    /// other tap on the activity keeps the system-default open.
    /// Swipe-killing a background-audio app gives one short
    /// `applicationWillTerminate` window. End every playback activity
    /// synchronously inside it so the island and lock screen card
    /// vanish with the app instead of lingering until the stale date.
    public static func endAllActivitiesBeforeTermination() {
        #if os(iOS)
        let activities = Activity<PlaybackActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .high) {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2)
        #endif
    }

    @MainActor
    public static func handleOpenURL(_ url: URL) {
        guard url.scheme == "coda", url.host == "lyrics" else { return }
        let player = PlayerService.shared
        player.activePanel = .lyrics
        player.showNowPlaying = true
    }
}

/// Drives the playback Live Activity: an "entry ticket" showing the song,
/// its artwork and progress, so the Dynamic Island and lock screen always
/// offer a tap target back into the app while music plays. It carries no
/// lyrics and updates only on track, play-state, seek and duration
/// changes — per-line updates would be throttled anyway while the app is
/// kept awake by background audio alone. Lock-screen lyrics stay on the
/// Now Playing channel and are untouched by this type.
///
/// `statusText` mirrors the activity's health for the settings page, so a
/// failed start is visible instead of silent.
@MainActor
final class LiveActivityManager: ObservableObject {
    static let shared = LiveActivityManager()

    @Published private(set) var statusText = "未启动"

    private weak var player: PlayerService?
    private var cancellables: Set<AnyCancellable> = []
    /// Ends the activity 3 s after a pause unless playback resumes —
    /// absorbs buffering/track-transition flicker of `isPlaying`.
    private var pauseEndTask: Task<Void, Never>?
    #if os(iOS)
    /// Keeps the process alive across the pause debounce. Pausing stops
    /// background audio, so without an assertion iOS suspends the app
    /// before the 3 s timer fires and the activity never ends (the
    /// lock-screen pause case). Released when the end lands or the
    /// debounce is cancelled by a resume.
    private var pauseBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    // Latest payloads, so every refresh works from settled values.
    // `@Published` sinks fire in willSet, so reading the player inside a
    // sink yields the previous value; when the source label was the last
    // field a switch assigned, the banner kept the old source (e.g. QQ
    // Music) after Apple Music took over, with no later refresh to fix it.
    private var isPlaying = false
    private var track: Track?
    private var enabled = true
    private var externalSource: String?
    private var externalSourceID: AudioSourceID?
    private var servedQuality: String?
    private var duration: TimeInterval = 0
    private var shuffleEnabled = false
    private var repeatMode: RepeatMode = .off
    /// The user swiped the activity away: respect it absolutely.
    /// Play/track changes never rebuild it; only returning to the
    /// foreground (reopening the app) clears this.
    private var userDismissed = false
    /// Coalescing for content refreshes: a track change assigns track,
    /// duration, source and quality one field at a time, and refreshing
    /// inside each sink would send intermediate states (new song paired
    /// with the previous source) to the island. Content sinks instead
    /// schedule one refresh for the next main-actor job, after the whole
    /// synchronous assignment burst — and every `willSet` — has settled,
    /// which also makes the favorite heart read the new liked set rather
    /// than the pre-toggle one. No data is dropped by merging: the
    /// cached fields above are the source of truth and the merged
    /// refresh sends their latest values. Lifecycle transitions
    /// (play/pause, enable/disable, track cleared, foreground return,
    /// system-ended rebuild, banner intents) still refresh immediately
    /// and supersede any scheduled refresh via the generation bump.
    private var refreshScheduled = false
    private var refreshGeneration = 0

    #if os(iOS)
    /// Created lazily on first use.
    private var controllerStorage: PlaybackActivityController?
    #endif

    func attach(to player: PlayerService) {
        self.player = player
        cancellables.removeAll()
        #if os(iOS)
        isPlaying = player.isPlaying
        track = player.currentTrack
        enabled = SettingsManager.shared.liveActivityLyrics
        externalSource = player.externalSource
        externalSourceID = player.currentExternalSourceID
        servedQuality = player.servedQuality
        duration = player.duration
        shuffleEnabled = player.shuffleEnabled
        repeatMode = player.repeatMode

        player.$currentTrack
            .sink { [weak self] track in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.track = track
                    // Clearing the track ends the ticket now; a new
                    // track coalesces with the duration/source/quality
                    // assignments that follow it in the same burst.
                    if track == nil {
                        self.refresh()
                    } else {
                        self.scheduleRefresh()
                    }
                }
            }
            .store(in: &cancellables)

        player.$isPlaying
            .sink { [weak self] playing in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isPlaying = playing
                    self.refresh()
                }
            }
            .store(in: &cancellables)

        // A seek moves the progress window without changing the track.
        player.lyricsCursor.$seekRevision
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            .store(in: &cancellables)

        player.$duration
            .dropFirst()
            .sink { [weak self] duration in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.duration = duration
                    self.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        // Banner fields: mode, source/quality and favorite state change
        // without a track change, and the banner must follow.
        player.$shuffleEnabled
            .dropFirst()
            .sink { [weak self] shuffle in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.shuffleEnabled = shuffle
                    self.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        player.$repeatMode
            .dropFirst()
            .sink { [weak self] mode in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.repeatMode = mode
                    self.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        player.$servedQuality
            .dropFirst()
            .sink { [weak self] quality in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.servedQuality = quality
                    self.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        player.$externalSource
            .dropFirst()
            .sink { [weak self] source in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.externalSource = source
                    self.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        player.$currentExternalSourceID
            .dropFirst()
            .sink { [weak self] sourceID in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.externalSourceID = sourceID
                    self.scheduleRefresh()
                }
            }
            .store(in: &cancellables)

        AccountStore.shared.$likedTrackIDs
            .dropFirst()
            .sink { [weak self] _ in
                // Deferred: `isLiked` reads the store live, and inside
                // this willSet sink it would still see the old set.
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            .store(in: &cancellables)

        // Banner buttons (LiveActivityIntents) perform in this
        // process and land here.
        LiveActivityIntentActions.handler = { [weak self] action in
            guard let self else { return }
            switch action {
            case .cycleMode:
                self.cycleBannerMode()
            case .toggleFavorite:
                if let track = self.track {
                    await AccountStore.shared.toggleLike(trackID: track.id)
                }
            }
            self.refresh()
        }

        SettingsManager.shared.$liveActivityLyrics
            .sink { [weak self] enabled in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.enabled = enabled
                    self.refresh()
                }
            }
            .store(in: &cancellables)

        // Returning to the foreground is the retry point for a start that
        // failed while backgrounded (activities can only be requested
        // from the foreground).
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.userDismissed = false
                    // Foreground retry only: playback-driven refreshes stay
                    // immediate, this one waits out the foreground spike.
                    ForegroundDiagnostics.stagger("liveActivity foregroundRefresh", delay: 0.5) { [weak self] in
                        self?.refresh()
                    }
                }
            }
            .store(in: &cancellables)

        // Re-attach to an activity a previous process left running
        // instead of stacking a second one beside it.
        activityController().adoptExisting()
        // If the system ends the activity behind our back while
        // playing (update budget, relevance churn), rebuild it.
        // A user swipe-dismiss is the opposite: never fight it.
        activityController().onSystemEnded = { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        activityController().onUserDismissed = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.userDismissed = true
                self.statusText = "已手动关闭"
            }
        }
        refresh()
        #endif
    }

    #if os(iOS)
    /// Merges a burst of content-field changes into one refresh on the
    /// next main-actor job, once the assignments (and their `willSet`s)
    /// have settled. An immediate `refresh()` supersedes the scheduled
    /// one; the generation check keeps a superseded job from clearing a
    /// newer schedule.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        let generation = refreshGeneration
        Task { @MainActor [weak self] in
            guard let self, self.refreshScheduled,
                  generation == self.refreshGeneration else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        // Any immediate refresh sends the latest cached fields itself,
        // so a pending coalesced refresh would only duplicate it.
        refreshGeneration += 1
        refreshScheduled = false
        let controller = activityController()
        // Single decision point: the activity exists iff playing.
        // Stop / queue end / disabled end it immediately.
        guard enabled, let player, let track else {
            pauseEndTask?.cancel()
            pauseEndTask = nil
            endPauseBackgroundTask()
            controller.end()
            statusText = "未启动"
            return
        }
        guard !userDismissed else {
            pauseEndTask?.cancel()
            pauseEndTask = nil
            endPauseBackgroundTask()
            statusText = "已手动关闭"
            return
        }
        // Pause ends the ticket after a 3 s debounce, so buffering or
        // track-transition flicker does not blink the island; resuming
        // inside the window cancels the end. No paused ticket lingers
        // and preempts other activities.
        guard isPlaying else {
            statusText = "已暂停"
            if pauseEndTask == nil {
                beginPauseBackgroundTask()
                pauseEndTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self else { return }
                        self.pauseEndTask = nil
                        guard !self.isPlaying, self.enabled,
                              self.track != nil, !self.userDismissed else {
                            self.endPauseBackgroundTask()
                            self.refresh()
                            return
                        }
                        self.statusText = "已暂停"
                        // Release the assertion only once the async
                        // end has actually landed: end() spawns a
                        // task, and dropping the assertion first
                        // would let iOS suspend us mid-IPC — the
                        // exact race this assertion exists to close.
                        self.activityController().end { [weak self] in
                            self?.endPauseBackgroundTask()
                        }
                    }
                }
            }
            return
        }
        pauseEndTask?.cancel()
        pauseEndTask = nil
        endPauseBackgroundTask()
        let position = player.livePlaybackTime
        let fraction = duration > 0 ? min(max(position / duration, 0), 1) : 0
        let now = Date()
        let state = PlaybackActivityAttributes.ContentState(
            songTitle: track.name,
            artist: track.artistNames,
            isPlaying: isPlaying,
            artworkJPEG: controller.artwork(for: track.id),
            progressStart: isPlaying && duration > 0 ? now.addingTimeInterval(-position) : nil,
            progressEnd: isPlaying && duration > 0 ? now.addingTimeInterval(duration - position) : nil,
            progressFraction: fraction,
            sourceLabel: sourceLabel(track: track),
            qualityLabel: qualityLabel(),
            mode: bannerMode(),
            isFavorite: AccountStore.shared.isLiked(track.id))
        do {
            try controller.apply(state, trackID: track.id,
                                 artworkURL: track.album.picUrl?.resizedImageURL(240),
                                 staleDate: staleDate(from: now, duration: duration, position: position))
            statusText = "运行中"
        } catch PlaybackActivityController.ApplyError.activitiesDisabled {
            statusText = "系统已关闭实时活动"
        } catch PlaybackActivityController.ApplyError.backgroundStart {
            // Resumed from the lock screen after a pause ended the
            // ticket: a new activity can only be requested from the
            // foreground, so wait for the next foreground return
            // instead of reporting a failure.
            statusText = "待打开应用恢复"
        } catch {
            statusText = "启动失败：\(error.localizedDescription)"
        }
    }

    private func beginPauseBackgroundTask() {
        guard pauseBackgroundTask == .invalid else { return }
        pauseBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "LiveActivityPauseEnd") { [weak self] in
            // Assertion expiring: end now rather than be suspended
            // with the ticket still up.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pauseEndTask?.cancel()
                self.pauseEndTask = nil
                if !self.isPlaying {
                    self.activityController().end { [weak self] in
                        self?.endPauseBackgroundTask()
                    }
                } else {
                    self.endPauseBackgroundTask()
                }
            }
        }
    }

    private func endPauseBackgroundTask() {
        guard pauseBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(pauseBackgroundTask)
        pauseBackgroundTask = .invalid
    }

    /// The banner's four-state mode, derived from the player's shuffle
    /// switch and repeat mode: 顺序 / 随机 / 单曲循环 / 歌单循环.
    private func bannerMode() -> String {
        if shuffleEnabled { return "shuffle" }
        switch repeatMode {
        case .one: return "single"
        case .all: return "playlist"
        case .off: return "sequential"
        }
    }

    /// 顺序 → 随机 → 单曲循环 → 歌单循环 → 顺序, written back through
    /// the player's own switches so the app UI stays in sync.
    private func cycleBannerMode() {
        guard let player else { return }
        switch bannerMode() {
        case "sequential":
            player.repeatMode = .off
            if !player.shuffleEnabled { player.toggleShuffle() }
        case "shuffle":
            if player.shuffleEnabled { player.toggleShuffle() }
            player.repeatMode = .one
        case "single":
            player.repeatMode = .all
        default:
            player.repeatMode = .off
        }
    }

    /// Where the stream actually comes from: a third-party/custom source
    /// names itself in `externalSource`; otherwise the track's platform.
    private func sourceLabel(track: Track) -> String {
        if let external = externalSource, !external.isEmpty {
            return external
        }
        // A plugin platform serving another track (Apple Music included)
        // names itself through its source id even when no display string
        // was recorded; only the track's own stream falls back to the
        // track's platform.
        if let externalSourceID, externalSourceID != .custom {
            return externalSourceID.displayName
        }
        return track.provider.name
    }

    /// Served tier named exactly as the player quality badge names it;
    /// nil while the stream is still resolving.
    private func qualityLabel() -> String? {
        guard let quality = servedQuality.flatMap(AudioQuality.init(rawValue:)) else {
            return nil
        }
        return AudioQualityOption(quality: quality, title: "").badgeText
    }

    /// The track's end plus a minute of grace, capped at the system's
    /// eight-hour activity limit. Only called while playing; pause ends
    /// the activity instead of parking it with a stale date. The stale
    /// date only marks the activity stale — it does not remove it — so
    /// there is no periodic renewal: removal is the state machine's job
    /// (pause debounce, disable, synchronous end on termination). An
    /// unknown duration yields a near stale date, which the duration
    /// change refresh then extends.
    private func staleDate(from now: Date, duration: TimeInterval, position: TimeInterval) -> Date {
        let remaining = duration > 0 ? max(duration - position, 0) : 0
        return now.addingTimeInterval(min(remaining + 60, 8 * 3600))
    }

    private func activityController() -> PlaybackActivityController {
        if let controllerStorage { return controllerStorage }
        let controller = PlaybackActivityController()
        controllerStorage = controller
        return controller
    }
    #endif
}

#if os(iOS)
/// Owns the `Activity` handle, the last applied state (for dedupe) and the
/// per-track artwork cache. Split from the manager so every ActivityKit
/// type lives in one place. Failures are thrown to
/// the manager, which surfaces them in the settings page — a start that
/// cannot succeed must never fail silently.
@MainActor
private final class PlaybackActivityController {
    enum ApplyError: Error {
        case activitiesDisabled
        /// No activity exists and the app is backgrounded, so a new
        /// one cannot be requested yet.
        case backgroundStart
    }

    /// Called when the system ends the activity without us asking.
    var onSystemEnded: (() -> Void)?
    /// Called when the user swipes the activity away.
    var onUserDismissed: (() -> Void)?

    private var activity: Activity<PlaybackActivityAttributes>?
    private var stateTask: Task<Void, Never>?
    private var appliedState: PlaybackActivityAttributes.ContentState?
    private var appliedStaleDate: Date?
    private var appliedTrackID: Int?
    private var artworkCache: [Int: Data] = [:]
    private var artworkTask: Task<Void, Never>?
    private var artworkTrackID: Int?
    /// Failed artwork downloads per track, so a transient failure can
    /// retry on a later refresh without turning every refresh (seek
    /// revisions fire in bursts) into a download storm.
    private var artworkFailureCount: [Int: Int] = [:]
    private var artworkLastFailure: [Int: Date] = [:]
    /// Tracks whose artwork can never ride in the payload (JPEG cannot
    /// compress small enough, or even a downgraded JPEG busts the
    /// encoded cap beside a long title): never refetch or re-encode.
    private var artworkUnavailable: Set<Int> = []
    /// Coalescing channel for activity updates and ends: only the
    /// latest not-yet-sent update is kept, so ordering is preserved
    /// without spending extra Live Activity update budget on
    /// intermediate states. Ends share the channel (sequence-ordered)
    /// so a queued update can never land after its end.
    private var channelTask: Task<Void, Never>?
    private var channelSequence = 0
    private var pendingUpdate: (sequence: Int,
                                activity: Activity<PlaybackActivityAttributes>,
                                content: ActivityContent<PlaybackActivityAttributes.ContentState>)?
    private var pendingEnd: (sequence: Int,
                             targets: [Activity<PlaybackActivityAttributes>],
                             completion: (@MainActor () -> Void)?)?
    /// Activities we asked the system to end whose removal has not
    /// completed yet. A pause followed by a quick resume must not
    /// re-adopt one of these — the pending end would kill the ticket
    /// the resume just revived.
    private var endingActivityIDs: Set<String> = []

    func artwork(for trackID: Int) -> Data? {
        artworkCache[trackID]
    }

    /// Takes over an activity left running by a previous process and ends
    /// any extras, so the island never stacks duplicates. The adopted
    /// activity's applied state is unknown, so the next apply always
    /// pushes a full update.
    /// Watches for the system ending the activity on its own; on death
    /// the handle is dropped and the manager is asked to rebuild.
    private func observe(_ activity: Activity<PlaybackActivityAttributes>) {
        stateTask?.cancel()
        stateTask = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                guard let self else { return }
                if state == .ended || state == .dismissed {
                    await MainActor.run {
                        guard self.activity?.id == activity.id else { return }
                        if self.pendingUpdate?.activity.id == activity.id {
                            self.pendingUpdate = nil
                        }
                        self.activity = nil
                        self.appliedState = nil
                        self.appliedStaleDate = nil
                        self.appliedTrackID = nil
                        if state == .dismissed {
                            self.onUserDismissed?()
                        } else {
                            self.onSystemEnded?()
                        }
                    }
                    return
                }
            }
        }
    }

    func adoptExisting() {
        guard activity == nil else { return }
        let existing = Activity<PlaybackActivityAttributes>.activities
            .filter { !endingActivityIDs.contains($0.id) }
        guard let first = existing.first else { return }
        activity = first
        observe(first)
        appliedState = nil
        appliedStaleDate = nil
        appliedTrackID = first.attributes.trackID
        for extra in existing.dropFirst() {
            Task { await extra.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func apply(_ state: PlaybackActivityAttributes.ContentState, trackID: Int,
               artworkURL: URL?, staleDate: Date) throws {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            end()
            throw ApplyError.activitiesDisabled
        }
        fetchArtworkIfNeeded(trackID: trackID, url: artworkURL)
        if let activity, activity.activityState == .ended || activity.activityState == .dismissed {
            self.activity = nil
            appliedState = nil
            appliedStaleDate = nil
            appliedTrackID = nil
        }
        if activity == nil {
            adoptExisting()
        }
        // Data rides base64-encoded in the payload, so a 2.4 KB JPEG is
        // ~3.2 KB on the wire and can still bust the 4 KB cap — and so
        // can text alone (an overlong title or source name). Oversized
        // updates are dropped silently, freezing the banner on the
        // previous track — fit the state to the cap before sending.
        var state = state
        state = fitToPayloadCap(state, trackID: trackID)
        if activity != nil, appliedTrackID == trackID, let appliedState,
           Self.isEquivalent(appliedState, state),
           let appliedStaleDate, staleDate.timeIntervalSince(appliedStaleDate) <= 1 {
            return
        }
        appliedState = state
        appliedStaleDate = staleDate
        appliedTrackID = trackID
        // High relevance keeps the ticket in the island when other
        // activities compete for the slot.
        let content = ActivityContent(state: state, staleDate: staleDate, relevanceScore: 100)
        if let activity {
            enqueueUpdate(activity: activity, content: content)
        } else if UIApplication.shared.applicationState != .active {
            // A new activity can only be requested from the foreground
            // (e.g. resumed from lock-screen controls after a pause
            // ended the ticket). Report it instead of firing a request
            // that is guaranteed to fail; foreground return retries.
            appliedState = nil
            appliedStaleDate = nil
            appliedTrackID = nil
            throw ApplyError.backgroundStart
        } else {
            do {
                let requested = try Activity.request(
                    attributes: PlaybackActivityAttributes(trackID: trackID),
                    content: content, pushType: nil)
                activity = requested
                observe(requested)
            } catch {
                // The encoded state has a hard 4 KB ceiling; if the
                // artwork pushed it over, start without artwork rather
                // than not at all.
                guard state.artworkJPEG != nil else { throw error }
                var bare = state
                bare.artworkJPEG = nil
                appliedState = bare
                let requested = try Activity.request(
                    attributes: PlaybackActivityAttributes(trackID: trackID),
                    content: ActivityContent(state: bare, staleDate: staleDate, relevanceScore: 100),
                    pushType: nil)
                activity = requested
                observe(requested)
            }
        }
    }

    /// Ends the activity (and any orphans); `completion` runs on the
    /// main actor after the system has processed the end, for callers
    /// holding a background assertion across it.
    func end(completion: (@MainActor () -> Void)? = nil) {
        stateTask?.cancel()
        stateTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        artworkTrackID = nil
        appliedState = nil
        appliedStaleDate = nil
        appliedTrackID = nil
        // End every activity of this type, not just the held handle:
        // an orphan left by a previous process (or a handle dropped by
        // a state update) must not survive a pause/disable sweep.
        var targets: [Activity<PlaybackActivityAttributes>] = []
        if let activity { targets.append(activity) }
        for other in Activity<PlaybackActivityAttributes>.activities
        where other.id != activity?.id && !endingActivityIDs.contains(other.id) {
            targets.append(other)
        }
        self.activity = nil
        // A not-yet-sent update for a target being ended is moot.
        if let pendingUpdate,
           targets.contains(where: { $0.id == pendingUpdate.activity.id }) {
            self.pendingUpdate = nil
        }
        guard !targets.isEmpty else {
            // An end is already queued: run this completion after it
            // rather than releasing the caller's assertion early.
            if let queued = pendingEnd, let completion {
                let prior = queued.completion
                pendingEnd = (sequence: queued.sequence, targets: queued.targets,
                              completion: { prior?(); completion() })
            } else {
                completion?()
            }
            return
        }
        for target in targets { endingActivityIDs.insert(target.id) }
        if let queued = pendingEnd {
            // Merge into the queued end instead of replacing it, so
            // no target or completion is lost.
            var merged = queued.targets
            for target in targets where !merged.contains(where: { $0.id == target.id }) {
                merged.append(target)
            }
            let prior = queued.completion
            pendingEnd = (sequence: queued.sequence, targets: merged,
                          completion: { prior?(); completion?() })
        } else {
            channelSequence += 1
            pendingEnd = (sequence: channelSequence, targets: targets, completion: completion)
        }
        drainChannelIfNeeded()
    }

    private func enqueueUpdate(activity: Activity<PlaybackActivityAttributes>,
                               content: ActivityContent<PlaybackActivityAttributes.ContentState>) {
        channelSequence += 1
        pendingUpdate = (sequence: channelSequence, activity: activity, content: content)
        drainChannelIfNeeded()
    }

    private func drainChannelIfNeeded() {
        guard channelTask == nil else { return }
        channelTask = Task { [weak self] in
            while let self {
                // Oldest queued operation first; a pending update that
                // predates a pending end is superseded by the end.
                if let end = self.pendingEnd,
                   self.pendingUpdate == nil || end.sequence < self.pendingUpdate!.sequence {
                    self.pendingEnd = nil
                    if let update = self.pendingUpdate,
                       end.targets.contains(where: { $0.id == update.activity.id }) {
                        self.pendingUpdate = nil
                    }
                    for target in end.targets {
                        await target.end(nil, dismissalPolicy: .immediate)
                    }
                    for target in end.targets { self.endingActivityIDs.remove(target.id) }
                    end.completion?()
                } else if let update = self.pendingUpdate {
                    self.pendingUpdate = nil
                    await update.activity.update(update.content)
                } else {
                    break
                }
            }
            self?.channelTask = nil
        }
    }

    /// Fits the state under the 4 KB payload cap, text included: an
    /// overlong title/artist/source name busts the cap on its own, and
    /// the system then drops the update silently, freezing the banner
    /// on the previous track. Text is first capped at generous display
    /// lengths (the island and banner visually truncate far earlier, so
    /// this is invisible and lets the artwork survive beside a long
    /// title), then the artwork is shed as needed, and only if the
    /// encoded state is still over — pathological escaping can inflate
    /// short text — is the longest field halved until it fits.
    /// Deterministic, so the dedupe in `apply` compares like with like.
    private func fitToPayloadCap(_ state: PlaybackActivityAttributes.ContentState,
                                 trackID: Int) -> PlaybackActivityAttributes.ContentState {
        var state = state
        state.songTitle = Self.capped(state.songTitle, maxCharacters: 120)
        state.artist = Self.capped(state.artist, maxCharacters: 80)
        state.sourceLabel = Self.capped(state.sourceLabel, maxCharacters: 48)
        if let quality = state.qualityLabel {
            state.qualityLabel = Self.capped(quality, maxCharacters: 32)
        }
        state = shedArtworkIfNeeded(state, trackID: trackID)
        while let encoded = try? JSONEncoder().encode(state), encoded.count > 3_900 {
            let qualityCount = state.qualityLabel?.count ?? 0
            if state.songTitle.count >= state.artist.count,
               state.songTitle.count >= state.sourceLabel.count,
               state.songTitle.count >= qualityCount {
                guard state.songTitle.count > 1 else { break }
                state.songTitle = Self.capped(state.songTitle,
                                              maxCharacters: state.songTitle.count / 2)
            } else if state.artist.count >= state.sourceLabel.count,
                      state.artist.count >= qualityCount {
                guard state.artist.count > 1 else { break }
                state.artist = Self.capped(state.artist,
                                           maxCharacters: state.artist.count / 2)
            } else if state.sourceLabel.count >= qualityCount {
                guard state.sourceLabel.count > 1 else { break }
                state.sourceLabel = Self.capped(state.sourceLabel,
                                                maxCharacters: state.sourceLabel.count / 2)
            } else {
                guard qualityCount > 1, let quality = state.qualityLabel else { break }
                state.qualityLabel = Self.capped(quality, maxCharacters: qualityCount / 2)
            }
        }
        return state
    }

    /// Prefix-truncates to `maxCharacters` including a trailing ellipsis;
    /// idempotent, so re-fitting an already-fitted state changes nothing.
    private static func capped(_ text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(max(0, maxCharacters - 1))) + "…"
    }

    /// Keeps the encoded state under the 4 KB payload cap. Instead of
    /// dropping the artwork outright, re-encode it a step smaller and
    /// write the downgraded JPEG back to the cache, so a track pays
    /// the encode once and later refreshes start from the small copy.
    /// Only when even a tiny JPEG cannot fit (very long title/artist)
    /// is the artwork dropped — and marked unavailable so refreshes
    /// do not re-encode and re-shed forever.
    private func shedArtworkIfNeeded(_ state: PlaybackActivityAttributes.ContentState,
                                     trackID: Int) -> PlaybackActivityAttributes.ContentState {
        var state = state
        for _ in 0..<3 {
            guard let artwork = state.artworkJPEG,
                  let encoded = try? JSONEncoder().encode(state),
                  encoded.count > 3_900 else { return state }
            // Data rides base64 (+1/3), so shedding `excess` encoded
            // bytes needs roughly 3/4 of that off the JPEG itself.
            let excess = encoded.count - 3_900
            let targetBytes = artwork.count - excess * 3 / 4 - 64
            guard targetBytes >= 300,
                  let smaller = Self.smallerJPEG(from: artwork, maxBytes: targetBytes) else {
                state.artworkJPEG = nil
                artworkCache[trackID] = nil
                artworkUnavailable.insert(trackID)
                return state
            }
            state.artworkJPEG = smaller
            artworkCache[trackID] = smaller
        }
        if let encoded = try? JSONEncoder().encode(state), encoded.count > 3_900 {
            state.artworkJPEG = nil
            artworkCache[trackID] = nil
            artworkUnavailable.insert(trackID)
        }
        return state
    }

    /// States count as the same when only the progress window drifted by
    /// less than a second (every refresh re-anchors it); a seek moves it
    /// by more and goes through.
    private static func isEquivalent(_ lhs: PlaybackActivityAttributes.ContentState,
                                     _ rhs: PlaybackActivityAttributes.ContentState) -> Bool {
        guard lhs.songTitle == rhs.songTitle,
              lhs.artist == rhs.artist, lhs.isPlaying == rhs.isPlaying,
              lhs.artworkJPEG == rhs.artworkJPEG,
              lhs.sourceLabel == rhs.sourceLabel,
              lhs.qualityLabel == rhs.qualityLabel,
              lhs.mode == rhs.mode,
              lhs.isFavorite == rhs.isFavorite else { return false }
        if lhs.isPlaying {
            guard let lStart = lhs.progressStart, let rStart = rhs.progressStart else {
                return lhs.progressStart == rhs.progressStart
            }
            return abs(lStart.timeIntervalSince(rStart)) < 1
        }
        return abs(lhs.progressFraction - rhs.progressFraction) < 0.001
    }

    private func fetchArtworkIfNeeded(trackID: Int, url: URL?) {
        guard artworkCache[trackID] == nil, artworkTrackID != trackID,
              !artworkUnavailable.contains(trackID), let url else { return }
        // Retry budget: at most three failures per track, at least
        // 10 s apart. A dead URL or offline stretch must not turn
        // every refresh into a fresh download.
        let failures = artworkFailureCount[trackID] ?? 0
        guard failures < 3 else { return }
        if failures > 0, let last = artworkLastFailure[trackID],
           Date().timeIntervalSince(last) < 10 { return }
        artworkTask?.cancel()
        artworkTrackID = trackID
        artworkTask = Task { [weak self] in
            let image = await ImageCache.shared.image(for: url)
            guard let self, !Task.isCancelled, self.artworkTrackID == trackID else { return }
            guard let image else {
                // Transient download failure: clear the marker (only
                // ours — the equality guard above) so a later refresh
                // retries within the budget.
                self.artworkTrackID = nil
                self.artworkFailureCount[trackID] = failures + 1
                self.artworkLastFailure[trackID] = Date()
                return
            }
            guard let jpeg = Self.jpegData(from: image) else {
                // Compression failure is deterministic for this image;
                // retrying would just re-render on the main thread.
                self.artworkTrackID = nil
                self.artworkUnavailable.insert(trackID)
                return
            }
            self.artworkFailureCount[trackID] = nil
            self.artworkLastFailure[trackID] = nil
            self.artworkCache[trackID] = jpeg
            // Fill the artwork in without disturbing the rest of the
            // state, through the same size check and coalescing
            // channel as every other update.
            guard self.appliedTrackID == trackID, var state = self.appliedState,
                  state.artworkJPEG == nil, let activity = self.activity else { return }
            state.artworkJPEG = jpeg
            state = self.fitToPayloadCap(state, trackID: trackID)
            guard state.artworkJPEG != nil else { return }
            self.appliedState = state
            self.enqueueUpdate(
                activity: activity,
                content: ActivityContent(state: state, staleDate: self.appliedStaleDate,
                                         relevanceScore: 100))
        }
    }

    /// Square center-cropped JPEG small enough to ride in the activity
    /// state. The whole encoded payload (attributes + state) is capped
    /// at 4 KB and Data rides base64-encoded (+1/3), so the artwork
    /// budget is 1.7 KB; step down until it fits, and give up on
    /// artwork rather than fail the activity.
    /// Re-encodes an already-small artwork JPEG one or more steps
    /// smaller to fit a tighter payload budget; nil when it cannot
    /// shrink below the original within `maxBytes`.
    private static func smallerJPEG(from data: Data, maxBytes: Int) -> Data? {
        guard let image = PlatformImage(data: data) else { return nil }
        func render(pixels: CGFloat, quality: CGFloat) -> Data? {
            let size = CGSize(width: pixels, height: pixels)
            return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: quality) { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        }
        for (pixels, quality) in [(60, 0.42), (50, 0.38), (42, 0.35),
                                  (36, 0.32), (32, 0.30)] as [(CGFloat, CGFloat)] {
            if let smaller = render(pixels: pixels, quality: quality),
               smaller.count <= maxBytes, smaller.count < data.count {
                return smaller
            }
        }
        return nil
    }

    private static func jpegData(from image: PlatformImage) -> Data? {
        func render(pixels: CGFloat, quality: CGFloat) -> Data? {
            let size = CGSize(width: pixels, height: pixels)
            return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: quality) { _ in
                let source = image.size
                guard source.width > 0, source.height > 0 else { return }
                let scale = max(size.width / source.width, size.height / source.height)
                let drawn = CGSize(width: source.width * scale, height: source.height * scale)
                image.draw(in: CGRect(x: (size.width - drawn.width) / 2,
                                      y: (size.height - drawn.height) / 2,
                                      width: drawn.width, height: drawn.height))
            }
        }
        for (pixels, quality) in [(72, 0.5), (60, 0.45), (50, 0.4), (42, 0.38)] as [(CGFloat, CGFloat)] {
            if let data = render(pixels: pixels, quality: quality), data.count <= 1_700 {
                return data
            }
        }
        return nil
    }
}
#endif
