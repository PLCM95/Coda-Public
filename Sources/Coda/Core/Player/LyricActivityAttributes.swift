#if os(iOS)
import ActivityKit
import Foundation

/// Live Activity payload shared by the app (which drives updates) and the
/// widget extension (which renders). The same file is compiled into both
/// targets; keep it free of CodaCore-internal dependencies so the extension
/// stays light. Artwork travels as JPEG data inside the state, so no App
/// Group container is required — that keeps the activity working under
/// re-signing profiles that carry no app-group entitlement.
@available(iOS 16.1, *)
struct LyricActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// The lyric line currently sung (the first line during the prelude).
        var lyricLine: String
        /// Translation of `lyricLine`, when the lyrics carry one.
        var translationLine: String?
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
