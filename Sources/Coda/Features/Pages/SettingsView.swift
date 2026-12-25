import SwiftUI

/// A second-level settings page. Pushed as `Destination.settings(_:)` on every
/// platform: the main column's stack on Mac and iPad, the sheet's own on iPhone.
enum SettingsPage: Hashable {
    /// Theme and device behavior on iOS; theme and desktop lyrics on Mac.
    case general
    #if os(macOS)
    case shortcuts
    #endif
    case audioAndCache
    case autoMix
    case customSources
    case plugins
    case storage
    case sync
    case runLog
    case about
    case licenses
}

/// The settings root: account management in place, everything else one level down.
struct SettingsView: View {
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @ObservedObject private var settings = SettingsManager.shared
    #if os(iOS)
    /// Edit mode for the Form, read by the account cards.
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        // The login sheet hangs off this plain container, not the Form: a sheet on
        // the Form is rebuilt when iOS snapshots the app on the way to the
        // background, which reset a QR login the user was scanning elsewhere.
        VStack(spacing: 0) {
            settingsForm
                .accessibilityIdentifier("settingsForm")
        }
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
    }

    private var settingsForm: some View {
        SettingsPageForm {
            MusicAccountsSection(presentation: accountsPresentation)

            Section {
                #if os(macOS)
                SettingsPageLink(page: .general, title: "外观", systemImage: "paintbrush")
                SettingsPageLink(page: .shortcuts, title: "快捷键", systemImage: "keyboard")
                #else
                SettingsPageLink(page: .general, title: "通用", systemImage: "gearshape")
                #endif
                SettingsPageLink(page: .audioAndCache, title: "音质与缓存", systemImage: "hifispeaker") {
                    Text(settings.usesCellularQuality ? settings.cellularPlaybackQuality.title : settings.wifiPlaybackQuality.title)
                }
                AutoMixSettingsLink()
            }

            Section {
                SettingsPageLink(page: .customSources, title: "自定义源管理", systemImage: "waveform.badge.plus")
                PluginsSettingsLink()
            }

            Section {
                SettingsPageLink(page: .storage, title: "存储空间", systemImage: "internaldrive")
                SyncSettingsLink()
            }

            Section {
                SettingsPageLink(page: .runLog, title: "运行日志", systemImage: "list.bullet.rectangle")
                SettingsPageLink(page: .about, title: "关于", systemImage: "info.circle")
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        // Leaving settings ends any reordering.
        .onDisappear { SettingsReordering.shared.target = nil }
    }
}

/// The page behind `Destination.settings(_:)`.
struct SettingsPageView: View {
    let page: SettingsPage

    var body: some View {
        switch page {
        case .general: GeneralSettingsPage()
        #if os(macOS)
        case .shortcuts: ShortcutSettingsView()
        #endif
        case .audioAndCache: AudioAndCacheSettingsPage()
        case .autoMix: AutoMixSettingsPage()
        case .customSources: CustomSourcesSettingsPage()
        case .plugins: PluginsView()
        case .storage: StorageSettingsPage()
        case .sync: SyncSettingsPage()
        case .runLog: RunLogView()
        case .about: AboutSettingsPage()
        case .licenses: OpenSourceLicensesView()
        }
    }
}

// MARK: - Root rows

/// A root row that opens a settings page, with an optional state on the trailing side.
struct SettingsPageLink<Status: View>: View {
    let page: SettingsPage
    let title: LocalizedStringKey
    let systemImage: String
    @ViewBuilder var status: Status

    var body: some View {
        NavigationLink(value: Destination.settings(page)) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                status.foregroundStyle(.secondary)
            }
        }
        .pageFormNavigationRow()
    }
}

extension SettingsPageLink where Status == EmptyView {
    init(page: SettingsPage, title: LocalizedStringKey, systemImage: String) {
        self.init(page: page, title: title, systemImage: systemImage) { EmptyView() }
    }
}

private struct AutoMixSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .autoMix, title: "AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            Text(settings.automixEnabled ? "已开启" : "已关闭")
        }
    }
}

