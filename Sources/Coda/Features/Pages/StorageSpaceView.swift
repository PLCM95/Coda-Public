import SwiftUI

/// The content of Settings › 存储空间. Dialogs and lifecycle work are
/// hosted on the Form by `storageSpaceHost`, since iOS dismisses Section-hosted
/// presentations when the List re-renders.
@MainActor
struct StorageSpaceSections: View {
    @ObservedObject var model: StorageSpaceModel
    @Binding var pendingDeletion: StorageItem?
    var automaticLimitMB: Int?
    let onManageDownloads: () -> Void
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Group {
            Section {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    if let capacity = model.snapshot?.device {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(deviceName).font(Theme.Typography.cardTitle)
                                Spacer()
                                capacityText(capacity)
                            }
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                Text(deviceName).font(Theme.Typography.cardTitle)
                                capacityText(capacity)
                            }
                        }
                        StorageCapacityBar(capacity: capacity, appBytes: model.snapshot?.appBytes ?? 0)
                    } else if model.isLoading {
                        HStack { ProgressView(); Text("正在计算存储空间…").foregroundStyle(.secondary) }
                    } else {
                        Text("暂时无法读取设备容量").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, Theme.Spacing.tight)

                LabeledContent {
                    Text(model.snapshot.map { format($0.appBytes) } ?? "—")
                        .font(Theme.Typography.body.weight(.semibold)).monospacedDigit()
                } label: {
                    Label(model.snapshot?.partial == true ? String(localized: "已统计的 Coda 占用") : String(localized: "Coda 占用"),
                          systemImage: "internaldrive")
                }

                Button(action: onManageDownloads) {
                    HStack {
                        Label("已下载", systemImage: "arrow.down.circle")
                        Spacer()
                        Text(downloadsTotal).foregroundStyle(.secondary).monospacedDigit()
                        DisclosureChevron()
                    }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("storageManageDownloads")

                Picker(selection: $settings.downloadQuality) {
                    ForEach(DownloadQuality.allCases) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                } label: {
                    Label("下载音质", systemImage: "waveform")
                }
                .accessibilityIdentifier("storageDownloadQuality")

                cacheRow

                itemRow(.appData(.analysis))

                itemRow(.appData(.diagnostics))

                DisclosureGroup {
                    ForEach(otherItems, id: \.self) { item in
                        itemRow(item)
                    }
                    // Diagnostics for the 设置与其他 bucket: its largest
                    // files, merged into this group rather than new rows.
                    if let top = model.snapshot?.otherTopFiles, !top.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                            Text("设置与其他中最大的文件")
                                .font(Theme.Typography.caption).foregroundStyle(.secondary)
                            ForEach(Array(top.enumerated()), id: \.offset) { _, file in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(file.name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(format(file.bytes)).monospacedDigit()
                                }
                                .font(Theme.Typography.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, Theme.Spacing.micro)
                    }
                } label: {
                    groupLabel(title: String(localized: "其他"), icon: "folder",
                               detail: String(localized: "听歌日志、插件与音源、账号与应用本体等，仅显示占用。"),
                               total: otherItems.reduce(Int64(0)) { $0 + (bytes($1) ?? 0) })
                }

                Toggle(isOn: $settings.enableAudioCache) {
                    Label("歌曲缓存", systemImage: "slider.horizontal.3")
                }
                if settings.enableAudioCache {
                    Picker(selection: cacheLimitSelection) {
                        if let automaticLimitMB {
                            Text("自动（\(format(Int64(automaticLimitMB) * 1_000_000))）").tag(0)
                        } else {
                            Text("自动").tag(0)
                        }
                        ForEach(manualCacheLimitsMB, id: \.self) { megabytes in
                            Text(format(Int64(megabytes) * 1_000_000)).tag(megabytes)
                        }
                    } label: {
                        Label("上限", systemImage: "arrow.up.to.line")
                    }
                }

                if let message = model.message ?? (model.snapshot?.partial == true ? String(localized: "部分存储信息不可用") : nil) {
                    Text(message).font(Theme.Typography.caption).foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently)
                }
            } header: {
                SettingsPageHeader("存储空间")
            } footer: {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("可删除的项目会在需要时重新获取或生成；最近 10 分钟内写入的歌曲与临时文件会暂时保留。账号资料在退出登录后删除，下载索引随已下载歌曲一同删除。")
                }
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }


    /// Everything safe to delete and rebuild, merged into one 缓存 row
    /// with a single global clear. Audio analysis and diagnostics stay
    /// their own rows at the user's request.
    private var cacheItems: [StorageItem] {
        [.cache(.musicCache), .cache(.imageCache)]
            + AppDataKind.visible.filter { $0.isDeletable && $0 != .diagnostics && $0 != .analysis }.map { .appData($0) }
    }
    private var cacheTotal: Int64 { cacheItems.reduce(Int64(0)) { $0 + (bytes($1) ?? 0) } }
    private var cacheRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.control) {
            Label {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("缓存")
                        Spacer()
                        Text(model.snapshot == nil ? "—" : format(cacheTotal)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text("歌曲、图片、歌词、歌单快照与各类临时数据，删除后会在需要时重新获取。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "archivebox")
            }
            if model.isClearingAllCache {
                ProgressView().controlSize(.small)
            } else {
                Button("删除", role: .destructive) { pendingDeletion = .allCache }
                    .buttonStyle(.borderless)
                    .disabled(busy || cacheTotal == 0)
                    .accessibilityLabel(Text("删除全部缓存"))
            }
        }
        .accessibilityElement(children: .contain)
    }
    /// Display-only data, grouped under 其他; never gets a clear button.
    private var otherItems: [StorageItem] {
        AppDataKind.visible.filter { !$0.isDeletable }.map { .appData($0) }
    }
    private func groupLabel(title: String, icon: String, detail: String, total: Int64) -> some View {
        Label {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                    Spacer()
                    Text(model.snapshot == nil ? "—" : format(total)).monospacedDigit().foregroundStyle(.secondary)
                }
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: icon)
        }
    }
    private var busy: Bool { model.isLoading || model.isClearing }
    /// Tag 0 is the automatic limit; the rest are megabytes.
    private var cacheLimitSelection: Binding<Int> {
        Binding(get: { settings.audioCacheAutomatic ? 0 : settings.audioCacheSizeMB },
                set: { value in
                    if value == 0 { settings.audioCacheAutomatic = true }
                    else { settings.audioCacheAutomatic = false; settings.audioCacheSizeMB = value }
                })
    }
    private var manualCacheLimitsMB: [Int] {
        var sizes = [500, 1_000, 2_000, 5_000, 10_000]
        // A size chosen on the old slider stays selectable until it is changed.
        if !settings.audioCacheAutomatic, !sizes.contains(settings.audioCacheSizeMB) {
            sizes.append(settings.audioCacheSizeMB)
            sizes.sort()
        }
        return sizes
    }
    private var deviceName: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
    private var downloadsTotal: String {
        guard let snapshot = model.snapshot, !snapshot.unavailableCategories.contains(.downloads) else { return "—" }
        return format(snapshot[.downloads])
    }
    private func size(_ category: StorageCategory) -> String {
        guard let snapshot = model.snapshot, !snapshot.unavailableCategories.contains(category) else { return "—" }
        return format(snapshot[category])
    }
    private func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private func capacityText(_ capacity: DeviceStorageCapacity) -> some View {
        Text("已用 \(format(capacity.used))，共 \(format(capacity.total))")
            .font(Theme.Typography.secondary).foregroundStyle(.secondary).monospacedDigit()
    }
    private func bytes(_ item: StorageItem) -> Int64? {
        guard let snapshot = model.snapshot else { return nil }
        switch item {
        case .allCache:
            return cacheTotal
        case .cache(let category):
            return snapshot.unavailableCategories.contains(category) ? nil : snapshot[category]
        case .appData(let kind):
            return snapshot.unavailableCategories.contains(.appData) ? nil : snapshot.appData[kind] ?? 0
        }
    }
    private func isClearing(_ item: StorageItem) -> Bool {
        switch item {
        case .allCache: model.isClearingAllCache
        case .cache(let category): model.clearingCategory == category
        case .appData(let kind): model.clearingAppData == kind
        }
    }
    private func itemRow(_ item: StorageItem) -> some View {
        let size = bytes(item)
        return HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.control) {
            // The detail sits in the label title so it aligns under the title, not the icon.
            Label {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.title)
                        Spacer()
                        Text(size.map(format) ?? "—").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text(item.detail)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: item.icon)
            }
            if item.isDeletable {
                if isClearing(item) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("删除", role: .destructive) { pendingDeletion = item }
                        .buttonStyle(.borderless)
                        .disabled(busy || (size ?? 0) == 0)
                        .accessibilityLabel(Text("删除\(item.title)"))
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Hosts the storage deletion dialog and refresh work on the enclosing Form.
@MainActor
private struct StorageSpaceHost: ViewModifier {
    @ObservedObject var model: StorageSpaceModel
    @Binding var pendingDeletion: StorageItem?
    @Binding var automaticLimitMB: Int?
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .confirmationDialog(pendingDeletion.map { String(localized: "删除\($0.title)？") } ?? "",
                                isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                                titleVisibility: .visible, presenting: pendingDeletion) { item in
                Button("删除", role: .destructive) { Task { if item == .allCache { await model.clearAllCache() } else { await model.clear(item) } } }
                Button("取消", role: .cancel) {}
            } message: { item in
                Text(item.detail)
            }
            .task(id: scenePhase) {
                if scenePhase == .active, !model.isClearing {
                    await model.reload()
                }
            }
            .task(id: [settings.enableAudioCache ? (settings.audioCacheAutomatic ? -1 : settings.audioCacheSizeMB) : 0]) {
                guard settings.enableAudioCache else { await DownloadManager.shared.refreshCachedTracks(); return }
                let limit = await settings.effectiveAudioCacheSizeMB(refresh: true)
                automaticLimitMB = settings.audioCacheAutomatic ? limit : nil
                try? await AudioCache.shared.enforce(maximumSizeMB: limit)
                await DownloadManager.shared.refreshCachedTracks()
                await model.reload()
            }
    }
}

