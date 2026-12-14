import SwiftUI

/// A song waiting for the user to pick where its download comes from.
struct DownloadSourceRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// The sheet a single-song download opens: cached copies (if any), official
/// platform tiers, and collapsible on-demand custom sources.
struct DownloadSourcePicker: View {
    let track: Track
    @StateObject private var search: DownloadSourceSearch
    @ObservedObject private var customSources = CustomSourceStore.shared
    @ObservedObject private var downloadState: TrackDownloadState
    @State private var cachedAudios: [CachedAudioInfo] = []
    @State private var official: [AudioQualityOption] = []
    @State private var officialState = OfficialState.loading
    @State private var expandedSourceIDs: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    private enum OfficialState: Equatable { case loading, loaded, failed(String) }

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track, firstFoundOnly: false))
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var downloadedQualities: Set<AudioQuality> {
        Set(downloadState.downloadedAssets.compactMap { AudioQuality(rawValue: $0.quality) })
    }

    var body: some View {
        let hasSources = customSources.hasEnabledSources
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).lineLimit(2)
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
                if !cachedAudios.isEmpty {
                    Section {
                        ForEach(cachedAudios, id: \.fileURL) { cached in
                            let alreadyDownloaded = downloadedQualities.contains(cached.quality)
                            Button { saveCached(cached) } label: {
                                QualityOptionRow(
                                    quality: cached.quality,
                                    sizeText: ByteCountFormatter.string(fromByteCount: cached.byteCount, countStyle: .file),
                                    formatText: cached.format.rawValue.uppercased(),
                                    filledBadge: true,
                                    isAvailable: true,
                                    isCurrent: alreadyDownloaded,
                                    badgeText: alreadyDownloaded ? String(localized: "已下载") : nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("已缓存")
                    } footer: {
                        Text("直接保存已缓存的音频文件到本地，无需重新下载或消耗流量。")
                    }
                }
                officialSection
                if hasSources {
                    CustomSourceSections(
                        search: search,
                        expandedSourceIDs: $expandedSourceIDs,
                        bestPin: search.isSearching ? nil : search.bestPin
                    ) { pin, found in
                        download(pin: pin, quality: found.quality)
                    }
                }
            }
            .pageFormRows()
            .pageFormStyle()
            .navigationTitle("选择下载音源")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if hasSources {
                    ToolbarItem(placement: .primaryAction) {
                        Button { search.start() } label: {
                            Label("一键查询", systemImage: "arrow.clockwise")
                        }
                        .disabled(search.isSearching)
                        .help("查询全部第三方音源")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 640)
        #endif
        .task {
            cachedAudios = await DownloadManager.shared.cachedAudioInfos(for: track)
            if hasSources {
                search.prepare()
            }
            await loadOfficial()
        }
        .onDisappear { search.cancel() }
    }

    @ViewBuilder
    private var officialSection: some View {
        Section {
            switch officialState {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取官方音质…").foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Text(reason).font(.callout).foregroundStyle(.secondary)
            case .loaded:
                if official.isEmpty {
                    Text("官方音源暂无可下载音质").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(official) { option in
                    let alreadyDownloaded = downloadedQualities.contains(option.quality)
                    Button {
                        download(quality: option.quality, preferOfficial: true)
                    } label: {
                        QualityOptionRow(
                            quality: option.quality,
                            sizeText: option.fileSizeText(duration: track.duration),
                            filledBadge: alreadyDownloaded,
                            isAvailable: true,
                            isCurrent: alreadyDownloaded,
                            badgeText: alreadyDownloaded ? String(localized: "已下载") : nil
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("官方音源 · \(track.provider.name)")
        }
    }

    private func loadOfficial() async {
        officialState = .loading
        official = []
        guard DownloadManager.shared.network.connected else {
            officialState = .failed(String(localized: "没有网络连接"))
            return
        }
        let answer = await PlaybackSourceResolver.official(track)
        guard !Task.isCancelled else { return }
        if let error = answer.error {
            officialState = .failed(PlaybackFailure.describe(error))
            return
        }
        if answer.data?.freeTrialInfo != nil {
            officialState = .failed(String(localized: "仅提供试听片段"))
            return
        }
        guard let rawURL = answer.data?.url, track.playbackURL(rawURL) != nil else {
            if let reason = track.playability(
                privilege: nil,
                isLoggedIn: AccountStore.shared.isLoggedIn,
                vipType: AccountStore.shared.vipType
            ).reason {
                officialState = .failed(reason)
            } else if track.platformSong == nil {
                officialState = .failed(NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0))
            } else {
                officialState = .failed(String(localized: "没有返回可下载地址"))
            }
            return
        }
        do {
            let options = AudioQualityOption.unified(try await MusicLibrary.songAudioQualityOptions(id: track.id))
            guard !Task.isCancelled else { return }
            official = options
            officialState = .loaded
        } catch {
            guard !Task.isCancelled else { return }
            officialState = .failed(PlaybackFailure.describe(error))
        }
    }

    private var subtitle: String {
        [track.artistNames, track.album.name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func saveCached(_ cached: CachedAudioInfo) {
        let track = track
        dismiss()
        Task { await DownloadManager.shared.saveCachedToDownloads(track: track, quality: cached.quality) }
    }

    private func download(pin: CustomSourcePin? = nil, quality: AudioQuality, preferOfficial: Bool = false) {
        let track = track
        dismiss()
        MeteredDownloadCenter.shared.confirmNetwork(bulk: false, count: 1, network: DownloadManager.shared.network) { metered in
            Task {
                await DownloadManager.shared.enqueue(
                    track: track,
                    quality: quality.rawValue,
                    allowsMetered: metered,
                    pin: pin,
                    preferOfficial: preferOfficial
                )
            }
        }
    }
}

/// Collapsible custom sources: each script stays collapsed with zero network
/// traffic until expanded (or queried all at once). Available tiers sort first.
struct CustomSourceSections: View {
    @ObservedObject var search: DownloadSourceSearch
    @Binding var expandedSourceIDs: Set<String>
    var bestPin: CustomSourcePin?
    var currentPin: CustomSourcePin?
    let action: (CustomSourcePin, DownloadCandidateResult.Found) -> Void

    var body: some View {
        if !search.sources.isEmpty {
            Section {
                ForEach(search.sources) { source in
                    DisclosureGroup(isExpanded: expansionBinding(for: source.id)) {
                        if !source.hasStarted {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在准备查询…").foregroundStyle(.secondary)
                            }
                        } else if let failure = source.failure {
                            Text(failure).font(.callout).foregroundStyle(.secondary)
                        } else if source.platforms.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在加载音源").foregroundStyle(.secondary)
                            }
                        } else {
                            let entries = source.sortedEntries
                            ForEach(entries, id: \.row.id) { entry in
                                candidateRow(entry.row, platform: entry.platform)
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(source.name)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            sourceStatusView(source)
                        }
                        .contentShape(Rectangle())
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    Text("第三方音源")
                    Button {
                        search.start()
                    } label: {
                        HStack(spacing: 4) {
                            if search.isSearching {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption2.weight(.semibold))
                            }
                            Text(search.isSearching ? "查询中…" : "一键查询")
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.14), in: Capsule())
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(search.isSearching)
                    .textCase(nil)
                    Spacer(minLength: 0)
                }
            } footer: {
                Text("默认折叠不发起请求，可一键查询全部音源或展开单个音源，有效音质自动排在最前。")
            }
        }
    }

    private func expansionBinding(for sourceID: String) -> Binding<Bool> {
        Binding(
            get: { expandedSourceIDs.contains(sourceID) },
            set: { isExpanded in
                if isExpanded {
                    expandedSourceIDs.insert(sourceID)
                    search.startSource(id: sourceID)
                } else {
                    expandedSourceIDs.remove(sourceID)
                }
            }
        )
    }

    @ViewBuilder
    private func sourceStatusView(_ source: DownloadSourceSearch.Source) -> some View {
        if source.isLoading {
            ProgressView().controlSize(.small)
        } else if !source.hasStarted {
            Text("点击查询")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if source.failure != nil {
            Text("查询失败")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if source.foundCount > 0 {
            Text("\(source.foundCount) 个可用")
                .font(.caption)
                .foregroundStyle(Theme.accent)
        } else {
            Text("暂无可用")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func candidateRow(_ row: DownloadSourceSearch.Row, platform: DownloadSourceSearch.Platform) -> some View {
        let requested = CustomSourcePin.quality(token: row.pin.token)
        let found: DownloadCandidateResult.Found? = if case .found(let value)? = row.result { value } else { nil }
        let displayQuality = found?.quality ?? requested
        let sizeText = found?.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let formatText = found?.format?.rawValue.uppercased()
        let subtitle: String? = switch row.result {
        case nil:
            String(localized: "\(platform.name) · 正在查询…")
        case .failed(let reason):
            "\(platform.name) · \(reason)"
        case .found:
            platform.name
        }
        return Button { if let found { action(row.pin, found) } } label: {
            QualityOptionRow(
                quality: displayQuality,
                sizeText: sizeText,
                formatText: formatText,
                subtitle: subtitle,
                filledBadge: false,
                isLoading: row.result == nil,
                isAvailable: found != nil,
                isBest: row.pin == bestPin,
                isCurrent: row.pin == currentPin
            )
        }
        .buttonStyle(.plain)
        .disabled(found == nil)
    }
}

/// Download quality row styled with a capsule quality badge, file size, and format.
struct QualityOptionRow: View {
    let quality: AudioQuality
    var sizeText: String? = nil
    var formatText: String? = nil
    var subtitle: String? = nil
    var filledBadge = false
    var isLoading = false
    var isAvailable = true
    var isBest = false
    var isCurrent = false
    var badgeText: String? = nil

    @Environment(\.colorScheme) private var colorScheme

    private var qualityLabel: String {
        AudioQualityOption(quality: quality, title: "").badgeText
    }

    private var badgeForeground: Color {
        if filledBadge {
            return colorScheme == .dark ? Color.black.opacity(0.88) : Color.white
        }
        return isAvailable || isLoading ? .primary : .secondary
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(qualityLabel)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(badgeForeground)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .frame(minWidth: 58)
                .background {
                    if filledBadge {
                        Capsule().fill(Color.primary)
                    }
                }
                .overlay {
                    if !filledBadge {
                        Capsule().strokeBorder(
                            Color.primary.opacity(isAvailable || isLoading ? 0.32 : 0.16),
                            lineWidth: 1
                        )
                    }
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let sizeText, !sizeText.isEmpty {
                        Text(sizeText)
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(isAvailable ? .primary : .secondary)
                    }
                    if let formatText, !formatText.isEmpty {
                        Text(formatText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if let badgeText {
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    } else if isBest {
                        Text("最佳")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// A source row: title, a detail line, and its state on the trailing edge.
struct SourceOptionLabel: View {
    let title: String
    let detail: String
    var isLoading = false
    var isAvailable = true
    var isBest = false
    var isCurrent = false
    var badgeText: String? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(isAvailable || isLoading ? .primary : .secondary)
                    if let badgeText {
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    } else if isBest {
                        Text("最佳")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