/// Flags a sync problem, or plugins waiting for approval, that only the page itself can resolve.
private struct SyncSettingsLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .sync, title: "iCloud 同步", systemImage: "icloud") {
            if sync.errorMessage != nil || (sync.connected && !plugins.pluginsAwaitingApproval.isEmpty) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("需要处理")
            }
            Text(sync.enabled ? "已开启" : "已关闭")
        }
    }
}

// MARK: - Pages

/// The grouped form shared by the settings root and its pages.
private struct SettingsPageForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            Group { content }
                .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
    }
}

/// Names a page above its first section on Mac, where the window hides the
/// navigation title; iOS already shows it in the navigation bar.
struct SettingsPageHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        #if os(macOS)
        Text(title)
        #endif
    }
}

private extension View {
    func settingsPageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

private struct GeneralSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var liveActivity = LiveActivityManager.shared

    var body: some View {
        #if os(macOS)
        SettingsPageForm {
            Section("外观") {
                themePicker
            }
            Section {
                Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                if settings.showDesktopLyrics {
                    Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                }
            } footer: {
                Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
            }
        }
        .settingsPageTitle("外观")
        #else
        SettingsPageForm {
            Section { themePicker }
            Section {
                toggle("播放页常亮", detail: "停留在播放页时屏幕不会自动锁定", isOn: $settings.keepNowPlayingAwake)
                toggle("允许与其他应用同时播放", detail: "锁屏、控制中心与车载将不显示播放的歌曲", isOn: $settings.mixWithOtherApps)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    toggle("摇一摇切换横竖屏", detail: "开启系统竖排方向锁定时也可切换", isOn: $settings.shakeToRotate)
                }
                toggle("振动反馈", detail: "播放、切歌、收藏等操作时振动", isOn: $settings.hapticFeedbackEnabled)
                HStack {
                    Text("振动强度")
                        .foregroundStyle(settings.hapticFeedbackEnabled ? .primary : .secondary)
                    Spacer()
                    Picker("振动强度", selection: $settings.hapticIntensity) {
                        ForEach(HapticIntensity.allCases) { intensity in
                            Text(intensity.displayName).tag(intensity)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 180)
                }
                // Greyed out rather than hidden while the switch is off:
                // the row keeps its place, and turning feedback back on
                // finds the chosen strength still there.
                .disabled(!settings.hapticFeedbackEnabled)
                .onChange(of: settings.hapticIntensity) { _ in Haptics.previewIntensity() }
                .accessibilityIdentifier("hapticIntensity")
            }
            Section {
                toggle("锁屏歌词", detail: "锁屏与控制中心显示当前歌词，副标题显示歌名与歌手", isOn: $settings.lockScreenLyrics)
                toggle("灵动岛活动", detail: "在灵动岛与锁屏横幅显示当前歌曲，点击回到应用", isOn: $settings.liveActivityLyrics)
                HStack {
                    Text("灵动岛活动状态")
                    Spacer()
                    Text(verbatim: liveActivity.statusText)
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
                toggle("歌词页面自动全屏", detail: "歌词界面 3 秒无操作后自动收起控制按钮", isOn: $settings.lyricsAutoFullscreen)
            } header: {
                Text("歌词")
            }
            Section {
                toggle("YadaFlow 音乐卡片", detail: "把当前歌曲、封面与歌词推送到 YadaFlow 骑行表盘的音乐卡片", isOn: $settings.yadaFlowPushEnabled)
            } header: {
                Text("车载仪表")
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    toggle("动态封面", detail: "用歌名、歌手与专辑名在 Apple Music 网页匹配动态封面，在播放页大封面中全屏显示", isOn: $settings.motionCoverEnabled)
                } header: {
                    Text("实验性功能")
                } footer: {
                    Text("每张专辑的视频约 10 MB，仅下载一次，低数据模式下不下载。匹配不到时显示静态封面。")
                }
            }
        }
        .settingsPageTitle("通用")
        #endif
    }

