// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Combine
import Foundation

enum AutoMixMode: String, CaseIterable, Identifiable, Sendable {
    case smart
    case fixed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: String(localized: "智能过渡")
        case .fixed: String(localized: "固定淡化")
        }
    }

    var description: String {
        switch self {
        case .smart: String(localized: "只分析上一首结尾和下一首开头各 60 秒的节拍、调性、人声与响度，找自然衔接点；调性相冲或速度差太大时改用回声收尾，不硬叠。专辑顺序播放和全景声不做过渡，手动切歌直接切。")
        case .fixed: String(localized: "不分析歌曲，每次按固定时长重叠淡化。简单可预期，但可能掐掉结尾或前奏。")
        }
    }
}

enum AutoMixTransitionBars: Int, CaseIterable, Identifiable, Sendable {
    case four = 4
    case eight = 8
    case sixteen = 16

    var id: Int { rawValue }
    var title: String { String(localized: "\(rawValue) 小节（约 \(rawValue * 2) 秒）") }
}

enum AutoMixTailCutBars: Int, CaseIterable, Identifiable, Sendable {
    case none = 0
    case two = 2
    case four = 4
    case eight = 8

    var id: Int { rawValue }

    var title: String {
        rawValue == 0 ? String(localized: "唱到结尾") : String(localized: "提前 \(rawValue) 小节结束")
    }
}

enum AutoMixFadeCurve: String, CaseIterable, Identifiable, Sendable {
    case equalPower
    case smooth
    case linear

    var id: String { rawValue }

    var title: String {
        switch self {
        case .equalPower: String(localized: "等功率（推荐）")
        case .smooth: String(localized: "平滑")
        case .linear: String(localized: "线性")
        }
    }

    var description: String {
        switch self {
        case .equalPower: String(localized: "让交叉淡化中段保持较稳定的听感响度，适合大多数歌曲。")
        case .smooth: String(localized: "开头和结尾变化更缓和，适合舒缓歌曲。")
        case .linear: String(localized: "音量按固定速度变化，效果直接。")
        }
    }
}

enum AutoMixFallbackBehavior: String, CaseIterable, Identifiable, Sendable {
    case crossfade
    case shortCrossfade
    case normal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .crossfade: String(localized: "按固定时长淡化")
        case .shortCrossfade: String(localized: "短淡化 3 秒（推荐）")
        case .normal: String(localized: "不做过渡")
        }
    }

    var description: String {
        switch self {
        case .crossfade: String(localized: "没法智能分析时，按下面设定的固定时长重叠淡化。")
        case .shortCrossfade: String(localized: "没法智能分析时只淡化 3 秒，最接近自然播完再接下一首。")
        case .normal: String(localized: "没法智能分析时等当前歌曲播完再开始下一首。加密音源等特殊情况仍会短淡化。")
        }
    }
}

/// One-tap bundles over the individual smart-transition settings, so
/// most listeners never touch bars/tempo/fallback separately. A preset
/// is derived, not stored: it matches when the underlying values equal
/// the bundle, and any manual tweak reads back as `.custom`.
enum AutoMixStylePreset: String, CaseIterable, Identifiable, Sendable {
    case restrained
    case standard
    case dj
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .restrained: String(localized: "克制（推荐）")
        case .standard: String(localized: "标准")
        case .dj: String(localized: "DJ 感")
        case .custom: String(localized: "自定义")
        }
    }

    var description: String {
        switch self {
        case .restrained:
            String(localized: "约 8 秒过渡、提前 2 小节结束，尽量让歌唱完再自然衔接。")
        case .standard:
            String(localized: "约 16 秒过渡，衔接感更明显，仍不吃前奏。")
        case .dj:
            String(localized: "约 32 秒长混音、提前 4 小节结束，适合电子乐连播。")
        case .custom:
            String(localized: "已手动调整下面的细节设置。")
        }
    }

    /// The bundle a preset applies; nil for `.custom`, which changes
    /// nothing when selected.
    var bundle: (transitionBars: AutoMixTransitionBars,
                 tailCutBars: AutoMixTailCutBars,
                 fallbackBehavior: AutoMixFallbackBehavior)? {
        switch self {
        case .restrained: (.four, .two, .shortCrossfade)
        case .standard: (.eight, .two, .shortCrossfade)
        case .dj: (.sixteen, .four, .crossfade)
        case .custom: nil
        }
    }
}

