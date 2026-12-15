#if os(iOS)
import ActivityKit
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
    }

    var trackID: Int
}
#endif
