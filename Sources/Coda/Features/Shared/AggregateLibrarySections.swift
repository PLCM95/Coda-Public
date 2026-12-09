import SwiftUI

extension AggregateMode {
    /// 「我喜欢」 leads, then the lists the user made, then the saved ones.
    func orderedPlaylists(of provider: MusicProvider, likedID: Int?) -> [PlaylistSummary] {
        let all = playlists(of: provider)
        let isLiked = { (playlist: PlaylistSummary) in playlist.isLikedSongsList || playlist.id == likedID }
        let rest = all.filter { !isLiked($0) }
        return all.filter(isLiked) + rest.filter { isCreated($0, on: provider) } + rest.filter { !isCreated($0, on: provider) }
    }
}

/// Every playlist of one platform, as a grid.
struct PlatformPlaylistsView: View {
    let provider: MusicProvider
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var confirmsDelete = false
    @State private var isDeleting = false

    private func isLiked(_ playlist: PlaylistSummary) -> Bool {
        playlist.isLikedSongsList || playlist.id == account.likedSongsPlaylist?.id
    }

    private func canSelect(_ playlist: PlaylistSummary) -> Bool {
        guard !isLiked(playlist) else { return false }
        if mode.isCreated(playlist, on: provider) {
            return provider.supports(.playlistDeletion)
        }
        return provider.supports(.playlistSubscriptions)
    }