/// How sure the analysis must be before a smart transition is trusted,
/// in listener terms instead of a bare confidence percentage. Stored
/// through the existing `minimumAnalysisConfidence` key.
enum AutoMixStrictness: String, CaseIterable, Identifiable, Sendable {
    case relaxed
    case standard
    case strict
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .relaxed: String(localized: "宽松")
        case .standard: String(localized: "标准（推荐）")
        case .strict: String(localized: "严格")
        case .custom: String(localized: "自定义")
        }
    }

    var confidence: Double? {
        switch self {
        case .relaxed: 0.30
        case .standard: AutoMixPreferences.defaultMinimumAnalysisConfidence
        case .strict: 0.60
        case .custom: nil
        }
    }

    static func matching(_ confidence: Double) -> AutoMixStrictness {
        for level in [AutoMixStrictness.relaxed, .standard, .strict] {
            if let value = level.confidence,
               abs(value - confidence) < 0.001 {
                return level
            }
        }
        return .custom
    }
}

struct AutoMixConfiguration: Equatable, Sendable {
    let mode: AutoMixMode
    let transitionBars: Int
    let tailCutBars: Int
    let fixedDuration: TimeInterval
    let preloadLeadTime: TimeInterval
    let fadeCurve: AutoMixFadeCurve
    let tempoMatchingEnabled: Bool
    let maximumTempoAdjustmentPercent: Double
    let skipsQuietOpening: Bool
    let minimumAnalysisConfidence: Double
    let analyzesStreamingTracks: Bool
    let fallbackBehavior: AutoMixFallbackBehavior
}

/// The AutoMix options, persisted per key as MeloX does. An `ObservableObject`
/// rather than `@Observable` so the settings page keeps working on iOS 16.
/// Whether AutoMix is on at all stays `SettingsManager.automixEnabled`.
@MainActor
final class AutoMixPreferences: ObservableObject {
    static let shared = AutoMixPreferences()

    static let defaultMode: AutoMixMode = .smart
    // Defaults only apply to fresh installs and `reset()`; values already
    // stored in UserDefaults are read back unchanged in `init`.
    static let defaultTransitionBars: AutoMixTransitionBars = .four
    static let defaultTailCutBars: AutoMixTailCutBars = .two
    static let defaultFixedDuration = 8.0
    static let fixedDurationRange = 3.0...20.0
    static let defaultPreloadLeadTime = 90.0
    static let preloadLeadTimeRange = 30.0...180.0
    static let defaultFadeCurve: AutoMixFadeCurve = .equalPower
    static let defaultTempoMatchingEnabled = true
    static let defaultMaximumTempoAdjustmentPercent = 8.0
    static let maximumTempoAdjustmentPercentRange = 1.0...8.0
    static let defaultSkipsQuietOpening = true
    static let defaultMinimumAnalysisConfidence = 0.42
    static let minimumAnalysisConfidenceRange = 0.2...0.8
    static let defaultAnalyzesStreamingTracks = true
    static let defaultFallbackBehavior: AutoMixFallbackBehavior = .shortCrossfade

    private enum Key {
        static let mode = "autoMix.mode"
        static let transitionBars = "autoMix.transitionBars"
        static let tailCutBars = "autoMix.tailCutBars"
        static let fixedDuration = "autoMix.fixedDuration"
        static let preloadLeadTime = "autoMix.preloadLeadTime"
        static let fadeCurve = "autoMix.fadeCurve"
        static let tempoMatchingEnabled = "autoMix.tempoMatchingEnabled"
        static let maximumTempoAdjustmentPercent = "autoMix.maximumTempoAdjustmentPercent"
        static let skipsQuietOpening = "autoMix.skipsQuietOpening"
        static let minimumAnalysisConfidence = "autoMix.minimumAnalysisConfidence"
        static let analyzesStreamingTracks = "autoMix.analyzesStreamingTracks"
        static let fallbackBehavior = "autoMix.fallbackBehavior"
        static let defaultsMigrationVersion = "autoMix.defaultsMigrationVersion"
    }

    /// One-time migration to the Apple-style restrained defaults
    /// (4 bars / tail-cut 2 / 8% tempo). A stored value migrates only
    /// when it still equals the old default, so anything the listener
    /// deliberately changed away from the old default is kept. Runs
    /// once; afterwards the old values may be chosen again freely.
    static let currentDefaultsMigrationVersion = 2
    private static let legacyTransitionBars = 8
    private static let legacyTailCutBars = 4
    private static let legacyMaximumTempoAdjustmentPercent = 5.0

