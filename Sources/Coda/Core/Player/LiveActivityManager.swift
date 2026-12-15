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
    private var keepAliveTask: Task<Void, Never>?
    // Latest payloads, so every refresh works from settled values.
    private var isPlaying = false
    private var track: Track?
    private var enabled = true
    /// The user swiped the activity away: respect it and do not
    /// re-request until the next play transition or foreground return.
    private var userDismissed = false

    #if os(iOS)
    /// Type-erased `PlaybackActivityController` (iOS 16.1+), created lazily.
    private var controllerStorage: AnyObject?
    #endif

    func attach(to player: PlayerService) {
        self.player = player
        cancellables.removeAll()
        #if os(iOS)
        isPlaying = player.isPlaying
        track = player.currentTrack
        enabled = SettingsManager.shared.liveActivityLyrics

        player.$currentTrack
            .sink { [weak self] track in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.track = track
                    self.refresh()
                }
            }
            .store(in: &cancellables)

        player.$isPlaying
            .sink { [weak self] playing in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if playing, !self.isPlaying {
                        self.userDismissed = false
                    }
                    self.isPlaying = playing
                    self.refresh()
                }
            }
            .store(in: &cancellables)

        // A seek moves the progress window without changing the track.
        player.lyricsCursor.$seekRevision
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        player.$duration
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        // Banner fields: mode, source/quality and favorite state change
        // without a track change, and the banner must follow.
        player.$shuffleEnabled
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        player.$repeatMode
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        player.$servedQuality
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        player.$externalSource
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        AccountStore.shared.$likedTrackIDs
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        // Banner buttons (iOS 17+ LiveActivityIntents) perform in this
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
                    self.refresh()
                }
            }
            .store(in: &cancellables)

        // Re-attach to an activity a previous process left running
        // instead of stacking a second one beside it.
        if #available(iOS 16.2, *) {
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
        }
        // Slow keep-alive: while playing, re-apply every ten minutes so
        // a long track or a system-side drop never leaves the island
        // empty for long. It must never renew a paused ticket — pause
        // ends the activity immediately, like other music apps.
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.isPlaying else { return }
                    self.refresh()
                }
            }
        }
        refresh()
        #endif
    }

    #if os(iOS)
    private func refresh() {
        guard #available(iOS 16.2, *) else {
            statusText = "需 iOS 16.2+"
            return
        }
        let controller = activityController()
        guard enabled, let player, let track else {
            controller.end()
            statusText = "未启动"
            return
        }
        // Pause ends the ticket immediately — no paused island or lock
        // screen card lingering and preempting other activities.
        guard isPlaying else {
            controller.end()
            statusText = "已暂停"
            return
        }
        guard !userDismissed else {
            statusText = "已手动关闭"
            return
        }
        let duration = player.duration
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
            sourceLabel: sourceLabel(player: player, track: track),
            qualityLabel: qualityLabel(player: player),
            mode: bannerMode(player: player),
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

    /// The banner's four-state mode, derived from the player's shuffle
    /// switch and repeat mode: 顺序 / 随机 / 单曲循环 / 歌单循环.
    private func bannerMode(player: PlayerService) -> String {
        if player.shuffleEnabled { return "shuffle" }
        switch player.repeatMode {
        case .one: return "single"
        case .all: return "playlist"
        case .off: return "sequential"
        }
    }

    /// 顺序 → 随机 → 单曲循环 → 歌单循环 → 顺序, written back through
    /// the player's own switches so the app UI stays in sync.
    private func cycleBannerMode() {
        guard let player else { return }
        switch bannerMode(player: player) {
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
    private func sourceLabel(player: PlayerService, track: Track) -> String {
        if let external = player.externalSource, !external.isEmpty {
            return external
        }
        return track.provider.name
    }

    /// Served tier named exactly as the player quality badge names it;
    /// nil while the stream is still resolving.
    private func qualityLabel(player: PlayerService) -> String? {
        guard let quality = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) else {
            return nil
        }
        return AudioQualityOption(quality: quality, title: "").badgeText
    }

    /// The track's end plus a minute of grace, capped at the system's
    /// eight-hour activity limit. Only called while playing; pause ends
    /// the activity instead of parking it with a stale date.
    private func staleDate(from now: Date, duration: TimeInterval, position: TimeInterval) -> Date {
        let remaining = duration > 0 ? max(duration - position, 0) : 0
        return now.addingTimeInterval(min(remaining + 60, 8 * 3600))
    }

    @available(iOS 16.1, *)
    private func activityController() -> PlaybackActivityController {
        if let controller = controllerStorage as? PlaybackActivityController { return controller }
        let controller = PlaybackActivityController()
        controllerStorage = controller
        return controller
    }
    #endif
}

#if os(iOS)
/// Owns the `Activity` handle, the last applied state (for dedupe) and the
/// per-track artwork cache. Split from the manager so every ActivityKit
/// type lives behind one availability boundary. Failures are thrown to
/// the manager, which surfaces them in the settings page — a start that
/// cannot succeed must never fail silently.
@MainActor
@available(iOS 16.1, *)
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

    @available(iOS 16.2, *)
    func adoptExisting() {
        guard activity == nil else { return }
        let existing = Activity<PlaybackActivityAttributes>.activities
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

    @available(iOS 16.2, *)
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
        // ~3.2 KB on the wire and can still bust the 4 KB cap. Oversized
        // updates are dropped silently, freezing the banner on the
        // previous track — measure the real encoded size and shed the
        // artwork before sending.
        var state = state
        if state.artworkJPEG != nil,
           let encoded = try? JSONEncoder().encode(state), encoded.count > 3_900 {
            state.artworkJPEG = nil
        }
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
            Task { await activity.update(content) }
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

    func end() {
        stateTask?.cancel()
        stateTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        artworkTrackID = nil
        appliedState = nil
        appliedStaleDate = nil
        appliedTrackID = nil
        guard let activity else { return }
        self.activity = nil
        Task {
            if #available(iOS 16.2, *) {
                await activity.end(nil, dismissalPolicy: .immediate)
            } else {
                await activity.end(using: nil, dismissalPolicy: .immediate)
            }
        }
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
        guard artworkCache[trackID] == nil, artworkTrackID != trackID, let url else { return }
        artworkTask?.cancel()
        artworkTrackID = trackID
        artworkTask = Task { [weak self] in
            let image = await ImageCache.shared.image(for: url)
            guard let self, !Task.isCancelled, self.artworkTrackID == trackID,
                  let image, let jpeg = Self.jpegData(from: image) else { return }
            self.artworkCache[trackID] = jpeg
            // Fill the artwork in without disturbing the rest of the state.
            guard self.appliedTrackID == trackID, var state = self.appliedState,
                  state.artworkJPEG == nil, let activity = self.activity else { return }
            state.artworkJPEG = jpeg
            self.appliedState = state
            if #available(iOS 16.2, *) {
                await activity.update(ActivityContent(state: state, staleDate: self.appliedStaleDate, relevanceScore: 100))
            }
        }
    }

    /// Square center-cropped JPEG small enough to ride in the activity
    /// state. The whole encoded payload (attributes + state) is capped
    /// at 4 KB and Data rides base64-encoded (+1/3), so the artwork
    /// budget is 1.7 KB; step down until it fits, and give up on
    /// artwork rather than fail the activity.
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