    var body: some View {
        let playlists = mode.orderedPlaylists(of: provider, likedID: account.likedSongsPlaylist?.id)
        let selectableIDs = Set(playlists.filter(canSelect).map(\.id))
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if playlists.isEmpty && mode.loadingProviders.contains(provider) {
                    MusicLibraryCardLoadingView(circularCover: false)
                } else if let error = mode.libraries[provider]?.error, playlists.isEmpty {
                    ErrorStateView(message: error) { Task { await mode.refresh(force: true) } }
                } else if playlists.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    CardGrid {
                        ForEach(playlists) { playlist in
                            if isSelecting {
                                selectableCard(playlist)
                            } else {
                                NavigationLink(value: Destination.playlist(playlist.id)) {
                                    PlaylistCoverCard(playlist: playlist,
                                                      subtitle: String(localized: "\(playlist.trackCount) 首歌曲"))
                                }
                                .buttonStyle(.interactiveCard)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .loadingCrossfade(playlists.isEmpty && mode.loadingProviders.contains(provider))
        .navigationTitle(provider.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !selectableIDs.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? "取消" : "选择") {
                        withAnimation(AppAnimation.quick) {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    }
                    .disabled(isDeleting)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting {
                selectionActionBar(selectableIDs: selectableIDs)
            }
        }
        .alert("删除选中的 \(selectedIDs.count) 个歌单？", isPresented: $confirmsDelete) {
            Button("删除", role: .destructive) {
                Task { await deleteSelected(from: playlists) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("自建歌单将被永久删除，收藏的歌单将取消收藏。")
        }
        .onChange(of: playlists.map(\.id)) { ids in
            selectedIDs.formIntersection(Set(ids))
        }
    }

    private func selectableCard(_ playlist: PlaylistSummary) -> some View {
        let enabled = canSelect(playlist)
        let isSelected = selectedIDs.contains(playlist.id)
        return Button {
            guard enabled, !isDeleting else { return }
            if isSelected {
                selectedIDs.remove(playlist.id)
            } else {
                selectedIDs.insert(playlist.id)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                PlaylistCoverCard(playlist: playlist,
                                  subtitle: String(localized: "\(playlist.trackCount) 首歌曲"))
                    .opacity(enabled ? 1 : 0.42)
                if enabled {
                    ZStack {
                        Circle()
                            .fill(isSelected ? Color.white : Color.black.opacity(0.32))
                            .frame(width: 24, height: 24)
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(isSelected ? Theme.accent : Color.white.opacity(0.92))
                    }
                    .padding(8)
                }
            }
        }
        .buttonStyle(.interactiveCard)
        .disabled(!enabled || isDeleting)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectionActionBar(selectableIDs: Set<Int>) -> some View {
        let allSelected = !selectableIDs.isEmpty && selectableIDs.isSubset(of: selectedIDs)
        return SelectionBatchActionBar(
            allSelected: allSelected,
            selectedCount: selectedIDs.count,
            destructiveTitle: String(localized: "删除"),
            isBusy: isDeleting,
            onToggleSelectAll: {
                if allSelected {
                    selectedIDs.removeAll()
                } else {
                    selectedIDs = selectableIDs
                }
            },
            onDelete: { confirmsDelete = true }
        )
    }

    private func deleteSelected(from playlists: [PlaylistSummary]) async {
        let targets = playlists.filter { selectedIDs.contains($0.id) && canSelect($0) }
        guard !targets.isEmpty else { return }
        isDeleting = true
        defer { isDeleting = false }

        var succeeded = 0
        var failed = 0
        for playlist in targets {
            do {
                try await MusicProviderContext.scope(provider) {
                    if mode.isCreated(playlist, on: provider) {
                        try await NeteaseAPI.deletePlaylist(id: playlist.id)
                    } else {
                        try await NeteaseAPI.subscribePlaylist(id: playlist.id, subscribe: false)
                    }
                }
                succeeded += 1
            } catch is CancellationError {
                break
            } catch {
                failed += 1
            }
        }

        if provider == account.provider {
            await account.refreshLibrary(force: true)
        }
        await mode.refresh(force: true)

        withAnimation(AppAnimation.quick) {
            isSelecting = false
            selectedIDs.removeAll()
        }

        if failed == 0, succeeded > 0 {
            ToastCenter.shared.show(String(localized: "已删除 \(succeeded) 个歌单"))
        } else if succeeded > 0 {
            ToastCenter.shared.show(String(localized: "已删除 \(succeeded) 个歌单，\(failed) 个失败"))
        } else if failed > 0 {
            ToastCenter.shared.show(String(localized: "删除歌单失败"))
        }
    }
}

/// Expanded grid of recently played playlists and albums, with multi-select
/// batch removal of history records (never deletes the underlying playlists).
struct RecentCollectionsView: View {
    @ObservedObject private var recentCollections = RecentCollectionHistory.shared
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var confirmsRemove = false

    var body: some View {
        let items = recentCollections.items
        let allIDs = Set(items.map(\.id))
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if items.isEmpty {
                    EmptyStateView(icon: "clock", title: "暂无最近播放歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    CardGrid {
                        ForEach(items) { item in
                            if isSelecting {
                                selectableCard(item)
                            } else {
                                NavigationLink(value: item.destination) {
                                    CoverCardBody(
                                        coverURL: item.coverURL?.resizedImageURL(384),
                                        playlistID: item.kind == .playlist ? item.itemID : nil,
                                        title: item.name,
                                        subtitle: item.kindLabel,
                                        size: Theme.Layout.cardSize,
                                        cornerRadius: Theme.Radius.cover,
                                        badge: item.provider
                                    )
                                }
                                .buttonStyle(.interactiveCard)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        recentCollections.remove(item)
                                    } label: {
                                        Label("从最近移除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .navigationTitle("最近播放")
        .task { recentCollections.refreshCoversIfNeeded() }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !items.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? "取消" : "选择") {
                        withAnimation(AppAnimation.quick) {
                            isSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting {
                let allSelected = !allIDs.isEmpty && allIDs.isSubset(of: selectedIDs)
                SelectionBatchActionBar(
                    allSelected: allSelected,
                    selectedCount: selectedIDs.count,
                    destructiveTitle: String(localized: "移除记录"),
                    isBusy: false,
                    onToggleSelectAll: {
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = allIDs
                        }
                    },
                    onDelete: { confirmsRemove = true }
                )
            }
        }
        .alert("移除选中的 \(selectedIDs.count) 条记录？", isPresented: $confirmsRemove) {
            Button("移除", role: .destructive) {
                let count = selectedIDs.count
                recentCollections.remove(ids: selectedIDs)
                withAnimation(AppAnimation.quick) {
                    isSelecting = false
                    selectedIDs.removeAll()
                }
                ToastCenter.shared.show(String(localized: "已移除 \(count) 条记录"))
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅从最近播放记录中移除，不会删除原歌单或专辑。")
        }
        .onChange(of: items.map(\.id)) { ids in
            selectedIDs.formIntersection(Set(ids))
            if ids.isEmpty, isSelecting { isSelecting = false }
        }
    }

    private func selectableCard(_ item: RecentCollectionItem) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        return Button {
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                CoverCardBody(
                    coverURL: item.coverURL?.resizedImageURL(384),
                    playlistID: item.kind == .playlist ? item.itemID : nil,
                    title: item.name,
                    subtitle: item.kindLabel,
                    size: Theme.Layout.cardSize,
                    cornerRadius: Theme.Radius.cover,
                    badge: item.provider
                )
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.white : Color.black.opacity(0.32))
                        .frame(width: 24, height: 24)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(isSelected ? Theme.accent : Color.white.opacity(0.92))
                }
                .padding(8)
            }
        }
        .buttonStyle(.interactiveCard)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Floating glass pill bar with a soft gradient backdrop fade so the bottom
/// batch-edit controls blend smoothly over scrolling covers without a hard edge.
private struct SelectionBatchActionBar: View {
    let allSelected: Bool
    let selectedCount: Int
    let destructiveTitle: String
    let isBusy: Bool
    let onToggleSelectAll: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            Button(allSelected ? "取消全选" : "全选", action: onToggleSelectAll)
                .font(Theme.Typography.body.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .contentShape(Capsule())
                .disabled(isBusy)

            Spacer()

            Button(role: .destructive, action: onDelete) {
                HStack(spacing: 6) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    }
                    Text(selectedCount == 0 ? destructiveTitle : "\(destructiveTitle) (\(selectedCount))")
                        .font(Theme.Typography.body.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .frame(height: 36)
                .background(selectedCount == 0 ? Color.secondary.opacity(0.14) : Color.red.opacity(0.16), in: Capsule())
            }
            .disabled(selectedCount == 0 || isBusy)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .compatGlass(in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .background {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.08), location: 0.45),
                    .init(color: .black.opacity(0.22), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
            .ignoresSafeArea(edges: .bottom)
        }
    }
}

/// Every signed-in platform's playlists, one horizontally scrolling row per platform.
struct AggregateLibrarySections: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var recentCollections = RecentCollectionHistory.shared
    @Environment(\.openDestination) private var openDestination
    var sectionSpacing: CGFloat = Theme.Spacing.control
    /// The enclosing List already insets its section contents.
    var insetsHeaders = true
    @State private var creatingFor: MusicProvider?
    @State private var newPlaylistName = ""

    var body: some View {
        if !recentCollections.items.isEmpty {
            recentCollectionsSection
                .task(id: recentCollections.items.map(\.id)) {
                    recentCollections.refreshCoversIfNeeded()
                }
        }
        ForEach(mode.providers) { provider in platformSection(provider) }
    }

    private var recentCollectionsSection: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            SectionHeader(title: "最近播放", subtitle: "\(recentCollections.items.count)") {
                openDestination(.recentCollections)
            }
            .padding(.horizontal, insetsHeaders ? Theme.Layout.contentInset : 0)
            HomeCoverShelf(items: recentCollections.items, cardWidth: Theme.Layout.cardSize, rows: 1) { item in
                Button { openDestination(item.destination) } label: {
                    CoverCardBody(
                        coverURL: item.coverURL?.resizedImageURL(384),
                        playlistID: item.kind == .playlist ? item.itemID : nil,
                        title: item.name,
                        subtitle: item.kindLabel,
                        size: Theme.Layout.cardSize,
                        cornerRadius: Theme.Radius.cover,
                        badge: item.provider
                    )
                }
                .buttonStyle(.interactiveCard)
                .contextMenu {
                    Button(role: .destructive) {
                        recentCollections.remove(item)
                    } label: {
                        Label("从最近移除", systemImage: "trash")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func platformSection(_ provider: MusicProvider) -> some View {
        let items = mode.orderedPlaylists(of: provider, likedID: account.likedSongsPlaylist?.id)
        let error = mode.libraries[provider]?.error
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            PlatformSectionHeader(provider: provider, count: items.count,
                                  onCreate: provider.supports(.playlistCreation) ? { creatingFor = provider } : nil) {
                openDestination(.platformPlaylists(provider))
            }
            .padding(.horizontal, insetsHeaders ? Theme.Layout.contentInset : 0)
            if items.isEmpty {
                Group {
                    if mode.loadingProviders.contains(provider) {
                        ProgressView()
                    } else if let error {
                        HStack(spacing: Theme.Spacing.small) {
                            Text(error).lineLimit(2)
                            Button("重试") { Task { await mode.refresh(force: true) } }
                        }
                    } else {
                        Text("暂无歌单")
                    }
                }
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                HomeCoverShelf(items: items, cardWidth: Theme.Layout.cardSize, rows: 1) { playlist in
                    Button { openDestination(.playlist(playlist.id)) } label: {
                        PlaylistCoverCard(playlist: playlist,
                                          subtitle: String(localized: "\(playlist.trackCount) 首歌曲"))
                    }
                    .buttonStyle(.interactiveCard)
                }
                if let error {
                    HStack(spacing: Theme.Spacing.small) {
                        Text(error).lineLimit(2).foregroundStyle(.secondary)
                        Button("重试") { Task { await mode.refresh(force: true) } }
                    }
                    .font(Theme.Typography.secondary)
                    .padding(.horizontal, insetsHeaders ? Theme.Layout.contentInset : 0)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .alert("新建歌单", isPresented: Binding(get: { creatingFor == provider },
                                             set: { if !$0, creatingFor == provider { creatingFor = nil } })) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") { createPlaylist(on: provider) }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        } message: {
            Text(provider.name)
        }
    }

    private func createPlaylist(on provider: MusicProvider) {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPlaylistName = ""
        guard !name.isEmpty else { return }
        Task {
            do {
                try await MusicProviderContext.scope(provider) {
                    try await NeteaseAPI.createPlaylist(name: name, isPrivate: false)
                }
                ToastCenter.shared.show(String(localized: "歌单已创建"))
                // The current platform's lists live on the account; the others on the aggregate.
                if provider == account.provider {
                    await account.refreshLibrary(force: true)
                } else {
                    await mode.refresh(force: true)
                }
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }
}

/// A platform's name opening its playlists, nudging its chevron on hover like `SectionHeader`.
private struct PlatformSectionHeader: View {
    let provider: MusicProvider
    let count: Int
    /// Nil where the platform cannot create playlists.
    var onCreate: (() -> Void)?
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.small) {
            Button(action: action) {
                HStack(alignment: .center, spacing: Theme.Spacing.small) {
                    PlatformMark(provider: provider, size: 20)
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(provider.name)
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .scrollAwareHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }
            .accessibilityLabel(provider.name)
            .accessibilityValue(String(localized: "\(count) 个歌单"))
            Text("\(count)")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer()
            if let onCreate {
                Button(action: onCreate) {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .foregroundStyle(.secondary)
                .help("新建歌单")
                .accessibilityLabel("新建歌单")
            }
        }
        .aboveHorizontalScroller()
    }
}
