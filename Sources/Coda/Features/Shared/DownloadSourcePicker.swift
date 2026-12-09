import SwiftUI

/// A song waiting for the user to pick where its download comes from.
struct DownloadSourceRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// The sheet a single-song download opens: every enabled custom source,
/// asked on each platform and tier it supports, with what each one serves.
struct DownloadSourcePicker: View {
    let track: Track
    @StateObject private var search: DownloadSourceSearch
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    @State private var cachedAudios: [CachedAudioInfo] = []
    @Environment(\.dismiss) private var dismiss

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track))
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
                            Button { saveCached(cached) } label: {
                                SourceOptionLabel(
                                    title: String(localized: "已缓存 · \(cached.quality.displayName)"),
                                    detail: cachedDetail(cached),
                                    isAvailable: true
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("已缓存")
                    } footer: {
                        Text("直接保存已缓存的音频文件到本地，无需重新下载或消耗流量。")
                    }
                }
                if hasSources {
                    Section {
                        Button { download(quality: settings.preferredDownloadQuality) } label: {
                            LabeledContent("自动选择音源", value: settings.preferredDownloadQuality.displayName)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        DownloadQualityMenu(title: "按指定音质自动选择", showsIcon: false) { download(quality: $0) }
                    } header: {
                        Text("自动")
                    } footer: {
                        Text("按音源列表顺序查找，与直接下载相同。")
                    }
                    CustomSourceSections(search: search, bestPin: search.isSearching ? nil : search.bestPin) { pin, found in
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
                        Button { search.start() } label: { Label("重新查询", systemImage: "arrow.clockwise") }
                            .disabled(search.isSearching)
                            .help("重新查询")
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
                search.start()
            }
        }
        .onDisappear { search.cancel() }
    }

    private var subtitle: String {
        [track.artistNames, track.album.name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func cachedDetail(_ cached: CachedAudioInfo) -> String {
        [
            AudioQualityOption.unifiedTitle(quality: cached.quality, bitrate: cached.bitrate.map(Double.init), estimated: cached.bitrate == nil),
            cached.format.rawValue.uppercased(),
            ByteCountFormatter.string(fromByteCount: cached.byteCount, countStyle: .file)
        ].joined(separator: " · ")
    }

    private func saveCached(_ cached: CachedAudioInfo) {
        let track = track
        dismiss()
        Task { await DownloadManager.shared.saveCachedToDownloads(track: track, quality: cached.quality) }
    }

    private func download(pin: CustomSourcePin? = nil, quality: AudioQuality) {
        let track = track
        dismiss()
        MeteredDownloadCenter.shared.confirmNetwork(bulk: false, count: 1, network: DownloadManager.shared.network) { metered in
            Task { await DownloadManager.shared.enqueue(track: track, quality: quality.rawValue, allowsMetered: metered, pin: pin) }
        }
    }
}

/// One section per enabled custom source, one row per platform and tier.
struct CustomSourceSections: View {
    @ObservedObject var search: DownloadSourceSearch
    var bestPin: CustomSourcePin?
    var currentPin: CustomSourcePin?
    let action: (CustomSourcePin, DownloadCandidateResult.Found) -> Void

    var body: some View {
        ForEach(search.sources) { source in
            Section {
                if let failure = source.failure {
                    Text(failure).font(.callout).foregroundStyle(.secondary)
                } else if source.platforms.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载音源").foregroundStyle(.secondary)
                    }
                }
                ForEach(source.platforms) { platform in
                    ForEach(platform.rows) { row in
                        candidateRow(row, platform: platform)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text(source.name)
                    if source.isLoading, source.failure == nil { ProgressView().controlSize(.mini) }
                }
            }
        }
    }

    private func candidateRow(_ row: DownloadSourceSearch.Row, platform: DownloadSourceSearch.Platform) -> some View {
        let requested = CustomSourcePin.quality(token: row.pin.token)
        let found: DownloadCandidateResult.Found? = if case .found(let value)? = row.result { value } else { nil }
        return Button { if let found { action(row.pin, found) } } label: {
            SourceOptionLabel(title: "\(platform.name) · \(requested.displayName)",
                              detail: Self.detail(row.result, requested: requested),
                              isLoading: row.result == nil, isAvailable: found != nil,
                              isBest: row.pin == bestPin, isCurrent: row.pin == currentPin)
        }
        .buttonStyle(.plain)
        .disabled(found == nil)
    }

    static func detail(_ result: DownloadCandidateResult?, requested: AudioQuality) -> String {
        switch result {
        case nil:
            return String(localized: "正在查询…")
        case .failed(let reason):
            return reason
        case .found(let found):
            var parts = [AudioQualityOption.unifiedTitle(quality: found.quality, bitrate: found.bitrate, estimated: true),
                         found.format.rawValue.uppercased(),
                         ByteCountFormatter.string(fromByteCount: found.byteCount, countStyle: .file),
                         String(format: String(localized: "%.1f 秒"), found.elapsed)]
            if DownloadSourceSearch.rank(found.quality) < DownloadSourceSearch.rank(requested) {
                parts[0] = String(localized: "实际为\(parts[0])")
            }
            return parts.joined(separator: " · ")
        }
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

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(isAvailable || isLoading ? .primary : .secondary)
                    if isBest {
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
