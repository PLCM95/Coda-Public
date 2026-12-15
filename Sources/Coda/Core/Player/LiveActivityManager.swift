import Combine
import Foundation
#if os(iOS)
import ActivityKit
import UIKit
#endif

/// Entry points the app target can call across the module boundary.
/// `PlayerService` itself is internal to CodaCore, so the app shell goes
/// through these two functions instead of touching it directly.
public enum LiveActivityBootstrap {
    /// Starts mirroring playback into the Live Activity. Safe to call once
    /// at launch; repeated calls re-attach harmlessly.
    @MainActor
    public static func start() {
        LiveActivityManager.shared.attach(to: PlayerService.shared)
    }

    /// Handles `coda://nowplaying` (the Live Activity tap target): brings
    /// the player page up when a track is loaded.
    @MainActor
    public static func openNowPlaying() {
        guard PlayerService.shared.currentTrack != nil else { return }
        PlayerService.shared.showNowPlaying = true
    }
}

/// Drives the lyric Live Activity from the same payloads the lock-screen
/// lyrics use: the emitted `activeIndex` and `lyrics` values, never a
/// re-read of the cursor (which would observe the pre-assignment value).
/// The activity shows the first line during the prelude and then follows
/// the cursor line by line; without lyrics the system's own media island
/// keeps the stage.
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private weak var player: PlayerService?
    private var cancellables: Set<AnyCancellable> = []
    // Latest payloads, so every refresh works from settled values.
    private var activeIndex: Int?
    private var lyrics: ParsedLyrics?
    private var isPlaying = false
    private var track: Track?
    private var enabled = true

    #if os(iOS)
    /// Type-erased `LyricActivityController` (iOS 16.1+), created lazily.
    private var controllerStorage: AnyObject?
    #endif

    func attach(to player: PlayerService) {
        self.player = player
        cancellables.removeAll()
        #if os(iOS)
        activeIndex = player.lyricsCursor.activeIndex
        lyrics = player.lyrics
        isPlaying = player.isPlaying
        track = player.currentTrack
        enabled = SettingsManager.shared.liveActivityLyrics

        Publishers.CombineLatest3(
            player.lyricsCursor.$activeIndex.removeDuplicates(),
            player.$lyrics,
            player.$isPlaying
        )
        .sink { [weak self] index, lyrics, playing in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeIndex = index
                self.lyrics = lyrics
                self.isPlaying = playing
                self.refresh()
            }
        }
        .store(in: &cancellables)

        player.$currentTrack
            .sink { [weak self] track in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.track = track
                    self.refresh()
                }
            }
            .store(in: &cancellables)

        // A seek moves the progress window without flipping the line.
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

        refresh()
        #endif
    }

    #if os(iOS)
    private func refresh() {
        guard #available(iOS 16.1, *) else { return }
        let controller = activityController()
        guard enabled, let player, let track, let line = displayLine() else {
            controller.end()
            return
        }
        let duration = player.duration
        let position = player.livePlaybackTime
        let fraction = duration > 0 ? min(max(position / duration, 0), 1) : 0
        let now = Date()
        let state = LyricActivityAttributes.ContentState(
            lyricLine: line.text,
            translationLine: line.translation,
            songTitle: track.name,
            artist: track.artistNames,
            isPlaying: isPlaying,
            artworkJPEG: controller.artwork(for: track.id),
            progressStart: isPlaying && duration > 0 ? now.addingTimeInterval(-position) : nil,
            progressEnd: isPlaying && duration > 0 ? now.addingTimeInterval(duration - position) : nil,
            progressFraction: fraction)
        controller.apply(state, trackID: track.id,
                         artworkURL: track.album.picUrl?.resizedImageURL(240),
                         staleDate: staleDate(from: now, line: line))
    }

    /// The line the island shows, with its translation when the lyrics
    /// carry one. `lineIndex` is where the text came from in
    /// `lyrics.lines`; `isPrelude` marks the first line shown ahead of
    /// the cursor's first flip.
    private struct DisplayLine {
        var text: String
        var translation: String?
        var lineIndex: Int
        var isPrelude: Bool
    }

    /// Mirrors `PlayerService.currentLyricLineText`, computed from the
    /// subscription payloads instead of the cursor's stored value. Before
    /// the first line starts (no active index yet) the first sung line
    /// stands in, so the island is not empty through the intro; the
    /// position guard keeps that stand-in from appearing in the outro,
    /// where the index also clears.
    private func displayLine() -> DisplayLine? {
        guard let lyrics, !lyrics.isEmpty, !lyrics.isInstrumental else { return nil }
        if let activeIndex {
            guard lyrics.lines.indices.contains(activeIndex) else { return nil }
            let line = lyrics.lines[activeIndex]
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return DisplayLine(text: text, translation: Self.trimmed(line.translation),
                               lineIndex: activeIndex, isPrelude: false)
        }
        guard isPlaying, let player,
              let first = lyrics.lines.firstIndex(where: {
                  !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return nil }
        let line = lyrics.lines[first]
        guard player.lyricsCursor.playbackTime < line.time + 1 else { return nil }
        return DisplayLine(text: line.text.trimmingCharacters(in: .whitespacesAndNewlines),
                           translation: Self.trimmed(line.translation),
                           lineIndex: first, isPrelude: true)
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The next line boundary, so a suspended app leaves a dimmed activity
    /// rather than a wrong line. During the prelude the boundary is the
    /// first line's start. Paused playback holds for ten minutes.
    private func staleDate(from now: Date, line: DisplayLine) -> Date {
        guard isPlaying, let player, let lyrics else {
            return now.addingTimeInterval(isPlaying ? 30 : 600)
        }
        if line.isPrelude {
            let delay = lyrics.lines[line.lineIndex].time - player.lyricsCursor.playbackTime
            return now.addingTimeInterval(min(max(delay + 2, 3), 120))
        }
        guard lyrics.lines.indices.contains(line.lineIndex + 1) else {
            return now.addingTimeInterval(30)
        }
        let delay = lyrics.lines[line.lineIndex + 1].time - player.lyricsCursor.playbackTime
        return now.addingTimeInterval(min(max(delay + 2, 3), 120))
    }

    @available(iOS 16.1, *)
    private func activityController() -> LyricActivityController {
        if let controller = controllerStorage as? LyricActivityController { return controller }
        let controller = LyricActivityController()
        controllerStorage = controller
        return controller
    }
    #endif
}

#if os(iOS)
/// Owns the `Activity` handle, the last applied state (for dedupe) and the
/// per-track artwork cache. Split from the manager so every ActivityKit
/// type lives behind one availability boundary.
@MainActor
@available(iOS 16.1, *)
private final class LyricActivityController {
    private var activity: Activity<LyricActivityAttributes>?
    private var appliedState: LyricActivityAttributes.ContentState?
    private var appliedStaleDate: Date?
    private var appliedTrackID: Int?
    private var artworkCache: [Int: Data] = [:]
    private var artworkTask: Task<Void, Never>?
    private var artworkTrackID: Int?

    func artwork(for trackID: Int) -> Data? {
        artworkCache[trackID]
    }

    func apply(_ state: LyricActivityAttributes.ContentState, trackID: Int,
               artworkURL: URL?, staleDate: Date) {
        // ActivityContent and the content-based request/update are iOS 16.2
        // APIs; on 16.1 the feature simply stays off.
        guard #available(iOS 16.2, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            end()
            return
        }
        fetchArtworkIfNeeded(trackID: trackID, url: artworkURL)
        // The prelude-to-first-line flip keeps the same text, so dedupe
        // must still let a materially later stale date through, or the
        // island would dim two seconds into the first line.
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
            Task { await Self.update(activity, content: content) }
        } else {
            activity = try? Activity.request(
                attributes: LyricActivityAttributes(trackID: trackID),
                content: content, pushType: nil)
        }
    }

    func end() {
        artworkTask?.cancel()
        artworkTask = nil
        artworkTrackID = nil
        appliedState = nil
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

    @available(iOS 16.2, *)
    private static func update(_ activity: Activity<LyricActivityAttributes>,
                               content: ActivityContent<LyricActivityAttributes.ContentState>) async {
        await activity.update(content, relevanceScore: 50)
    }

    /// States count as the same when only the progress window drifted by
    /// less than a second (every refresh re-anchors it); a seek moves it
    /// by more and goes through.
    private static func isEquivalent(_ lhs: LyricActivityAttributes.ContentState,
                                     _ rhs: LyricActivityAttributes.ContentState) -> Bool {
        guard lhs.lyricLine == rhs.lyricLine, lhs.translationLine == rhs.translationLine,
              lhs.songTitle == rhs.songTitle,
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
                await Self.update(activity, content: ActivityContent(state: state, staleDate: self.appliedStaleDate))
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