    @Published var mode: AutoMixMode { didSet { defaults.set(mode.rawValue, forKey: Key.mode) } }
    @Published var transitionBars: AutoMixTransitionBars {
        didSet { defaults.set(transitionBars.rawValue, forKey: Key.transitionBars) }
    }
    @Published var tailCutBars: AutoMixTailCutBars {
        didSet { defaults.set(tailCutBars.rawValue, forKey: Key.tailCutBars) }
    }
    @Published var fixedDuration: Double {
        didSet { clamp(\.fixedDuration, to: Self.fixedDurationRange, key: Key.fixedDuration) }
    }
    @Published var preloadLeadTime: Double {
        didSet { clamp(\.preloadLeadTime, to: Self.preloadLeadTimeRange, key: Key.preloadLeadTime) }
    }
    @Published var fadeCurve: AutoMixFadeCurve { didSet { defaults.set(fadeCurve.rawValue, forKey: Key.fadeCurve) } }
    @Published var tempoMatchingEnabled: Bool {
        didSet { defaults.set(tempoMatchingEnabled, forKey: Key.tempoMatchingEnabled) }
    }
    @Published var maximumTempoAdjustmentPercent: Double {
        didSet {
            clamp(\.maximumTempoAdjustmentPercent, to: Self.maximumTempoAdjustmentPercentRange,
                  key: Key.maximumTempoAdjustmentPercent)
        }
    }
    @Published var skipsQuietOpening: Bool {
        didSet { defaults.set(skipsQuietOpening, forKey: Key.skipsQuietOpening) }
    }
    @Published var minimumAnalysisConfidence: Double {
        didSet {
            clamp(\.minimumAnalysisConfidence, to: Self.minimumAnalysisConfidenceRange,
                  key: Key.minimumAnalysisConfidence)
        }
    }
    @Published var analyzesStreamingTracks: Bool {
        didSet { defaults.set(analyzesStreamingTracks, forKey: Key.analyzesStreamingTracks) }
    }
    @Published var fallbackBehavior: AutoMixFallbackBehavior {
        didSet { defaults.set(fallbackBehavior.rawValue, forKey: Key.fallbackBehavior) }
    }

    /// The style preset the current values amount to.
    var stylePreset: AutoMixStylePreset {
        for preset in [AutoMixStylePreset.restrained, .standard, .dj] {
            guard let bundle = preset.bundle else { continue }
            if transitionBars == bundle.transitionBars,
               tailCutBars == bundle.tailCutBars,
               fallbackBehavior == bundle.fallbackBehavior,
               tempoMatchingEnabled {
                return preset
            }
        }
        return .custom
    }

    func applyStylePreset(_ preset: AutoMixStylePreset) {
        guard let bundle = preset.bundle else { return }
        transitionBars = bundle.transitionBars
        tailCutBars = bundle.tailCutBars
        fallbackBehavior = bundle.fallbackBehavior
        tempoMatchingEnabled = true
    }

    var strictness: AutoMixStrictness {
        AutoMixStrictness.matching(minimumAnalysisConfidence)
    }

    func applyStrictness(_ strictness: AutoMixStrictness) {
        guard let confidence = strictness.confidence else { return }
        minimumAnalysisConfidence = confidence
    }

    var configuration: AutoMixConfiguration {
        AutoMixConfiguration(
            mode: mode,
            transitionBars: transitionBars.rawValue,
            tailCutBars: tailCutBars.rawValue,
            fixedDuration: fixedDuration,
            preloadLeadTime: preloadLeadTime,
            fadeCurve: fadeCurve,
            tempoMatchingEnabled: tempoMatchingEnabled,
            maximumTempoAdjustmentPercent: maximumTempoAdjustmentPercent,
            skipsQuietOpening: skipsQuietOpening,
            minimumAnalysisConfidence: minimumAnalysisConfidence,
            analyzesStreamingTracks: analyzesStreamingTracks,
            fallbackBehavior: fallbackBehavior
        )
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        Self.migrateLegacyDefaults(defaults)
        mode = AutoMixMode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? Self.defaultMode
        transitionBars = AutoMixTransitionBars(rawValue: defaults.integer(forKey: Key.transitionBars))
            ?? Self.defaultTransitionBars
        tailCutBars = defaults.object(forKey: Key.tailCutBars) == nil
            ? Self.defaultTailCutBars
            : AutoMixTailCutBars(rawValue: defaults.integer(forKey: Key.tailCutBars)) ?? Self.defaultTailCutBars
        fixedDuration = Self.fixedDurationRange.clamped(
            defaults.object(forKey: Key.fixedDuration) as? Double ?? Self.defaultFixedDuration)
        preloadLeadTime = Self.preloadLeadTimeRange.clamped(
            defaults.object(forKey: Key.preloadLeadTime) as? Double ?? Self.defaultPreloadLeadTime)
        fadeCurve = AutoMixFadeCurve(rawValue: defaults.string(forKey: Key.fadeCurve) ?? "") ?? Self.defaultFadeCurve
        tempoMatchingEnabled = defaults.object(forKey: Key.tempoMatchingEnabled) as? Bool
            ?? Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.maximumTempoAdjustmentPercentRange.clamped(
            defaults.object(forKey: Key.maximumTempoAdjustmentPercent) as? Double
                ?? Self.defaultMaximumTempoAdjustmentPercent)
        skipsQuietOpening = defaults.object(forKey: Key.skipsQuietOpening) as? Bool ?? Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.minimumAnalysisConfidenceRange.clamped(
            defaults.object(forKey: Key.minimumAnalysisConfidence) as? Double
                ?? Self.defaultMinimumAnalysisConfidence)
        analyzesStreamingTracks = defaults.object(forKey: Key.analyzesStreamingTracks) as? Bool
            ?? Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = AutoMixFallbackBehavior(rawValue: defaults.string(forKey: Key.fallbackBehavior) ?? "")
            ?? Self.defaultFallbackBehavior
    }

