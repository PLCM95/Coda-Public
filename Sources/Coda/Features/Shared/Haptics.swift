import Foundation
#if os(iOS)
import UIKit
#endif

/// The one place tactile feedback is fired from, so the settings switch
/// governs every vibration in the app (including the ones that predate it:
/// swipe-to-skip, Cover Flow ticks, shake-to-rotate) and two layers acting
/// on the same tap cannot stack into a double buzz.
///
/// Strengths sit one notch above the old ad-hoc `.light` impacts, which
/// were easy to miss: transport and other committed actions are `.medium`,
/// panel switches and seeks stay `.light`, and only Cover Flow's passing
/// rows keep the faint selection tick. Nothing uses `.heavy` — at this
/// frequency it reads as an error, not a confirmation.
@MainActor
enum Haptics {
    enum Kind: Hashable {
        /// Play / pause button.
        case playPause
        /// Previous / next, by button or by swiping the capsule.
        case skip
        /// Favorite star and the collect toggles behind it.
        case favorite
        /// Shuffle / repeat mode changes.
        case mode
        /// Locate-current-track button.
        case locate
        /// A manual start: tapping a song anywhere, play-all, shuffle-play.
        case startPlayback
        /// 评论 / 待播 / 歌词 panel switches.
        case panel
        /// Progress scrub released (the seek commits).
        case scrubEnd
        /// Tapping a lyric line to jump there.
        case lyricSeek
        /// Cover Flow row passing under the finger.
        case selectionTick
        /// Shake-to-rotate flipping the orientation.
        case shake
    }

    #if os(iOS)
    // Retained so `prepare()` actually warms the Taptic Engine; a generator
    // created at fire time can land late and weak.
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let selection = UISelectionFeedbackGenerator()
    private static var lastFired: [Kind: TimeInterval] = [:]

    /// Warm the engine at gesture start so the commit impact is not late.
    static func prepare() {
        guard SettingsManager.shared.hapticFeedbackEnabled,
              UIApplication.shared.applicationState == .active else { return }
        medium.prepare()
        light.prepare()
        selection.prepare()
    }

    static func fire(_ kind: Kind) {
        guard SettingsManager.shared.hapticFeedbackEnabled else { return }
        // A gesture and the service call it commits (swipe → next()) both
        // report the same action; the second report inside the window is
        // the same tap, not a new one. Cover Flow ticks are exempt beyond
        // their own spacing, which the caller already enforces.
        // Remote commands (lock screen, Bluetooth, CarPlay) reach the same
        // service entry points; the phone in a pocket must not buzz for them.
        guard UIApplication.shared.applicationState == .active else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Skip gets a wider window: the swipe gestures fire at commit and
        // the service call lands after their slide animation (~0.2s).
        let window: TimeInterval = switch kind {
        case .selectionTick: 0.03
        case .skip: 0.32
        default: 0.22
        }
        if let last = lastFired[kind], now - last < window { return }
        lastFired[kind] = now
        switch kind {
        case .playPause, .startPlayback:
            medium.impactOccurred(intensity: 1)
            medium.prepare()
        case .skip, .locate:
            medium.impactOccurred(intensity: 0.85)
            medium.prepare()
        case .favorite:
            medium.impactOccurred(intensity: 0.8)
            medium.prepare()
        case .mode:
            medium.impactOccurred(intensity: 0.65)
            medium.prepare()
        case .shake:
            medium.impactOccurred()
            medium.prepare()
        case .panel:
            light.impactOccurred(intensity: 0.8)
            light.prepare()
        case .scrubEnd, .lyricSeek:
            light.impactOccurred(intensity: 1)
            light.prepare()
        case .selectionTick:
            selection.selectionChanged()
            selection.prepare()
        }
    }
    #else
    /// macOS has no Taptic Engine in this sense; call sites stay shared.
    static func prepare() {}
    static func fire(_ kind: Kind) {}
    #endif
}
