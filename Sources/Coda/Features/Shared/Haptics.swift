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
/// rows keep the faint selection tick. Those are the `.standard` intensity
/// setting, unchanged from before the setting existed. `.weak` drops every
/// impact one style notch (medium → light, light stays light but softer);
/// `.strong` raises one notch (light → medium, medium → heavy at reduced
/// intensity, so it reads as firmer rather than as an error). Scaling
/// intensity alone could not do this: the strongest actions already sit at
/// medium 1.0, where a multiplier has nowhere to go.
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
        /// A manual start: tapping a song anywhere, play-all, shuffle-play,
        /// a listening-mode card.
        case startPlayback
        /// 评论 / 待播 / 歌词 panel switches.
        case panel
        /// Bottom tab switches (推荐 / 探索 / 搜索 / 音乐库), by tap only:
        /// re-tapping the current tab and programmatic switches stay silent.
        case tabSwitch
        /// Finger lands on the progress / volume rail.
        case scrubStart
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
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static let selection = UISelectionFeedbackGenerator()
    private static var lastFired: [Kind: TimeInterval] = [:]

    /// Warm the engine at gesture start so the commit impact is not late.
    static func prepare() {
        guard SettingsManager.shared.hapticFeedbackEnabled,
              UIApplication.shared.applicationState == .active else { return }
        heavy.prepare()
        medium.prepare()
        light.prepare()
        selection.prepare()
    }

    static func fire(_ kind: Kind) {
        guard SettingsManager.shared.hapticFeedbackEnabled else { return }
        // Remote commands (lock screen, Bluetooth, CarPlay) reach the same
        // service entry points; the phone in a pocket must not buzz for them.
        guard UIApplication.shared.applicationState == .active else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A gesture and the service call it commits (swipe → next()) both
        // report the same action; the second report inside the window is
        // the same tap, not a new one. Cover Flow ticks are exempt beyond
        // their own spacing, which the caller already enforces.
        // Skip gets a wider window: the swipe gestures fire at commit and
        // the service call lands after their slide animation (~0.2s).
        let window: TimeInterval = switch kind {
        case .selectionTick: 0.03
        case .skip: 0.32
        // Tab entries are mutually exclusive per surface, so this only
        // guards a mirrored double-report landing a runloop later; a
        // shorter window keeps rapid tab-to-tab taps each felt.
        case .tabSwitch: 0.12
        case .scrubStart, .scrubEnd: 0.05
        default: 0.22
        }
        if let last = lastFired[kind], now - last < window { return }
        lastFired[kind] = now
        impact(kind, at: SettingsManager.shared.hapticIntensity)
    }

    /// One representative impact at the newly chosen intensity, for the
    /// settings picker. Bypasses the dedupe window — tapping through the
    /// segments faster than the window must still let each step be felt —
    /// and leaves `lastFired` alone, so it cannot swallow a real action
    /// that follows it. The switch and foreground rules still apply.
    static func previewIntensity() {
        guard SettingsManager.shared.hapticFeedbackEnabled,
              UIApplication.shared.applicationState == .active else { return }
        impact(.playPause, at: SettingsManager.shared.hapticIntensity)
    }

    /// The style/intensity table. `.standard` is exactly the pre-setting
    /// feel, value for value; weak and strong move one style notch so the
    /// difference is felt even where standard already saturates intensity.
    private static func impact(_ kind: Kind, at intensity: HapticIntensity) {
        switch (kind, intensity) {
        case (.playPause, .weak), (.startPlayback, .weak), (.shake, .weak):
            light.impactOccurred(intensity: 1)
            light.prepare()
        case (.playPause, .standard), (.startPlayback, .standard):
            medium.impactOccurred(intensity: 1)
            medium.prepare()
        case (.playPause, .strong), (.startPlayback, .strong), (.shake, .strong):
            heavy.impactOccurred(intensity: 0.85)
            heavy.prepare()
        case (.shake, .standard):
            // The original call, kept verbatim so standard cannot drift.
            medium.impactOccurred()
            medium.prepare()
        case (.skip, .weak), (.locate, .weak):
            light.impactOccurred(intensity: 0.85)
            light.prepare()
        case (.skip, .standard), (.locate, .standard):
            medium.impactOccurred(intensity: 0.85)
            medium.prepare()
        case (.skip, .strong), (.locate, .strong):
            heavy.impactOccurred(intensity: 0.7)
            heavy.prepare()
        case (.favorite, .weak):
            light.impactOccurred(intensity: 0.8)
            light.prepare()
        case (.favorite, .standard):
            medium.impactOccurred(intensity: 0.8)
            medium.prepare()
        case (.favorite, .strong):
            heavy.impactOccurred(intensity: 0.65)
            heavy.prepare()
        case (.mode, .weak):
            light.impactOccurred(intensity: 0.6)
            light.prepare()
        case (.mode, .standard):
            medium.impactOccurred(intensity: 0.65)
            medium.prepare()
        case (.mode, .strong):
            medium.impactOccurred(intensity: 1)
            medium.prepare()
        case (.panel, .weak), (.tabSwitch, .weak):
            light.impactOccurred(intensity: 0.45)
            light.prepare()
        case (.panel, .standard), (.tabSwitch, .standard):
            light.impactOccurred(intensity: 0.8)
            light.prepare()
        case (.panel, .strong), (.tabSwitch, .strong):
            medium.impactOccurred(intensity: 0.85)
            medium.prepare()
        case (.scrubStart, .weak), (.scrubEnd, .weak):
            light.impactOccurred(intensity: 0.25)
            light.prepare()
        case (.lyricSeek, .weak):
            light.impactOccurred(intensity: 0.55)
            light.prepare()
        case (.scrubStart, .standard), (.scrubEnd, .standard):
            light.impactOccurred(intensity: 0.35)
            light.prepare()
        case (.lyricSeek, .standard):
            light.impactOccurred(intensity: 0.7)
            light.prepare()
        case (.scrubStart, .strong), (.scrubEnd, .strong):
            light.impactOccurred(intensity: 0.55)
            light.prepare()
        case (.lyricSeek, .strong):
            medium.impactOccurred(intensity: 1)
            medium.prepare()
        case (.selectionTick, .strong):
            // The selection tick has no stronger form; a soft light impact
            // is its strong step. Rows pass at the caller's spacing, so
            // this stays below the panel strength.
            light.impactOccurred(intensity: 0.55)
            light.prepare()
        case (.selectionTick, .weak), (.selectionTick, .standard):
            // Already the faintest feedback there is; weak cannot go lower.
            selection.selectionChanged()
            selection.prepare()
        }
    }
    #else
    /// macOS has no Taptic Engine in this sense; call sites stay shared.
    static func prepare() {}
    static func fire(_ kind: Kind) {}
    static func previewIntensity() {}
    #endif
}