extension View {
    func storageSpaceHost(model: StorageSpaceModel, pendingDeletion: Binding<StorageItem?>,
                          automaticLimitMB: Binding<Int?>) -> some View {
        modifier(StorageSpaceHost(model: model, pendingDeletion: pendingDeletion, automaticLimitMB: automaticLimitMB))
    }
}

extension StorageItem {
    var title: String {
        switch self {
        case .allCache: String(localized: "全部缓存")
        case .cache(.imageCache): String(localized: "图片与歌词缓存")
        case .cache: String(localized: "歌曲缓存")
        case .appData(let kind): kind.title
        }
    }

    var detail: String {
        switch self {
        case .allCache: String(localized: "歌曲、图片、歌词、歌单快照、临时与网络缓存及更新安装包一并删除，联网时重新获取。音频分析与诊断记录不在此列。")
        case .cache(.imageCache): String(localized: "浏览时加载的封面、动态封面、图片与缓存歌曲的歌词。删除后保留已下载歌曲的封面与歌词，联网时重新获取。")
        case .cache: String(localized: "暂存最近播放的歌曲，包括汽水音乐解密后的音频，不含已下载音乐。")
        case .appData(let kind): kind.detail
        }
    }

    var icon: String {
        switch self {
        case .allCache: "archivebox"
        case .cache(.imageCache): "photo.on.rectangle"
        case .cache: "music.note"
        case .appData(let kind): kind.icon
        }
    }
}

