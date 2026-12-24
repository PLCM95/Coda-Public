import SwiftUI

extension AggregateMode {
    /// A platform's 「我喜欢」 list, if it has loaded. Kept for the playing
    /// page's add-to-playlist panel, which still offers each platform's own
    /// red-heart list; the library's 「喜欢」 page below is local-only and
    /// never reads this.
    func likedPlaylist(of provider: MusicProvider) -> PlaylistSummary? {
        let account = AccountStore.shared
        if provider == account.provider { return account.likedSongsPlaylist }
        return libraries[provider]?.playlists.first(where: \.isLikedSongsList)
    }
}

/// The library's 「喜欢」 page: 「Coda 本地喜欢」 only. No platform account
/// is read or fetched here — no sign-in state, no red-heart lists — so the
/// page is instant and identical signed in or out. Each platform's own
/// 「我喜欢」 remains reachable as that account's playlist, and favoriting
/// to a platform still happens from the playing page and track menus.

// Memoizes the liked page's sorted/filtered arrays (upstream 0.1.703
/// idea, adapted to the local-only page): tab switches and unrelated
/// re-renders reuse them instead of re-sorting. The key is the store's
/// exact mutation version — upstream keyed on count/first/last, which
/// can go stale when a middle track changes.
@MainActor
private final class LikedSongsDerivedCache: ObservableObject {
    private struct Key: Equatable {
        let tracksVersion: Int
        let sort: MusicLibrarySort
        let filter: String
    }

    private var cachedKey: Key?
    private var cachedQueue: [Track] = []
    private var cachedDisplayed: [Track] = []

    func derived(tracks: [Track], tracksVersion: Int,
                 sort: MusicLibrarySort, filter: String) -> (queue: [Track], displayed: [Track]) {
        let key = Key(tracksVersion: tracksVersion, sort: sort, filter: filter)
        if key == cachedKey {
            return (cachedQueue, cachedDisplayed)
        }
        // Search narrows the rows; playback still queues the whole sorted list.
        let queue = sort.tracks(tracks, matching: "")
        let displayed = MusicLibrarySort.filter(queue, matching: filter)
        cachedKey = key
        cachedQueue = queue
        cachedDisplayed = displayed
        return (queue, displayed)
    }
}

struct LikedSongsView: View {
    @ObservedObject private var localFavorites = LocalFavoritesStore.shared
    @State private var filter = ""
    @State private var showSearch = false
    @StateObject private var locateState = CurrentTrackLocateState()
    @StateObject private var derivedCache = LikedSongsDerivedCache()
    @AppStorage("sort.likedSongs") private var sort: MusicLibrarySort = .original
    private var trackLayout = MusicLibraryTrackLayout()
    private let player = PlayerService.shared

    var body: some View {
        let tracks = localFavorites.tracks
        let derived = derivedCache.derived(tracks: tracks,
                                           tracksVersion: localFavorites.tracksVersion,
                                           sort: sort, filter: filter)
        let queue = derived.queue
        let displayed = derived.displayed

        ScrollViewReader { proxy in
        SongCollectionSplitPage {
            MusicLibraryHeader(title: String(localized: "我喜欢的音乐"), icon: "heart.fill",
                               tracks: tracks, subtitle: String(localized: "Coda 本地喜欢"),
                               filter: $filter, sort: $sort,
                               showSearch: $showSearch,
                               onShufflePlay: {
                                   player.playShuffled(tracks: queue, source: .none)
                                   RecentCollectionHistory.shared.recordLikedSongs(trackCount: queue.count)
                               }) {
                player.play(tracks: queue, source: .none)
                RecentCollectionHistory.shared.recordLikedSongs(trackCount: queue.count)
            }
        } content: {
            if tracks.isEmpty {
                EmptyStateView(icon: "heart", title: "还没有本地喜欢",
                               subtitle: "在歌曲菜单里「收藏到本地」，或在播放页收藏面板里选「Coda 本地喜欢」，歌曲就会出现在这里，不需要登录平台账号")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    source: .none,
                    context: nil,
                    playbackQueue: queue,
                    showsLikeButton: false,
                    showsAlbumSubtitle: trackLayout.usesPanel && !trackLayout.phoneLayout.isEnabled,
                    showsMoreMenu: true,
                    onUnlike: { track in removeLocal(track) },
                    onPlayTrack: {
                        RecentCollectionHistory.shared.recordLikedSongs(trackCount: queue.count)
                    },
                    locateState: locateState
                )
            }
        }
        .overlay(alignment: .bottomTrailing) {
            LocateCurrentTrackButton(
                displayedTracks: displayed,
                loadedTracks: queue,
                isInCollection: { trackID in queue.contains { $0.id == trackID } },
                isLoading: false,
                isLoadingMore: false,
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
        .phoneCoverFlow(title: String(localized: "我喜欢的音乐"), tracks: queue, isLoading: false, cover: nil,
                        source: .none, context: nil)
        .musicLibraryArtworkBackground(tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(String(localized: "我喜欢的音乐"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .modifier(DetailSearchOverlayModifier(enabled: trackLayout.phoneLayout.isEnabled, isPresented: $showSearch, text: $filter, prompt: String(localized: "搜索歌曲")))
        #endif
        .onChange(of: tracks.count) { count in
            RecentCollectionHistory.shared.updateLikedSongsCount(count)
        }
    }

    /// Removing a row here removes only the local favorite; a platform
    /// red-heart on the same song is untouched.
    private func removeLocal(_ track: Track) {
        Haptics.fire(.favorite)
        localFavorites.remove(track)
        ToastCenter.shared.show(String(localized: "已移除本地喜欢"))
    }
}
