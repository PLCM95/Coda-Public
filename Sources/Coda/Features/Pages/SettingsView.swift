import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @Environment(\.openDestination) private var openDestination
    @StateObject private var storageModel = StorageSpaceModel()
    @State private var pendingStorageDeletion: StorageItem?
    @State private var automaticCacheLimitMB: Int?
    @State private var showsDisclaimer = false
    @StateObject private var customSourcesPresentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()
    #if os(iOS)
    /// Edit mode for the whole Form; only the custom-source section turns it on, to reorder.
    @State private var editMode: EditMode = .inactive
    #endif

    /// iPhone presents settings in a sheet with its own stack; Mac and iPad
    /// show them in the main content column and push shared destinations.
    private enum SettingsPage: Hashable {
        case licenses
    }

    private var usesMainColumn: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        true
        #endif
    }

    var body: some View {
        // Login and custom-source sheets hang off this plain container, not the Form:
        // a sheet on the Form is rebuilt when iOS snapshots the app on the way to
        // the background, which reset a QR login the user was scanning elsewhere.
        VStack(spacing: 0) {
            settingsForm
                .accessibilityIdentifier("settingsForm")
        }
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
        .modifier(CustomSourcesPresenter(presentation: customSourcesPresentation))
    }

    private var settingsForm: some View {
        Form {
            Group {
                MusicAccountsSection(presentation: accountsPresentation)
                #if os(macOS)

                AutoMixSettingsSection()
                #endif

                CustomSourcesSection(presentation: customSourcesPresentation)

                Section("播放音质") {
                    Picker("Wi-Fi 播放音质", selection: $settings.wifiAudioQuality) {
                        ForEach(AudioQuality.allCases, id: \.self) { quality in
                            Text(AudioQualityOption.unifiedTitle(quality: quality)).tag(quality)
                        }
                    }
                    .disabled(settings.alwaysHighestAudioQuality)
                    Picker("移动网络播放音质", selection: $settings.cellularAudioQuality) {
                        ForEach(AudioQuality.allCases, id: \.self) { quality in
                            Text(AudioQualityOption.unifiedTitle(quality: quality)).tag(quality)
                        }
                    }
                    .disabled(settings.alwaysHighestAudioQuality)
                    Toggle(isOn: $settings.alwaysHighestAudioQuality) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("总是最高音质")
                            Text("开启时忽略网络区分，始终请求最高可用音质")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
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
                    Text("播放时按队列顺序提前缓存接下来的歌曲；关闭音频缓存、开启「总是最高音质」或低电量模式下不触发。")
                }
                #endif

                #if os(iOS)
                Section("杂项") {
                    Picker("主题", selection: $settings.appearance) {
                        ForEach(AppAppearance.allCases) { appearance in
                            Text(appearance.displayName).tag(appearance)
                        }
                    }
                    Toggle(isOn: $settings.preferCurrentPlatformSource) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("优先选择当前平台音源")
                            Text("播放歌曲时优先使用所属平台音源，不按账号顺序自动切换")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("优先选择当前平台音源")
                    .accessibilityHint("播放歌曲时优先使用所属平台音源，不按账号顺序自动切换")
                    Toggle(isOn: $settings.keepNowPlayingAwake) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("播放页常亮")
                            Text("停留在播放页时屏幕不会自动锁定")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("播放页常亮")
                    .accessibilityHint("停留在播放页时屏幕不会自动锁定")
                    Toggle(isOn: $settings.mixWithOtherApps) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("允许与其他应用同时播放")
                            Text("锁屏、控制中心与车载将不显示播放的歌曲")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("允许与其他应用同时播放")
                    .accessibilityHint("锁屏、控制中心与车载将不显示播放的歌曲")
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        Toggle(isOn: $settings.shakeToRotate) {
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                Text("摇一摇切换横竖屏")
                                Text("开启系统竖排方向锁定时也可切换")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("摇一摇切换横竖屏")
                        .accessibilityHint("开启系统竖排方向锁定时也可切换")
                    }
                }
                #endif

                #if os(macOS)
                Section("外观") {
                    Picker("主题", selection: $settings.appearance) {
                        ForEach(AppAppearance.allCases) { appearance in
                            Text(appearance.displayName).tag(appearance)
                        }
                    }
                    Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                    if settings.showDesktopLyrics {
                        Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                    }
                    Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                #endif

                // On iPhone the sheet's openDestination closes settings first.
                StorageSpaceSections(model: storageModel, pendingDeletion: $pendingStorageDeletion,
                                     automaticLimitMB: automaticCacheLimitMB) {
                    openDestination(.downloaded)
                }

                #if os(macOS)
                Section("通用") {
                    Toggle(isOn: $settings.preferCurrentPlatformSource) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text("优先选择当前平台音源")
                            Text("播放歌曲时优先使用所属平台音源，不按账号顺序自动切换")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink(value: Destination.shortcuts) {
                        Label("快捷键", systemImage: "keyboard")
                    }
                    .pageFormNavigationRow()
                }
                #endif

                if account.provider == .netease { SyncSettingsSection() }

                if usesMainColumn {
                    AboutSections(licensesRoute: Destination.openSourceLicenses, showsDisclaimer: $showsDisclaimer)
                } else {
                    AboutSections(licensesRoute: SettingsPage.licenses, showsDisclaimer: $showsDisclaimer)
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        .filePickerHost(fileImporter)
        #if os(iOS)
        // Only while reordering accounts or custom sources: native grips, as in the play queue.
        .environment(\.editMode, $editMode)
        #endif
        // Leaving settings ends any reordering; the edit mode above resets with the page.
        .onDisappear { SettingsReordering.shared.target = nil }
        .storageSpaceHost(model: storageModel, pendingDeletion: $pendingStorageDeletion,
                          automaticLimitMB: $automaticCacheLimitMB)
        .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .licenses:
                OpenSourceLicensesView()
            }
        }
    }

}
