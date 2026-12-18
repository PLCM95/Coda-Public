import SwiftUI

/// AutoMix options, shared by the Mac and iOS settings pages, grouped
/// the way the current logic works: master switch and style first,
/// transition details second, analysis/fallback third, and the
/// rarely-touched knobs under 高级. The master switch is
/// `SettingsManager.automixEnabled`; everything else lives in
/// `AutoMixPreferences`.
struct AutoMixSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var preferences = AutoMixPreferences.shared

    var body: some View {
        Section {
            Toggle(isOn: $settings.automixEnabled) {
                caption("AutoMix",
                        detail: String(localized: "在歌曲之间自然过渡，不再生硬切歌。"))
            }
            .accessibilityIdentifier("autoMixEnabled")
            if settings.automixEnabled {
                Picker("过渡方式", selection: $preferences.mode) {
                    ForEach(AutoMixMode.allCases) { Text($0.title).tag($0) }
                }
                Text(preferences.mode.description)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                if preferences.mode == .smart {
                    Picker("过渡风格", selection: stylePresetBinding) {
                        ForEach(AutoMixStylePreset.allCases) {
                            Text($0.title).tag($0)
                        }
                    }
                    Text(preferences.stylePreset.description)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            SettingsPageHeader("AutoMix")
        }

        if settings.automixEnabled {
            transitionSection
            if preferences.mode == .smart {
                analysisSection
            }
            advancedSection
        }
    }

    // MARK: - 过渡细节

    @ViewBuilder private var transitionSection: some View {
        Section {
            if preferences.mode == .smart {
                Picker("过渡长度", selection: $preferences.transitionBars) {
                    ForEach(AutoMixTransitionBars.allCases) {
                        Text($0.title).tag($0)
                    }
                }
                Picker("上一首结束方式", selection: $preferences.tailCutBars) {
                    ForEach(AutoMixTailCutBars.allCases) {
                        Text($0.title).tag($0)
                    }
                }
                Toggle(isOn: $preferences.tempoMatchingEnabled) {
                    caption(String(localized: "对拍"),
                            detail: String(localized: "过渡时微调两首歌的速度，让节拍对齐；速度差太大时自动缩短过渡，不硬拉。"))
                }
                if preferences.tempoMatchingEnabled {
                    slider("速度最多调整",
                           value: $preferences.maximumTempoAdjustmentPercent,
                           in: AutoMixPreferences.maximumTempoAdjustmentPercentRange,
                           step: 0.5) {
                        $0.formatted(.number.precision(.fractionLength(0...1))) + "%"
                    }
                }
                Toggle(isOn: $preferences.skipsQuietOpening) {
                    caption(String(localized: "跳过安静前奏"),
                            detail: String(localized: "下一首开头太安静时从有声处接，最多跳过 16 秒，不吃掉正常前奏。"))
                }
            } else {
                slider("淡化时长", value: $preferences.fixedDuration,
                       in: AutoMixPreferences.fixedDurationRange, step: 1) {
                    String(localized: "\(Int($0)) 秒")
                }
            }
        } header: {
            Text("过渡细节")
        } footer: {
            if preferences.mode == .smart {
                Text("调性相容时会适当延长过渡，调性相冲、速度差太大或两边都有人声时改用回声收尾。改动细节后过渡风格会变成「自定义」。")
            }
        }
    }

    // MARK: - 分析与回退

    @ViewBuilder private var analysisSection: some View {
        Section {
            Toggle(isOn: $preferences.analyzesStreamingTracks) {
                caption(String(localized: "分析在线歌曲"),
                        detail: String(localized: "只用已经缓存或预取到本机的副本分析，不会为分析额外下载整首歌。开启时副本还没下好会稍等它；关闭时只用现成的缓存副本和以前的分析结果，没有就用下面的回退方式。"))
            }
            Picker("没法智能过渡时", selection: $preferences.fallbackBehavior) {
                ForEach(AutoMixFallbackBehavior.allCases) {
                    Text($0.title).tag($0)
                }
            }
            Text(preferences.fallbackBehavior.description)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            if preferences.fallbackBehavior == .crossfade {
                slider("回退淡化时长", value: $preferences.fixedDuration,
                       in: AutoMixPreferences.fixedDurationRange, step: 1) {
                    String(localized: "\(Int($0)) 秒")
                }
            }
        } header: {
            Text("分析与回退")
        }
    }

    // MARK: - 高级

    @ViewBuilder private var advancedSection: some View {
        Section {
            if preferences.mode == .smart {
                Picker("智能过渡严格程度", selection: strictnessBinding) {
                    ForEach(AutoMixStrictness.allCases) {
                        Text($0.title).tag($0)
                    }
                }
            }
            Picker("淡化曲线", selection: $preferences.fadeCurve) {
                ForEach(AutoMixFadeCurve.allCases) { Text($0.title).tag($0) }
            }
            Text(preferences.fadeCurve.description)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            slider("提前准备", value: $preferences.preloadLeadTime,
                   in: AutoMixPreferences.preloadLeadTimeRange, step: 10) {
                String(localized: "结束前 \(Int($0)) 秒")
            }
            Button("恢复推荐设置") { preferences.reset() }
        } header: {
            Text("高级")
        } footer: {
            Text(advancedFooter)
        }
    }

    private var advancedFooter: String {
        if preferences.mode == .smart {
            return String(localized: "严格程度越高，分析不够可靠时越倾向于用回退方式。智能过渡至少提前 60 秒开始准备，播放卡顿时会先让行，不抢带宽。")
        }
        return String(localized: "提前准备决定在上一首结束前多久开始准备下一首。")
    }

    // MARK: - Bindings for derived choices

    private var stylePresetBinding: Binding<AutoMixStylePreset> {
        Binding(
            get: { preferences.stylePreset },
            set: { preferences.applyStylePreset($0) }
        )
    }

    private var strictnessBinding: Binding<AutoMixStrictness> {
        Binding(
            get: { preferences.strictness },
            set: { preferences.applyStrictness($0) }
        )
    }

    // MARK: - Row helpers

    private func caption(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Text(title)
            Text(detail)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func slider(_ title: LocalizedStringKey, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value.wrappedValue))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
                .accessibilityValue(format(value.wrappedValue))
        }
    }
}
