import SwiftUI
import UniformTypeIdentifiers

/// Pickers and alerts for the custom-source section, hosted on the settings
/// Form (iOS dismisses presentations hosted on a Section when the List re-renders).
@MainActor
final class CustomSourcesPresentation: ObservableObject {
    @Published var showsLinkPrompt = false
    @Published var link = ""
    @Published var isImporting = false
    @Published var importError: String? {
        didSet { if let importError { RunLog.error(.source, "音源导入失败：\(importError)") } }
    }
    @Published var pendingDeletion: CustomSource?
    @Published var pendingRename: CustomSource?
    @Published var renameText = ""
    @Published var showsGitHubRepoPrompt = false
    @Published var gitHubRepoInput = ""
    @Published var gitHubError: String? {
        didSet { if let gitHubError { RunLog.error(.source, "GitHub 音源订阅失败：\(gitHubError)") } }
    }

    /// Every file stays pickable (`.item`): scripts arrive with any extension
    /// or type the providing app gave them, and the store checks the content.
    static let scriptContentTypes: [UTType] = [.item, .data, .javaScript, .plainText]

    func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls) where urls.count == 1:
            importFile(urls[0])
        case .success(let urls):
            importFiles(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { importError = error.localizedDescription }
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let files: [(data: Data?, url: URL)] = urls.map { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return (try? Data(contentsOf: url), url)
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            var imported = 0
            var failures: [String] = []
            for file in files {
                do {
                    guard let data = file.data else { throw CocoaError(.fileReadUnknown) }
                    _ = try await CustomSourceStore.shared.importScript(data, fileName: file.url.lastPathComponent)
                    imported += 1
                } catch {
                    failures.append("\(file.url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                ToastCenter.shared.show(String(localized: "已导入 \(imported) 个音源"))
            } else {
                importError = String(localized: "已导入 \(imported) 个音源，\(failures.count) 个失败：") + "\n" + failures.joined(separator: "\n")
            }
        }
    }

    func importFile(_ url: URL) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            run { try await CustomSourceStore.shared.importScript(data, fileName: url.lastPathComponent) }
        } catch {
            importError = error.localizedDescription
        }
    }

    func importLink(_ address: String, origin: String? = nil) {
        run { try await CustomSourceStore.shared.importOnline(address, origin: origin) }
    }

    // MARK: - GitHub subscriptions

    /// Adds the subscription and syncs it right away, so a typo'd repository
    /// shows its error under the new row instead of failing silently later.
    func addGitHubRepo(_ input: String) {
        guard !isImporting, !GitHubSourceSubscriptionStore.shared.isSyncing else {
            ToastCenter.shared.show(String(localized: "正在同步音源，请稍候"))
            return
        }
        do {
            let subscription = try GitHubSourceSubscriptionStore.shared.addSubscription(input: input)
            Task { @MainActor in
                if let summary = await GitHubSourceSubscriptionStore.shared.syncSubscription(id: subscription.id) {
                    ToastCenter.shared.show(String(localized: "已添加 \(subscription.displayTitle)：\(summary.countsText)"))
                }
            }
        } catch {
            gitHubError = error.localizedDescription
        }
    }

    func syncGitHubRepos() {
        guard !isImporting, !GitHubSourceSubscriptionStore.shared.isSyncing else {
            ToastCenter.shared.show(String(localized: "正在同步音源，请稍候"))
            return
        }
        Task { @MainActor in
            if let summary = await GitHubSourceSubscriptionStore.shared.syncAll() {
                ToastCenter.shared.show(summary.toastText)
            }
        }
    }

    func syncGitHubRepo(_ subscription: GitHubRepoSubscription) {
        guard !isImporting, !GitHubSourceSubscriptionStore.shared.isSyncing else {
            ToastCenter.shared.show(String(localized: "正在同步音源，请稍候"))
            return
        }
        Task { @MainActor in
            if let summary = await GitHubSourceSubscriptionStore.shared.syncSubscription(id: subscription.id) {
                ToastCenter.shared.show(String(localized: "\(subscription.displayTitle)：\(summary.countsText)"))
            }
        }
    }

    func removeGitHubRepo(_ subscription: GitHubRepoSubscription) {
        GitHubSourceSubscriptionStore.shared.removeSubscription(id: subscription.id)
        ToastCenter.shared.show(String(localized: "已移除订阅「\(subscription.displayTitle)」，已导入的音源保留"))
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CustomSource) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let source = try await operation()
                if case .failed(let message) = CustomSourceStore.shared.statuses[source.id] {
                    importError = String(localized: "已导入「\(source.name)」，但加载失败：\(message)")
                } else {
                    ToastCenter.shared.show(String(localized: "已导入「\(source.name)」"))
                }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// Settings → 自定义源管理: scripts the user imports in the LX Music custom-source
