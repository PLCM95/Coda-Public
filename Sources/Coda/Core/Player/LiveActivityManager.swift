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
    // Latest payloads, so every refresh works from settled values.
    private var isPlaying = false
    private var track: Track?
    private var enabled = true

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
                MainActor.assumeIsolated { self?.refresh() }
            }
            .store(in: &cancellables)

        // Re-attach to an activity a previous process left running
        // instead of stacking a second one beside it.
        if #available(iOS 16.2, *) {
            activityController().adoptExisting()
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
            progressFraction: fraction)
        do {
            try controller.apply(state, trackID: track.id,
                                 artworkURL: track.album.picUrl?.resizedImageURL(240),
                                 staleDate: staleDate(from: now, duration: duration, position: position))
            statusText = "运行中"
        } catch PlaybackActivityController.ApplyError.activitiesDisabled {
            statusText = "系统已关闭实时活动"
        } catch {
            statusText = "启动失败：\(error.localizedDescription)"
        }
    }

    /// Playing: the track's end plus a minute of grace, capped at the
    /// system's eight-hour activity limit. Paused: half an hour, so a
    /// forgotten pause does not leave a stale ticket on the lock screen.
    private func staleDate(from now: Date, duration: TimeInterval, position: TimeInterval) -> Date {
        guard isPlaying else { return now.addingTimeInterval(1800) }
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
    }

    private var activity: Activity<PlaybackActivityAttributes>?
    private var appliedState: PlaybackActivityAttributes.ContentState?
    private var appliedStaleDate: Date?
    private var appliedTrackID: Int?
    private var artworkCache: [Int: Data] = [:]
    private var artworkTask: Task<Void, Never>?
    private var artworkTrackID: Int?

    func artwork(for trackID: Int) -> Data? {
        artworkCache[trackID]
    }

    /// Takes over an activity left running by a previous process and ends
    /// any extras, so the island never stacks duplicates. The adopted
    /// activity's applied state is unknown, so the next apply always
    /// pushes a full update.
    @available(iOS 16.2, *)
    func adoptExisting() {
        guard activity == nil else { return }
        let existing = Activity<PlaybackActivityAttributes>.activities
        guard let first = existing.first else { return }
        activity = first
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
        if activity == nil {
            adoptExisting()
        }
        if activity != nil, appliedTrackID == trackID, let appliedState,
           Self.isEquivalent(appliedState, state),
           let appliedStaleDate, staleDate.timeIntervalSince(appliedStaleDate) <= 1 {
            return
        }
        appliedState = state
        appliedStaleDate = staleDate
        appliedTrackID = trackID
        let content = ActivityContent(state: state, staleDate: staleDate)
        if let activity {
            Task { await activity.update(content) }
        } else {
            activity = try Activity.request(
                attributes: PlaybackActivityAttributes(trackID: trackID),
                content: content, pushType: nil)
        }
    }

    func end() {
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
              lhs.artworkJPEG == rhs.artworkJPEG else { return false }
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
                await activity.update(ActivityContent(state: state, staleDate: self.appliedStaleDate))
            }
        }
    }

    /// Square center-cropped JPEG small enough to ride in the activity
    /// state: 120px at 0.7, stepping down to 80px at 0.6 past 16 KB.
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
        if let data = render(pixels: 120, quality: 0.7), data.count <= 16_384 { return data }
        return render(pixels: 80, quality: 0.6)
    }
}
#endif