    private static func migrateLegacyDefaults(_ defaults: UserDefaults) {
        let version = defaults.integer(forKey: Key.defaultsMigrationVersion)
        guard version < currentDefaultsMigrationVersion else { return }
        // v2 (settings semantics alignment): the old fallback default was
        // a long fixed crossfade, which reintroduced the cut-off feel the
        // smart logic avoids; a stored value still equal to that old
        // default moves to the 3 s short fade. Deliberate choices of the
        // other behaviors are untouched. Idempotent: the version stamp
        // below makes every step run at most once, and v1 steps are
        // skipped for installs that already took them.
        if version >= 1 {
            if defaults.string(forKey: Key.fallbackBehavior)
                == AutoMixFallbackBehavior.crossfade.rawValue {
                defaults.set(
                    defaultFallbackBehavior.rawValue,
                    forKey: Key.fallbackBehavior)
            }
            defaults.set(
                currentDefaultsMigrationVersion,
                forKey: Key.defaultsMigrationVersion)
            return
        }
        if defaults.object(forKey: Key.transitionBars) != nil,
           defaults.integer(forKey: Key.transitionBars) == legacyTransitionBars {
            defaults.set(
                defaultTransitionBars.rawValue, forKey: Key.transitionBars)
        }
        if defaults.object(forKey: Key.tailCutBars) != nil,
           defaults.integer(forKey: Key.tailCutBars) == legacyTailCutBars {
            defaults.set(
                defaultTailCutBars.rawValue, forKey: Key.tailCutBars)
        }
        if let stored = defaults.object(
            forKey: Key.maximumTempoAdjustmentPercent) as? Double,
           abs(stored - legacyMaximumTempoAdjustmentPercent) < 0.001 {
            defaults.set(
                defaultMaximumTempoAdjustmentPercent,
                forKey: Key.maximumTempoAdjustmentPercent)
        }
        if defaults.string(forKey: Key.fallbackBehavior)
            == AutoMixFallbackBehavior.crossfade.rawValue {
            defaults.set(
                defaultFallbackBehavior.rawValue,
                forKey: Key.fallbackBehavior)
        }
        defaults.set(
            currentDefaultsMigrationVersion,
            forKey: Key.defaultsMigrationVersion)
    }

    func reset() {
        mode = Self.defaultMode
        transitionBars = Self.defaultTransitionBars
        tailCutBars = Self.defaultTailCutBars
        fixedDuration = Self.defaultFixedDuration
        preloadLeadTime = Self.defaultPreloadLeadTime
        fadeCurve = Self.defaultFadeCurve
        tempoMatchingEnabled = Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.defaultMaximumTempoAdjustmentPercent
        skipsQuietOpening = Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.defaultMinimumAnalysisConfidence
        analyzesStreamingTracks = Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = Self.defaultFallbackBehavior
    }

    private func clamp(_ keyPath: ReferenceWritableKeyPath<AutoMixPreferences, Double>,
                       to range: ClosedRange<Double>, key: String) {
        let value = self[keyPath: keyPath]
        let clamped = range.clamped(value)
        guard clamped == value else { self[keyPath: keyPath] = clamped; return }
        defaults.set(value, forKey: key)
    }
}

private extension ClosedRange where Bound == Double {
    func clamped(_ value: Double) -> Double {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