extension AppDataKind {
    var title: String {
        switch self {
        case .library: String(localized: "歌单与曲库快照")
        case .networkCache: String(localized: "临时与网络缓存")
        case .analysis: String(localized: "音频分析")
        case .models: String(localized: "人声分离模型")
        case .diagnostics: String(localized: "诊断记录")
        case .offlineIndex: String(localized: "下载索引")
        case .listeningLog: String(localized: "听歌日志与历史")
        case .plugins: String(localized: "插件与自定义源")
        case .account: String(localized: "账号资料")
        case .application: String(localized: "应用本体")
        case .updatePackages: String(localized: "更新安装包")
        case .other: String(localized: "设置与其他")
        }
    }

    var detail: String {
        switch self {
        case .library: String(localized: "已打开歌单与平台曲库目录的本地副本，用于加快加载和离线浏览。删除后联网时重新获取。")
        case .networkCache: String(localized: "接口响应、歌词索引、网页缓存（不含登录数据）与未完成下载的临时文件。删除后部分页面首次加载会稍慢，歌词索引会重新下载；最近 10 分钟的临时文件会保留。")
        case .analysis: String(localized: "自动混音为播放过的歌曲计算的节拍与响度分析。删除后在需要时重新分析。")
        case .models: String(localized: "已停用的增强过渡曾下载的模型文件，可放心删除。")
        case .diagnostics: String(localized: "播放过渡采样、调试记录与登录诊断，仅用于排查问题。")
        case .offlineIndex: String(localized: "已下载歌曲的索引，删除下载时一并移除。")
        case .listeningLog: String(localized: "本地排行与听歌报告的数据来源，以及最近播放与最近收藏记录，仅显示占用，不可在此删除。")
        case .plugins: String(localized: "已安装的插件、插件数据与自定义音源，仅显示占用，在对应管理页移除。")
        case .account: String(localized: "登录凭据、账号信息与设备标识，退出登录后删除。")
        case .application: String(localized: "Coda 程序本身，卸载应用后释放。")
        case .updatePackages: String(localized: "下载到「文件」中的更新 IPA。删除不影响已安装的 Coda，需要时可重新下载。")
        case .other: String(localized: "偏好设置、播放队列、订阅记录与系统生成的启动快照等未归类文件，仅显示占用；最大的文件列在下方。")
        }
    }

    var icon: String {
        switch self {
        case .library: "music.note.list"
        case .networkCache: "network"
        case .analysis: "waveform"
        case .models: "cpu"
        case .diagnostics: "stethoscope"
        case .offlineIndex: "list.bullet.rectangle"
        case .listeningLog: "chart.bar"
        case .plugins: "puzzlepiece.extension"
        case .account: "person.crop.circle"
        case .application: "app"
        case .updatePackages: "shippingbox"
        case .other: "gearshape"
        }
    }
}
