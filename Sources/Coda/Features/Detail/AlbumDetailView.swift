import SwiftUI

struct AlbumDetailView: View {
    let albumID: Int

    @State private var album: AlbumDetail?
    @State private var tracks: [Track] = []
    @StateObject private var otherAlbumPages = HorizontalPageSource<AlbumSummary>(pageSize: 12)
    @State private var otherAlbumArtistID: Int?
    private var otherAlbums: [AlbumSummary] { otherAlbumPages.items.filter { $0.id != albumID } }
    @State private var isSubscribed = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showFullDescription = false
    @State private var refreshGate = PanelRefreshGate()
    @State private var authentication: String?
    @State private var filter = ""
    @State private var searchFocused = false
    @State private var showSearch = false
    @State private var isSubscribing = false
    @StateObject private var locateState = CurrentTrackLocateState()
    #if os(iOS)
    @State private var motionCoverURL: URL?
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    @ObservedObject private var downloads = DownloadManager.shared

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.replaceDestination) private var replaceDestination

    private var isCompact: Bool { phoneLayout.isEnabled }

    var phoneLayout = PhonePageLayout()
    private var usesPlaylistStyle: Bool { phoneLayout.isEnabled }
    #if os(iOS)
    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && usesPlaylistStyle && settings.motionCoverEnabled && !reduceMotion
    }
    #endif

    private var displayedTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return tracks.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || $0.artistNames.localizedCaseInsensitiveContains(query)
                || $0.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    /// The album's primary artist name, passed down so solo tracks by the album
    /// artist omit the redundant subtitle while collaborations or guest tracks show it.
    private var albumArtistName: String? {
        if let name = album?.artist?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        guard !tracks.isEmpty else { return nil }
        var singleArtistKey: String?
        for track in tracks {
            guard track.artists.count == 1 else { return nil }
            let name = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            if let existing = singleArtistKey {
                if existing.caseInsensitiveCompare(name) != .orderedSame {
                    return nil
                }
            } else {
                singleArtistKey = name
            }
        }
        return singleArtistKey
    }

    /// Only a collection with songs to show may replace the online page,
    /// otherwise an empty list would hide the error and its retry button.
    private var savedCollectionID: String? {
        let id = "album:\(albumID)"
        return downloads.downloadedSongs(in: id).isEmpty ? nil : id
    }

    var body: some View {
        Group {
            if let savedCollectionID, !downloads.network.connected || errorMessage != nil {
                DownloadedMusicView(collectionID: savedCollectionID)
            } else {
                ScrollViewReader { proxy in
                    onlineContent
                        .overlay(alignment: .bottomTrailing) {
                            LocateCurrentTrackButton(
                                displayedTracks: displayedTracks,
                                loadedTracks: tracks,
                                isInCollection: { trackID in tracks.contains { $0.id == trackID } },
                                isLoading: isLoading,
                                isLoadingMore: false,
                                state: locateState,
                                proxy: proxy
                            ) {
                                filter = ""
                                searchFocused = false
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    showSearch = false
                                }
                            }
                            .padding(.trailing, Theme.Spacing.page)
                            .padding(.bottom, Theme.Spacing.component)
                        }
                }
            }
        }
        .panelRefresh(key: "album:\(albumID):\(account.libraryRevision):\(MusicProviderContext.shared.authenticationKey ?? "guest")") { force in
            if downloads.network.connected || savedCollectionID == nil || force { await load(force: force) }
        }
        .phoneCoverFlow(title: album?.name ?? "", tracks: displayedTracks, isLoading: isLoading && errorMessage == nil, cover: album?.picUrl, source: .album(albumID),
                        context: album.map { .album(id: albumID, name: $0.name) })
        .onAppear {
            RecentCollectionHistory.shared.rememberCover(kind: .album, id: albumID, coverURL: album?.picUrl)
        }
        .onChange(of: album?.picUrl) { cover in
            RecentCollectionHistory.shared.rememberCover(kind: .album, id: albumID, coverURL: cover)
        }
        #if os(iOS)
        .task(id: "\(albumID):\(album?.name ?? ""):\(tracks.first?.id ?? 0):\(motionCoverEnabled)") {
            guard motionCoverEnabled, let album else {
                motionCoverURL = nil
                return
            }
            let artistName = album.artist?.name ?? albumArtistName ?? ""
            if let cached = MotionCoverStore.shared.cached(forAlbumName: album.name, artist: artistName, tracks: tracks) {
                motionCoverURL = cached
                return
            }
            motionCoverURL = nil
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            let url = await MotionCoverStore.shared.video(forAlbumName: album.name, artist: artistName, tracks: tracks)
            guard !Task.isCancelled else { return }
            motionCoverURL = url
        }
        #endif
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: album == nil || savedCollectionID != nil ? nil : errorMessage) {
                Task { await load() }
            }
        }
        .toolbar {
            if errorMessage != nil, downloads.network.connected, album != nil || savedCollectionID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("重试")
                        .help("重试")
                }
            }
        }
    }

    private var otherAlbumLoading: HorizontalPageLoading {
        otherAlbumPages.loading { limit, offset in
            guard let id = otherAlbumArtistID else { return .init(items: [], hasMore: false) }
            let result = try await MusicLibrary.artistAlbums(id: id, limit: limit, offset: offset)
            return .init(items: result.hotAlbums, hasMore: result.more ?? (result.hotAlbums.count == limit))
        }
    }

    private var onlineContent: some View {
        Group {
            if let album {
                SongCollectionSplitPage {
                    albumHeader(album)
                } content: {
                    if !tracks.isEmpty {
                        if displayedTracks.isEmpty && !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                                           subtitle: "试试其他歌名、歌手或专辑")
                                .frame(minHeight: 180)
                        } else if !displayedTracks.isEmpty {
                            MusicTrackPanel(tracks: displayedTracks,
                                            scrollsHorizontally: false,
                                            source: .album(albumID),
                                            context: .album(id: albumID, name: album.name),
                                            style: .albumTrack,
                                            showsLikeButton: true,
                                            showsAlbumSubtitle: false,
                                            showsMoreMenu: true,
                                            omittedArtistName: albumArtistName,
                                            locateState: locateState)
                        }
                    }
                    if !otherAlbums.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                            SectionHeader(title: "该歌手的其他专辑")
                                .padding(.horizontal, Theme.Layout.contentInset)
                                .padding(.top, Theme.Spacing.control)

                            ProfileDetailCoverShelf(itemCount: otherAlbums.count, resetKey: albumID, loading: otherAlbumLoading) { visibleCount in
                                ForEach(otherAlbums.prefix(visibleCount)) { item in
                                    NavigationLink(value: Destination.album(item.id)) {
                                        CoverCardBody(coverURL: item.picUrl?.resizedImageURL(384),
                                                      title: item.name,
                                                      subtitle: Formatters.date(fromMS: item.publishTime))
                                    }
                                    .buttonStyle(.interactiveCard)
                                }
                            }
                        }
                    }
                }
            } else if isLoading {
                SongCollectionSplitPage {
                    loadingHeader
                } content: {
                    MusicLibraryLoadingView(rowsPerColumn: 6, scrollsHorizontally: false)
                }
            } else {
                ScenePreservingScrollView {
                    VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        if let errorMessage {
                            ErrorStateView(message: errorMessage) { Task { await load() } }
                                .frame(minHeight: 400)
                        }
                        PlayerClearanceSpacer()
                    }
                }
            }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, usesPlaylistStyle)
        .ignoresSafeArea(edges: usesPlaylistStyle ? .top : [])
        #endif
        .loadingCrossfade(album == nil && isLoading)
        .musicLibraryArtworkBackground(album?.picUrl)
        .musicLibraryNavigationTitle(album?.name ?? String(localized: "专辑"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .modifier(DetailSearchOverlayModifier(enabled: usesPlaylistStyle, isPresented: $showSearch, text: $filter, prompt: String(localized: "在专辑中搜索")))
        .toolbar {
            if usesPlaylistStyle, let album {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showSearch = true
                            }
                        } label: {
                            Label("在专辑中搜索", systemImage: "magnifyingglass")
                        }
                        albumMoreMenuItems(album)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .tint(.primary)
                    .preparesPlatforms(of: page(album))
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("albumMoreActions")
                }
            }
        }
        #endif
    }

    private var provider: MusicProvider { account.provider(for: albumID) }

    private var isCollected: Bool {
        guard provider == account.provider else { return AggregateCollections.shared.isCollected(album: albumID) }
        return account.likedAlbums.contains { $0.id == albumID }
    }

    private func refreshCollection(force: Bool) async {
        guard provider == account.provider else { await AggregateCollections.shared.load(provider, force: force); return }
        await account.refreshSublists(force: force)
    }

    private func load(force: Bool = true) async {
        guard !isSubscribing else { return }
        if force { refreshGate.invalidate() }
        let binding = MusicProviderContext.shared.authenticationKey
        if authentication != binding {
            authentication = binding; isSubscribed = false
            otherAlbumPages.replace([], hasMore: false)
            otherAlbumArtistID = nil
        }
        let key = "\(albumID):\(binding ?? "guest"):\(account.libraryRevision):\(downloads.network.connected)"
        guard let ticket = refreshGate.begin(key: key, lifetime: 300, force: force) else { return }
        var success = false
        otherAlbumPages.invalidate()
        isLoading = album == nil
        errorMessage = nil
        defer {
            if refreshGate.isCurrent(ticket) { isLoading = false }
            refreshGate.finish(ticket, success: success)
        }
        do {
            let response = try await MusicLibrary.album(id: albumID)
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            album = response.album
            tracks = response.songs
            isLoading = false
            if provider.supports(.collectionAlbums), account.isLoggedIn(on: provider) {
                // The saved list answers at once; the album's own state, where
                // the platform reports one, wins, and otherwise the list is refreshed.
                isSubscribed = isCollected
                if let dynamic = try? await MusicLibrary.albumDynamic(id: albumID) {
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    isSubscribed = dynamic.isSub ?? false
                } else {
                    await refreshCollection(force: force)
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    isSubscribed = isCollected
                }
            }
            isLoading = false
            if let artistID = response.album.artist?.id,
               let albums = try? await MusicLibrary.artistAlbums(id: artistID, limit: 12) {
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                otherAlbumArtistID = artistID
                otherAlbumPages.replace(albums.hotAlbums, hasMore: albums.more ?? (albums.hotAlbums.count == 12))
            }
            success = refreshGate.accepts(ticket) && binding == MusicProviderContext.shared.authenticationKey
        } catch {
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func page(_ album: AlbumDetail) -> PlatformPage {
        .album(album, id: albumID, tracks: tracks, provider: provider)
    }

    @ViewBuilder
    private func albumHeader(_ album: AlbumDetail) -> some View {
        PlaylistHeader(
            artworkURL: album.picUrl, title: album.name,
            subtitle: album.artist?.name ?? String(localized: "专辑"),
            subtitleDestination: album.artist.map { .artist($0.id) },
            avatarURL: album.artist?.picUrl,
            metadataText: album.publishTime > 0 ? "\(tracks.count) 首歌曲 · \(totalDuration) · \(Formatters.date(fromMS: album.publishTime))" : "\(tracks.count) 首歌曲 · \(totalDuration)",
            filter: $filter, searchFocused: $searchFocused,
            searchPlaceholder: String(localized: "在专辑中搜索"),
            fullBleedArtwork: usesPlaylistStyle,
            motionCoverURL: {
                #if os(iOS)
                return motionCoverEnabled ? motionCoverURL : nil
                #else
                return nil
                #endif
            }(),
            showsInlineSearch: !usesPlaylistStyle
        ) {
            PlaylistPrimaryActions(
                isSaved: isSubscribed, canSave: provider.supports(.collectionAlbums) && account.isLoggedIn(on: provider) && !isLoading,
                canPlay: !displayedTracks.isEmpty, isSaving: isSubscribing,
                onToggleSaved: toggleSubscribe,
                onPlayAll: {
                    player.play(tracks: displayedTracks, source: .album(albumID),
                                context: .album(id: albumID, name: album.name))
                    RecentCollectionHistory.shared.updateCover(kind: .album, id: albumID, coverURL: album.picUrl)
                },
                onShufflePlay: {
                    player.playShuffled(tracks: displayedTracks, source: .album(albumID),
                                        context: .album(id: albumID, name: album.name))
                    RecentCollectionHistory.shared.updateCover(kind: .album, id: albumID, coverURL: album.picUrl)
                },
                showsSaveInTrailingSlot: true,
                saveAccessibilityLabel: isSubscribed ? String(localized: "取消收藏专辑") : String(localized: "收藏专辑"),
                saveAccessibilityIdentifier: "albumSubscribe"
            ) {
                Menu {
                    #if os(iOS)
                    if usesPlaylistStyle {
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showSearch = true
                            }
                        } label: {
                            Label("在专辑中搜索", systemImage: "magnifyingglass")
                        }
                    }
                    #endif
                    albumMoreMenuItems(album)
                } label: { PlaylistMoreLabel() }
                .tint(.primary)
                .preparesPlatforms(of: page(album))
                .accessibilityLabel("更多操作")
                .accessibilityIdentifier("albumMoreActions")
            }
        }
        .sheet(isPresented: $showFullDescription) {
            NavigationStack {
                ScenePreservingScrollView {
                    Text(album.description ?? "").padding(Theme.Spacing.phonePage)
                }
                .navigationTitle("专辑简介")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showFullDescription = false }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func albumMoreMenuItems(_ album: AlbumDetail) -> some View {
        if let artist = album.artist {
            NavigationLink(value: Destination.artist(artist.id)) {
                Label("查看歌手", systemImage: "person.fill")
            }
        }
        if let description = album.description, !description.isEmpty {
            Button { showFullDescription = true } label: {
                Label("专辑简介", systemImage: "text.alignleft")
            }
        }
        PlatformPageMenu(page: page(album), replace: replaceDestination)
        DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)",
                                 name: album.name, menuPresentation: true)
    }

    private var totalDuration: String {
        let totalMS = tracks.reduce(into: 0) { $0 += $1.durationMS }
        return Formatters.longDuration(TimeInterval(totalMS) / 1000)
    }

    private func toggleSubscribe() {
        guard !isSubscribing else { return }
        Haptics.fire(.favorite)
        refreshGate.invalidate()
        isSubscribing = true
        let binding = MusicProviderContext.shared.authenticationKey
        let target = !isSubscribed
        isSubscribed = target
        Task {
            defer { isSubscribing = false }
            do {
                try await MusicLibrary.subscribeAlbum(id: albumID, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(isSubscribed ? String(localized: "已收藏专辑") : String(localized: "已取消收藏"))
                await refreshCollection(force: true)
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                isSubscribed = !target
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        MusicLibraryHeaderSkeleton()
    }
}
