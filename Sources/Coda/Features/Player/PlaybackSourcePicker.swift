import SwiftUI

/// Custom playback source picker: opened from the audio quality capsule popover
/// when the user wants to manually switch the current track to a third-party
/// source (or back to the official platform stream).
struct PlaybackSourcePicker: View {
    let track: Track
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    @StateObject private var search: DownloadSourceSearch
    @State private var expandedSourceIDs: Set<String> = []
    @State private var officialAvailability: OfficialAvailability = .checking
    @Environment(\.dismiss) private var dismiss

    private enum OfficialAvailability: Equatable {
        case checking
        case available(AudioQuality)
        case unavailable(String)
    }

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track, firstFoundOnly: false))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).lineLimit(2)
                        Text(currentDescription).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .padding(.vertical, 2)
                    if player.currentExternalSourceID != nil {
                        switchToOfficialRow
                    }
                }
                if customSources.hasEnabledSources {
                    CustomSourceSections(
                        search: search,
                        expandedSourceIDs: $expandedSourceIDs,
                        bestPin: search.isSearching ? nil : search.bestPin,
                        currentPin: currentPin
                    ) { pin, _ in
                        choose(.custom(pin))
                    }
                } else {
                    Section {
                        Text("尚未启用任何第三方音源，请先在设置中导入并启用。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .pageFormRows()
            .pageFormStyle()
            .navigationTitle("第三方音源")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                if customSources.hasEnabledSources {
                    ToolbarItem(placement: .primaryAction) {
                        Button { search.start() } label: { Label("一键查询", systemImage: "arrow.clockwise") }
                            .disabled(search.isSearching)
                            .help("查询全部第三方音源")
                    }
                }
            }
            .disabled(player.isSwitchingAudioQuality)
            .overlay {
                if player.isSwitchingAudioQuality {
                    ProgressView("正在切换音源…")
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 640)
        #endif
        .task {
            if customSources.hasEnabledSources {
                search.prepare()
            }
            if player.currentExternalSourceID != nil {
                await checkOfficialAvailability()
            }
        }
        .onDisappear { search.cancel() }
        .onChange(of: player.currentTrack?.id) { id in
            if id != track.id { dismiss() }
        }
    }

    // MARK: - Official availability

    @ViewBuilder
    private var switchToOfficialRow: some View {
        switch officialAvailability {
        case .checking:
            SourceOptionLabel(
                title: String(localized: "切回官方音源"),
                detail: String(localized: "正在检查\(track.provider.name)官方音源…"),
                isLoading: true,
                isAvailable: false
            )
        case .available(let quality):
            Button {
                choose(.official(quality))
            } label: {
                SourceOptionLabel(
                    title: String(localized: "切回官方音源"),
                    detail: String(localized: "\(track.provider.name) · \(AudioQualityOption.unifiedTitle(quality: quality))"),
                    isAvailable: true
                )
            }
            .buttonStyle(.plain)
        case .unavailable(let reason):
            SourceOptionLabel(
                title: String(localized: "切回官方音源"),
                detail: String(localized: "\(track.provider.name)不可用：\(reason)"),
                isAvailable: false
            )
        }
    }

    private func checkOfficialAvailability() async {
        officialAvailability = .checking
        let answer = await PlaybackSourceResolver.official(track)
        guard !Task.isCancelled else { return }
        if let error = answer.error {
            officialAvailability = .unavailable(PlaybackFailure.describe(error))
            return
        }
        if answer.data?.freeTrialInfo != nil {
            officialAvailability = .unavailable(String(localized: "仅提供试听片段"))
            return
        }
        guard let rawURL = answer.data?.url, track.playbackURL(rawURL) != nil else {
            if let reason = track.playability(
                privilege: nil,
                isLoggedIn: AccountStore.shared.isLoggedIn,
                vipType: AccountStore.shared.vipType
            ).reason {
                officialAvailability = .unavailable(reason)
            } else if track.platformSong == nil {
                officialAvailability = .unavailable(NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0))
            } else {
                officialAvailability = .unavailable(String(localized: "没有返回播放地址"))
            }
            return
        }
        let quality = answer.data?.level.flatMap(AudioQuality.init(rawValue:)) ?? settings.preferredPlaybackQuality
        officialAvailability = .available(quality)
    }

    // MARK: - Current

    private var isCurrentTrack: Bool { player.currentTrack?.id == track.id }

    private var currentPin: CustomSourcePin? {
        guard isCurrentTrack, player.currentExternalSourceID == .custom,
              let pinned = player.pinnedSource, pinned.trackID == track.id else { return nil }
        return pinned.pin
    }

    private var servedQuality: AudioQuality? {
        if let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) { return served }
        if case .quality(let level)? = player.audioQualityBadgeState { return AudioQuality(rawValue: level) }
        return nil
    }

    private var currentDescription: String {
        guard isCurrentTrack else { return "" }
        let quality = servedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        if player.playsDownloadedCopy { return String(localized: "当前：已下载的文件 · \(quality)") }
        if let pin = currentPin {
            return String(localized: "当前：\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(quality)")
        }
        if let name = player.externalSource, !name.isEmpty {
            return String(localized: "当前：\(name) · \(quality)")
        }
        if let source = player.currentExternalSourceID {
            return String(localized: "当前：\(source.displayName) · \(quality)")
        }
        return String(localized: "当前：官方音源 · \(quality)")
    }

    // MARK: - Actions

    private func choose(_ choice: PlaybackSourceChoice) {
        guard isCurrentTrack else { return }
        Task { await player.switchSource(to: choice) }
    }
}
