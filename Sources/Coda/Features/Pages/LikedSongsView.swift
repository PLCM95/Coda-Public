import Combine
import SwiftUI

extension AggregateMode {
    /// A platform's 「我喜欢」 list, if it has loaded.
    func likedPlaylist(of provider: MusicProvider) -> PlaylistSummary? {
        let account = AccountStore.shared
        if provider == account.provider { return account.likedSongsPlaylist }
        return libraries[provider]?.playlists.first(where: \.isLikedSongsList)
    }
}

/// Keeps one loader per 「我喜欢」 list, so switching platforms keeps what loaded.
@MainActor
private final class LikedSongsSources: ObservableObject {
    private var contents: [Int: PlaylistContent] = [:]
    private var subscriptions: [Int: AnyCancellable] = [:]

    func content(for id: Int) -> PlaylistContent {
        if let content = contents[id] { return content }
        let content = PlaylistContent(playlistID: id)
        contents[id] = content
        subscriptions[id] = content.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return content
    }
}

/// Every platform's liked songs together, or one platform's.
struct LikedSongsView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var localFavorites = LocalFavoritesStore.shared
    @StateObject private var sources = LikedSongsSources()
    /// Nil lists every platform. Shared with Cover Flow on iOS so switching platforms stays in sync.
    #if os(iOS)
    @ObservedObject private var flowCenter = PhoneFlowCenter.shared
    private var selection: MusicProvider? { flowCenter.likedSongsProvider }
    private var selectionBinding: Binding<MusicProvider?> { $flowCenter.likedSongsProvider }
    #else
    @State private var selection: MusicProvider?
    private var selectionBinding: Binding<MusicProvider?> { $selection }
    #endif
    @State private var filter = ""
    @State private var showSearch = false
    @StateObject private var locateState = CurrentTrackLocateState()
    @AppStorage("sort.likedSongs") private var sort: MusicLibrarySort = .original
    private var trackLayout = MusicLibraryTrackLayout()
    private let player = PlayerService.shared

    private struct Source {
        let provider: MusicProvider
        let summary: PlaylistSummary
        let content: PlaylistContent
    }

    private var lists: [(provider: MusicProvider, summary: PlaylistSummary)] {
        mode.providers.compactMap { provider in mode.likedPlaylist(of: provider).map { (provider, $0) } }
    }

    var body: some View {
        let lists = lists
        // A platform switched off meanwhile falls back to every platform.
        let provider = selection.flatMap { selected in lists.contains { $0.provider == selected } ? selected : nil }
        let shown = lists.filter { provider == nil || $0.provider == provider }
            .map { Source(provider: $0.provider, summary: $0.summary, content: sources.content(for: $0.summary.id)) }
        // 「Coda 本地喜欢」 joins only the all-platforms list, as one more
        // latest-first source: merge interleaves it by rank and its copy
        // wins de-duplication at equal rank. A single platform's list stays
        // purely that platform's.
        let tracks = provider == nil
            ? Self.merge([localFavorites.tracks] + shown.map(\.content.orderedTracks))
            : Self.merge(shown.map(\.content.orderedTracks))
        // Search narrows the rows; playback still queues the whole sorted list.
        let queue = sort.tracks(tracks, matching: "")
        let displayed = MusicLibrarySort.filter(queue, matching: filter)
        let isLoading = shown.contains { $0.content.isLoading } && tracks.isEmpty
        let error = shown.compactMap { source in
            source.content.errorMessage.map { shown.count > 1 ? "\(source.provider.name)：\($0)" : $0 }
        }.joined(separator: "\n")
        let single = provider.flatMap { _ in shown.first }

        ScrollViewReader { proxy in
        SongCollectionSplitPage {
            if isLoading && provider == nil {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                MusicLibraryHeader(title: String(localized: "我喜欢的音乐"), icon: "heart.fill",
                                   tracks: tracks, subtitle: provider?.name ?? String(localized: "全部平台"),
                                   filter: $filter, sort: $sort,
                                   historySource: selectionBinding, historyProviders: lists.map(\.provider),
                                   historyAll: (String(localized: "全部平台"), "heart.fill",
                                                String(localized: "红心来源"), "likedSourceMenu"),
                                   showSearch: $showSearch,
                                   onShufflePlay: {
                                       if let single {
                                           player.playShuffled(tracks: queue, source: .playlist(single.summary.id),
                                                               context: .playlist(id: single.summary.id, name: single.summary.name))
                                       } else {
                                           player.playShuffled(tracks: queue, source: .none)
                                           RecentCollectionHistory.shared.recordLikedSongs(trackCount: queue.count)
                                       }
                                   }) {
                    if let single {
                        player.play(tracks: queue, source: .playlist(single.summary.id),
                                    context: .playlist(id: single.summary.id, name: single.summary.name))
                    } else {
                        player.play(tracks: queue, source: .none)
                        RecentCollectionHistory.shared.recordLikedSongs(trackCount: queue.count)
                    }
                }
            }
        } content: {
            if lists.isEmpty && tracks.isEmpty {
                EmptyStateView(icon: "heart", title: "暂无喜欢的音乐",
                               subtitle: "登录音乐平台后，可在这里查看各平台的红心歌曲；也可以先把歌曲收藏到「Coda 本地喜欢」")
                    .frame(minHeight: 300)
            } else if isLoading {
                MusicLibraryLoadingView()
            } else if !error.isEmpty, tracks.isEmpty {
                ErrorStateView(message: error) { Task { await load(shown) } }
            } else if tracks.isEmpty {
                EmptyStateView(icon: "heart", title: "还没有喜欢的歌曲",
                               subtitle: "平台红心和「Coda 本地喜欢」的歌曲都会显示在这里")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    source: single.map { .playlist($0.summary.id) } ?? .none,
                    context: single.map { .playlist(id: $0.summary.id, name: $0.summary.name) },
                    playbackQueue: queue,
                    showsLikeButton: false,
                    showsAlbumSubtitle: trackLayout.usesPanel && !trackLayout.phoneLayout.isEnabled,
                    showsMoreMenu: true,
                    onUnlike: { track in
                        Task { await unlike(track, in: shown, includesLocal: provider == nil) }
                    },
                    onPlayTrack: single == nil ? {
                        RecentCollectionHistory.shared.recordLikedSongs(trackCount: queue.count)
                    } : nil,
                    locateState: locateState
                )
            }
        }
        .overlay(alignment: .bottomTrailing) {
            LocateCurrentTrackButton(
                displayedTracks: displayed,
                loadedTracks: queue,
                isInCollection: { trackID in
                    queue.contains { $0.id == trackID }
                        || shown.contains { $0.content.detail?.trackIds.contains { $0.id == trackID } ?? false }
                },
                isLoading: shown.contains { $0.content.isLoading },
                isLoadingMore: shown.contains { $0.content.isLoadingMore },
                state: locateState,
                proxy: proxy
            ) {
                filter = ""
                withAnimation(AppAnimation.standard) { showSearch = false }
            }
            .padding(.trailing, Theme.Spacing.page)
            .padding(.bottom, Theme.Spacing.component)
        }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, trackLayout.phoneLayout.isEnabled)
        .ignoresSafeArea(edges: trackLayout.phoneLayout.isEnabled ? .top : [])
        #endif
        .environment(\.trackVersions, provider == nil && shown.count > 1 ? Self.platforms(tracks) : [:])
        .loadingCrossfade(isLoading)
        .phoneCoverFlow(title: String(localized: "我喜欢的音乐"), tracks: queue, isLoading: isLoading, cover: nil,
                        source: single.map { .playlist($0.summary.id) } ?? .none,
                        context: single.map { .playlist(id: $0.summary.id, name: $0.summary.name) })
        .musicLibraryArtworkBackground(tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(String(localized: "我喜欢的音乐"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .modifier(DetailSearchOverlayModifier(enabled: trackLayout.phoneLayout.isEnabled, isPresented: $showSearch, text: $filter, prompt: String(localized: "搜索歌曲")))
        #endif
        .panelRefresh(key: "liked:\(account.libraryRevision):" + shown.map { "\($0.provider.rawValue):\($0.summary.id)" }.joined(separator: ",")) { _ in
            await load(shown)
        }
        .onChange(of: tracks.count) { count in
            if provider == nil && count > 0 {
                RecentCollectionHistory.shared.updateLikedSongsCount(count)
            }
        }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: tracks.isEmpty || error.isEmpty ? nil : error) { Task { await load(shown) } }
        }
    }

    private func load(_ shown: [Source]) async {
        let tasks = shown.map { source in
            Task { @MainActor in await source.content.load(summary: source.summary) }
        }
        await withTaskCancellationHandler {
            for task in tasks { await task.value }
        } onCancel: {
            tasks.forEach { $0.cancel() }
        }
    }

    private func unlike(_ track: Track, in shown: [Source], includesLocal: Bool) async {
        let trackProvider = account.provider(for: track)
        // In the all-platforms list a song may be here only through
        // 「Coda 本地喜欢」; removing it then means removing the local copy,
        // whatever its origin platform supports.
        let isLocal = includesLocal && localFavorites.contains(track.id)
        let inPlatformList = shown.contains { source in
            source.content.orderedTracks.contains { $0.id == track.id }
        }
        if isLocal && !inPlatformList {
            Haptics.fire(.favorite)
            localFavorites.remove(track)
            ToastCenter.shared.show(String(localized: "已移除本地喜欢"))
            return
        }
        guard trackProvider.supportsFavoriteChanges else { return }
        if account.isLiked(track.id) {
            await account.toggleLike(trackID: track.id)
        } else {
            do {
                try await MusicProviderContext.scope(trackProvider) {
                    try await MusicLibrary.likeTrack(id: track.id, like: false)
                }
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
                return
            }
        }
        guard !account.isLiked(track.id) else { return }
        Haptics.fire(.favorite)
        if let source = shown.first(where: { $0.provider == trackProvider }) {
            await source.content.remove(track)
        }
        // Favorited both ways: this row's removal takes the local copy too,
        // so the song actually leaves the list. Removing only the local
        // copy stays available as its own menu item.
        if isLocal { localFavorites.remove(track) }
        ToastCenter.shared.show(String(localized: "已移除\(trackProvider.name)喜欢"))
    }

    /// Each platform lists its latest likes first, so the lists are taken side by side.
    static func merge(_ lists: [[Track]]) -> [Track] {
        var seen = Set<Int>()
        var merged: [Track] = []
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count {
                if seen.insert(list[rank].id).inserted { merged.append(list[rank]) }
            }
        }
        return merged
    }

    /// Marks each song with its platform where several are listed together.
    private static func platforms(_ tracks: [Track]) -> [Int: [AggregateSearch.Hit<Track>]] {
        Dictionary(tracks.map { ($0.id, [.init(provider: $0.provider, item: $0)]) }, uniquingKeysWith: { first, _ in first })
    }
}