/// format. Coda ships none. Enabled scripts are listed first, disabled ones
/// after them; the order is kept automatically and cannot be changed by hand.
struct CustomSourcesSection: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @ObservedObject private var gitHub = GitHubSourceSubscriptionStore.shared
    @ObservedObject var presentation: CustomSourcesPresentation
    @EnvironmentObject private var fileImporter: FilePicker
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
        Section {
            ForEach(store.sources) { source in
                row(source)
            }
            .onDelete { offsets in
                offsets.map { store.sources[$0] }.forEach { store.remove($0.id) }
            }

            if store.hasEnabledSources {
                Button { store.measureLatencies() } label: {
                    actionLabel(store.isMeasuringLatency ? "正在检测延迟…" : "检测延迟", systemImage: "speedometer")
                }
                .modifier(AccountActionStyle())
                .disabled(store.isMeasuringLatency)
            }
            Button {
                fileImporter.present(CustomSourcesPresentation.scriptContentTypes, asCopy: true,
                                     allowsMultipleSelection: true) { [presentation] in
                    presentation.importFiles($0)
                }
            } label: {
                actionLabel("本地导入", systemImage: "doc.badge.plus")
            }
            .modifier(AccountActionStyle())
            Button {
                presentation.link = ""
                presentation.showsLinkPrompt = true
            } label: {
                actionLabel("在线导入", systemImage: "link.badge.plus")
            }
            .modifier(AccountActionStyle())
            if presentation.isImporting { ProgressView("正在导入音源…") }
        } header: {
            SettingsPageHeader("自定义源管理")
        }

        gitHubSubscriptionSection
        }
        .disabled(presentation.isImporting)
        .task { await store.loadEnabled() }
    }

    /// GitHub 音源仓库订阅: repositories whose LX scripts are downloaded and
    /// imported on sync. Automatic syncing is opt-in and only checked when
    /// the app launches; with the toggle off, 「立即更新音源」 is the only way.
    private var gitHubSubscriptionSection: some View {
        Section {
            Toggle(isOn: $gitHub.autoUpdateEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("定时自动更新音源")
                    Text(gitHub.autoUpdateEnabled
                         ? "开启后，打开应用时若距上次同步超过 24 小时，会自动同步订阅的仓库"
                         : "关闭时仅手动更新：点「立即更新音源」才会同步")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(gitHub.subscriptions) { subscription in
                gitHubRepoRow(subscription)
            }

            Button {
                presentation.gitHubRepoInput = ""
                presentation.showsGitHubRepoPrompt = true
            } label: {
                actionLabel("添加 GitHub 仓库", systemImage: "plus.circle")
            }
            .modifier(AccountActionStyle())
            .disabled(gitHub.isSyncing)

            Button {
                presentation.syncGitHubRepos()
            } label: {
                actionLabel(gitHub.isSyncing ? "正在更新音源…" : "立即更新音源", systemImage: "arrow.clockwise")
            }
            .modifier(AccountActionStyle())
            .disabled(gitHub.isSyncing || gitHub.subscriptions.isEmpty)

            if gitHub.isSyncing { ProgressView("正在同步 GitHub 音源…") }
        } header: {
            Text("GitHub 音源仓库订阅")
        } footer: {
            Text("订阅后会下载仓库中的 LX 音源脚本（.js）并导入，同名音源会被新版本替换，并保留原来的启用状态。关闭定时自动更新时，只在点「立即更新音源」时同步；移除订阅不会删除已导入的音源。")
        }
    }

    private func gitHubRepoRow(_ subscription: GitHubRepoSubscription) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: subscription.displayTitle)
            if let detail = subscription.locationDetail {
                Text(verbatim: detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if let lastSyncAt = subscription.lastSyncAt {
                Text("上次同步 \(lastSyncAt.formatted(date: .abbreviated, time: .shortened)) · 已导入 \(subscription.sourceIDs.count) 个音源")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("尚未同步")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if let lastError = subscription.lastError {
                Text(verbatim: lastError)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
        .contextMenu {
            Button {
                presentation.syncGitHubRepo(subscription)
            } label: {
                Label("立即更新此仓库", systemImage: "arrow.clockwise")
            }
            .disabled(gitHub.isSyncing)
            Divider()
            Button(role: .destructive) {
                presentation.removeGitHubRepo(subscription)
            } label: {
                Label("移除订阅", systemImage: "trash")
            }
        }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                presentation.removeGitHubRepo(subscription)
            } label: {
                Label("移除订阅", systemImage: "trash")
            }
        }
        #endif
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func row(_ source: CustomSource) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(get: { source.isEnabled }, set: { enabled in
                    withAnimation { store.setEnabled(source.id, enabled) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            availabilityDot(source)
                            Text(source.name)
                            latency(source)
                        }
                        if let detail = Self.detail(source) {
                            Text(detail)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        status(source)
                    }
                }
                if let notice = store.updateNotices[source.id] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.log)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(3)
                        if let url = notice.url {
                            Button("查看更新") { openURL(url) }
                                .font(Theme.Typography.caption)
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .contextMenu {
            Button {
                presentation.renameText = source.name
                presentation.pendingRename = source
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button {
                Task { await store.reload(source.id) }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            if source.isEnabled {
                Button {
                    store.measureLatency(source.id)
                } label: {
                    Label("检测延迟", systemImage: "speedometer")
                }
            }
            if let address = source.sourceURL {
                Button {
                    presentation.importLink(address, origin: source.origin)
                } label: {
                    Label("重新下载", systemImage: "arrow.down.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                presentation.pendingDeletion = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                presentation.pendingDeletion = source
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                presentation.renameText = source.name
                presentation.pendingRename = source
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.blue)
        }
        #endif
    }

    #if os(macOS)
    /// The ≡ grip, like the play queue's: drag it up or down and the row
    /// trades places with each row the pointer passes.
    private func dragHandle(_ source: CustomSource) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(dragging == source.id ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
            .frame(width: 28, height: 36)
            .contentShape(Rectangle())
            #if os(macOS)
            .onHover { inside in
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            #endif
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in reorder(source.id, by: value.translation.height) }
                    .onEnded { _ in
                        dragging = nil
                        dragStart = nil
                    }
            )
            .accessibilityLabel("拖动以调整「\(source.name)」的顺序")
    }

    /// Moves the row one place per row height dragged, counted from where
    /// the drag began, so it does not depend on other rows' frames updating.
    private func reorder(_ id: String, by translation: CGFloat) {
        guard let current = store.sources.firstIndex(where: { $0.id == id }) else { return }
        if dragging != id || dragStart == nil {
            dragging = id
            dragStart = (current, max(rowFrames[id]?.height ?? 60, 30))
        }
        guard let start = dragStart else { return }
        let target = min(max(start.index + Int((translation / start.height).rounded()), 0), store.sources.count - 1)
        guard target != current else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            store.move(fromOffsets: [current], toOffset: target > current ? target + 1 : target)
        }
    }
    #endif

    /// Green when the script loaded and declared platforms, red when it failed,
    /// gray (breathing while loading) when it is off or not loaded yet.
    private func availabilityDot(_ source: CustomSource) -> some View {
        let status = store.statuses[source.id] ?? .idle
        let (color, label): (Color, String) = {
            guard source.isEnabled else { return (.gray, String(localized: "已停用")) }
            switch status {
            case .ready: return (.green, String(localized: "可用"))
            case .failed: return (.red, String(localized: "不可用"))
            case .loading: return (.gray, String(localized: "加载中…"))
            case .idle: return (.gray, String(localized: "未加载"))
            }
        }()
        return StatusDot(color: color, isChecking: source.isEnabled && status == .loading, help: label,
                         accessibilityLabel: String(localized: "音源状态：\(label)"))
    }

    /// "320 ms" beside the name, colored by how long a song would take to start.
    @ViewBuilder
    private func latency(_ source: CustomSource) -> some View {
        switch store.latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("正在检测延迟…")
        case .measured(let milliseconds):
            Text(verbatim: "\(milliseconds) ms")
                .font(Theme.Typography.caption.monospacedDigit())
                .foregroundStyle(Self.latencyColor(milliseconds))
                .fixedSize()
                .help("从请求播放地址到收到音频数据的时间")
                .accessibilityLabel("延迟 \(milliseconds) 毫秒")
        case .failed:
            Text("检测失败")
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .fixedSize()
        case nil:
            EmptyView()
        }
    }

    static func latencyColor(_ milliseconds: Int) -> Color {
        switch milliseconds {
        case ..<1000: return .green
        case ..<3000: return .orange
        default: return .red
        }
    }

    /// Why the latency check failed; shown only when the script itself loaded.
    private func latencyFailure(_ source: CustomSource) -> String? {
        if case .failed(let message) = store.latencies[source.id] { return message }
        return nil
    }

    @ViewBuilder
    private func status(_ source: CustomSource) -> some View {
        switch store.statuses[source.id] ?? .idle {
        case .loading:
            Text("正在加载…")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
        case .idle, .ready:
            if let summary = Self.capabilitySummary(source.capabilities) {
                Text(summary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = latencyFailure(source) {
                Text(message)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    /// "v1.2 · 作者"; versions already spelled with a leading v keep it once.
    static func detail(_ source: CustomSource) -> String? {
        let version = source.version.trimmingCharacters(in: .whitespaces)
        let versionText = version.isEmpty ? nil
            : (version.first.map { $0 == "v" || $0 == "V" } == true ? version : "v\(version)")
        let parts = [versionText, source.author.isEmpty ? nil : source.author].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let platformNames = ["wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗", "kw": "酷我", "mg": "咪咕", "qs": "汽水"]

    /// "网易云、QQ 音乐 · 最高 无损": the best tier by the name the source list uses.
    static func capabilitySummary(_ capabilities: [String: [String]]?) -> String? {
        guard let capabilities, !capabilities.isEmpty else { return nil }
        let names = CustomAudioSource.searchablePlatforms.filter { capabilities[$0] != nil }.compactMap { platformNames[$0] }
        let listed = capabilities.values.map(LXQualityToken.effective)
        let best = CustomAudioSource.tokenOrder.last { token in listed.contains { $0.contains(token) } }
        return names.joined(separator: "、") + (best.map { " · 最高 \(CustomSourcePin.tokenTitle($0))" } ?? "")
    }
}

struct CustomSourcesPresenter: ViewModifier {
    @ObservedObject var presentation: CustomSourcesPresentation

    func body(content: Content) -> some View {
        content
            .alert("在线导入", isPresented: $presentation.showsLinkPrompt) {
                TextField("https://", text: $presentation.link)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("导入") { presentation.importLink(presentation.link) }
                Button("取消", role: .cancel) {}
            }
            .alert("添加 GitHub 仓库", isPresented: $presentation.showsGitHubRepoPrompt) {
                TextField("owner/repo 或 https://github.com/owner/repo", text: $presentation.gitHubRepoInput)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("添加") { presentation.addGitHubRepo(presentation.gitHubRepoInput) }
                    .disabled(presentation.gitHubRepoInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("取消", role: .cancel) {}
            } message: {
                Text("将下载仓库中的 LX 音源脚本（.js）并导入，同名音源会被替换。也可以粘贴带分支或子目录的链接，如 https://github.com/owner/repo/tree/main/scripts")
            }
            .alert("GitHub 订阅", isPresented: Binding(get: { presentation.gitHubError != nil },
                                                      set: { if !$0 { presentation.gitHubError = nil } })) {
                Button("好", role: .cancel) { presentation.gitHubError = nil }
            } message: {
                Text(presentation.gitHubError ?? "")
            }
            .alert("导入失败", isPresented: Binding(get: { presentation.importError != nil },
                                                set: { if !$0 { presentation.importError = nil } })) {
                Button("好", role: .cancel) { presentation.importError = nil }
            } message: {
                Text(presentation.importError ?? "")
            }
            .alert("删除音源？", isPresented: Binding(get: { presentation.pendingDeletion != nil },
                                                 set: { if !$0 { presentation.pendingDeletion = nil } }),
                   presenting: presentation.pendingDeletion) { source in
                Button("删除", role: .destructive) { CustomSourceStore.shared.remove(source.id) }
                Button("取消", role: .cancel) {}
            } message: { source in
                Text("将删除「\(source.name)」，之后需要重新导入才能使用。")
            }
            .alert("重命名音源", isPresented: Binding(get: { presentation.pendingRename != nil },
                                                  set: { if !$0 { presentation.pendingRename = nil } }),
                   presenting: presentation.pendingRename) { source in
                TextField("音源名称", text: $presentation.renameText)
                Button("保存") {
                    let trimmed = presentation.renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        CustomSourceStore.shared.rename(source.id, to: trimmed)
                        ToastCenter.shared.show(String(localized: "已重命名为「\(String(trimmed.prefix(48)))」"))
                    }
                    presentation.pendingRename = nil
                }
                .disabled(presentation.renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("取消", role: .cancel) { presentation.pendingRename = nil }
            } message: { source in
                Text("为「\(source.name)」输入新的显示名称")
            }
    }
}
