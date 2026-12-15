#if os(iOS)
import ActivityKit
import AppIntents
import Foundation

/// Live Activity payload shared by the app (which drives updates) and the
/// widget extension (which renders). The same file is compiled into both
/// targets; keep it free of CodaCore-internal dependencies so the extension
/// stays light.
///
/// The activity is a playback "entry ticket": song identity, play state,
/// artwork and a progress window, so the Dynamic Island and lock screen
/// always offer a tap target back into the app while music plays. Tapping
/// it opens the app (the system default), landing wherever the user left
/// off. No lyrics ride in the activity — lock-screen lyrics stay on the
/// Now Playing channel. Artwork travels as JPEG data inside the state, so
/// no App Group container is required — that keeps the activity working
/// under re-signing profiles that carry no app-group entitlement.
@available(iOS 16.1, *)
struct PlaybackActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var songTitle: String
        var artist: String
        var isPlaying: Bool
        /// Small square JPEG of the album cover, when available.
        var artworkJPEG: Data?
        /// Wall-clock bounds of the track for timer-rendered progress;
        /// nil while paused (the fraction below is shown instead).
        var progressStart: Date?
        var progressEnd: Date?
        /// Played fraction 0...1, used while paused.
        var progressFraction: Double
        /// Lock-screen banner: where the stream actually comes from
        /// (e.g. 网易云 / 汽水 / a custom source's name).
        var sourceLabel: String
        /// Served quality tier as the player badge names it （无损 /
        /// 高品质 / Hi-Res …）；nil while unknown.
        var qualityLabel: String?
        /// Banner playback mode: sequential / shuffle / single /
        /// playlist. A raw string so the extension needs no player types.
        var mode: String
        /// Whether the current track is in the user's liked songs.
        var isFavorite: Bool
    }

    var trackID: Int
}

/// Actions the lock-screen banner buttons can ask the app to perform.
/// The intent types live in this shared file so the extension can render
/// `Button(intent:)`; `perform()` runs in the app process, where
/// `LiveActivityManager` has registered `handler`. In the extension
/// process the handler is never set and never called.
enum LiveActivityAction: Sendable {
    case cycleMode
    case toggleFavorite
}

enum LiveActivityIntentActions {
    nonisolated(unsafe) static var handler: (@MainActor @Sendable (LiveActivityAction) async -> Void)?
}

@available(iOS 17.0, *)
struct CyclePlaybackModeIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "切换播放模式"

    func perform() async throws -> some IntentResult {
        await LiveActivityIntentActions.handler?(.cycleMode)
        return .result()
    }
}

@available(iOS 17.0, *)
struct ToggleFavoriteIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "收藏/取消收藏"

    func perform() async throws -> some IntentResult {
        await LiveActivityIntentActions.handler?(.toggleFavorite)
        return .result()
    }
}
#endif