    private var themePicker: some View {
        Picker("主题", selection: $settings.appearance) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName).tag(appearance)
            }
        }
    }

    #if os(iOS)
    private func toggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(title)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
    #endif
}

private struct AudioAndCacheSettingsPage: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        SettingsPageForm {
            SettingsPageHeader("音质与缓存")

            PlaybackSourceModeSection()

            Section {
                Picker("Wi-Fi 播放音质", selection: $settings.wifiPlaybackQuality) {
                    ForEach(PlaybackQualityLevel.allCases) { level in
                        Text(level.title).tag(level)
                    }
                }
                Picker("移动网络播放音质", selection: $settings.cellularPlaybackQuality) {
                    ForEach(PlaybackQualityLevel.allCases) { level in
                        Text(level.title).tag(level)
                    }
                }
                Toggle(isOn: $settings.preferSpatialAudio) {
                    Label("优先全景声", systemImage: "headphones")
                }
                .accessibilityIdentifier("preferSpatialAudio")
                Toggle(isOn: $settings.loudnessNormalization) {
                    Label("响度标准化", systemImage: "speaker.wave.2")
                }
                .accessibilityIdentifier("loudnessNormalization")
            } header: {
                Text("播放音质")
            } footer: {
                Text("按当前网络环境自动选择期望音质；音源达不到期望音质时，自动选用可播放的最高音质。")
            }

            #if os(iOS)
            Section {
                Picker("Wi-Fi 预缓存", selection: $settings.wifiPrefetchCount) {
                    ForEach(SettingsManager.prefetchCountChoices, id: \.self) { count in
                        Text(count == 0 ? "关闭" : "\(count) 首").tag(count)
                    }
                }
                .disabled(!settings.enableAudioCache)
                Picker("移动网络预缓存", selection: $settings.cellularPrefetchCount) {
                    ForEach(SettingsManager.prefetchCountChoices, id: \.self) { count in
                        Text(count == 0 ? "关闭" : "\(count) 首").tag(count)
                    }
                }
                .disabled(!settings.enableAudioCache)
            } header: {
                Text("自动预缓存")
            } footer: {
                Text("播放时按队列顺序提前缓存接下来的歌曲；关闭音频缓存或低电量模式下不触发。")
            }
            #endif
        }
        .navigationTitle("音质与缓存")
    }
}

private struct AutoMixSettingsPage: View {
    var body: some View {
        SettingsPageForm { AutoMixSettingsSection() }
            .settingsPageTitle("AutoMix")
    }
}

private struct CustomSourcesSettingsPage: View {
    @StateObject private var presentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        // Alerts hang off the container, not the Form, so they survive List updates.
        VStack(spacing: 0) {
            SettingsPageForm { CustomSourcesSection(presentation: presentation) }
                .filePickerHost(fileImporter)
        }
        .modifier(CustomSourcesPresenter(presentation: presentation))
        .settingsPageTitle("自定义源管理")
    }
}

private struct StorageSettingsPage: View {
    @StateObject private var model = StorageSpaceModel()
    @State private var pendingDeletion: StorageItem?
    @State private var automaticLimitMB: Int?
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        SettingsPageForm {
            // On iPhone the sheet's openDestination closes settings first.
            StorageSpaceSections(model: model, pendingDeletion: $pendingDeletion,
                                 automaticLimitMB: automaticLimitMB) {
                openDestination(.downloaded)
            }
        }
        .storageSpaceHost(model: model, pendingDeletion: $pendingDeletion, automaticLimitMB: $automaticLimitMB)
        .settingsPageTitle("存储空间")
    }
}

private struct SyncSettingsPage: View {
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        SettingsPageForm { SyncSettingsSection() }
            .filePickerHost(fileImporter)
            .settingsPageTitle("iCloud 同步")
    }
}

private struct AboutSettingsPage: View {
    @State private var showsDisclaimer = false

    var body: some View {
        SettingsPageForm { AboutSections(showsDisclaimer: $showsDisclaimer) }
            .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
            .settingsPageTitle("关于")
    }
}
