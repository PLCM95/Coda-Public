import SwiftUI

/// Dedicated Explore tab root: every enabled platform's charts and curated playlist shelves.
struct ExploreView: View {
    private var phoneLayout = PhonePageLayout()
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                ExploreShelves()
                    .pageHeaderTopPadding(8)
                PlayerClearanceSpacer()
            }
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.LikedMusic.background(colorScheme))
        .appTabRootNavigationTitle(String(localized: "探索"))
    }
}

/// The explore page's browse content: every enabled platform's charts, then one
/// two-row cover shelf per playlist category with all platforms' playlists.
struct ExploreShelves: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared

    var body: some View {
        PageSectionStack(spacing: HomeLayout.sectionSpacing) {
            ForEach(catalog.categories) { category in
                ExploreCategoryShelf(category: category)
                    .pageSection(kind: "explore-category", estimatedHeight: 480)
            }
            ExploreRadiosSection()
                .pageSection(kind: "explore-radios", estimatedHeight: 420)
        }
        .task(id: ExploreCatalog.providers) { await catalog.load() }
    }
}

/// Radio shelves moved from Home to the bottom of Explore.
private struct ExploreRadiosSection: View {
    @ObservedObject private var homeModel = AggregateHomeModel.shared
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
            ForEach(homeModel.homes) { home in
                ExploreProviderRadioShelf(home: home)
            }
        }
        .task(id: homeModel.homes.map(\.id)) {
            await homeModel.load(force: false)
        }
    }
}

private struct ExploreProviderRadioShelf: View {
    @ObservedObject var home: AggregateProviderHome
    @ObservedObject var discovery: HomeDiscoveryModel
    @Environment(\.openDestination) private var openDestination

    init(home: AggregateProviderHome) {
        self.home = home
        self.discovery = home.discovery
    }

    var body: some View {
        let radios = home.playlists(in: .radios)
        if !radios.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                AggregateSectionHeader(provider: home.provider, title: home.provider.homeTitle(for: .radios)) {
                    openDestination(.aggregate(.discovery(home.provider, .radios)))
                }
                HomeCoverShelf(items: radios, cardWidth: HomeLayout.coverSize) { playlist in
                    NavigationLink(value: Destination.playlist(playlist.id)) {
                        PlaylistCoverCard(playlist: playlist,
                                          subtitle: playlist.copywriter ?? playlist.creator?.nickname,
                                          size: HomeLayout.coverSize,
                                          cornerRadius: HomeLayout.coverCornerRadius,
                                          badge: home.provider) {
                            Task { await ExplorePlayback.play(playlist) }
                        }
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .accessibilityIdentifier("exploreRadios-\(home.provider.rawValue)")
        }
    }
}

/// The charts of every aggregated platform in one shelf.
struct ExploreToplists: View {
    let providers: [MusicProvider]
    private var phoneLayout = PhonePageLayout()
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    init(providers: [MusicProvider]) { self.providers = providers }

    var body: some View {
        // The container keeps the shelf exactly one row of the lazy stack.
        VStack(alignment: .leading, spacing: 0) {
            HomeToplistsSection(model: model, contentInset: phoneLayout.contentInset)
            if model.toplists.isEmpty, !model.loadingModules.contains(.toplists) {
                HStack(spacing: Theme.Spacing.control) {
                    Text("暂无内容").foregroundStyle(.secondary)
                    Button("重试") { Task { await model.loadToplists(of: providers, force: true) } }
                }
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
            }
        }
        .environment(\.denseTrackRows, true)
        .accessibilityIdentifier("exploreToplists")
        .task(id: providers) { await model.loadToplists(of: providers) }
    }
}

private struct ExploreCategoryShelf: View {
    let category: ExploreCategory
    private var phoneLayout = PhonePageLayout()
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var model: ExploreCategoryModel

    init(category: ExploreCategory) {
        self.category = category
        model = .shared(category.title)
    }

    /// Same cover size as the home shelves and radar cards.
    private var cardWidth: CGFloat { HomeLayout.coverSize }

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            SectionHeader(title: LocalizedStringKey(category.title), action: {
                openDestination(.exploreCategory(category.title))
            })
                .frame(maxWidth: .infinity, minHeight: HomeLayout.headerHeight, alignment: .leading)
                .padding(.horizontal, phoneLayout.contentInset)

            if model.items.isEmpty, let error = model.errorMessage {
                HStack(spacing: Theme.Spacing.control) {
                    Text(error).foregroundStyle(.secondary).lineLimit(2)
                    Button("重试") { Task { await model.refresh(category, force: true) } }
                }
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
                .padding(.horizontal, phoneLayout.contentInset)
            } else if model.items.isEmpty, !model.isLoading, model.isSettled {
                Text("暂无歌单")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                HomeCoverShelf(items: model.items, loading: pageLoading, cardWidth: cardWidth) { item in
                    NavigationLink(value: Destination.playlist(item.playlist.id)) {
                        PlaylistCoverCard(playlist: item.playlist,
                                          subtitle: category.title == "电台" ? item.playlist.copywriter ?? item.playlist.creator?.nickname : nil,
                                          size: cardWidth,
                                          cornerRadius: HomeLayout.coverCornerRadius, badge: item.provider) {
                            Task { await ExplorePlayback.play(item.playlist) }
                        }
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
        .accessibilityIdentifier("exploreShelf-\(category.title)")
        .task(id: ExploreCategoryModel.refreshKey(of: category)) { await model.refresh(category) }
    }

    private var pageLoading: HorizontalPageLoading {
        .init(hasMore: model.hasMore, isLoading: model.isLoading, error: model.errorMessage,
              loadMore: { await model.loadMore() }, revision: model.revision)
    }
}

/// The full playlist list of one 精选 category, opened from its shelf header.
struct ExploreCategoryView: View {
    let title: String
    private var phoneLayout = PhonePageLayout()
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared
    @ObservedObject private var model: ExploreCategoryModel

    init(category: String) {
        title = category
        model = .shared(category)
    }

    var body: some View {
        let category = catalog.category(titled: title) ?? ExploreCategory(title: title, sources: [])
        ScenePreservingScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                CardGrid {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                        NavigationLink(value: Destination.playlist(item.playlist.id)) {
                            PlaylistCoverCard(playlist: item.playlist,
                                              subtitle: title == "电台" ? item.playlist.copywriter ?? item.playlist.creator?.nickname : nil,
                                              badge: item.provider) {
                                Task { await ExplorePlayback.play(item.playlist) }
                            }
                        }
                        .buttonStyle(.cardPress)
                        .staggeredAppearance(index: index % 10, id: "explore-category-\(item.id)")
                    }
                }
                .padding(.horizontal, phoneLayout.contentInset)
                .pageHeaderTopPadding(8)

                if model.isLoading {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.phonePage)
                } else if let error = model.errorMessage {
                    ErrorStateView(message: error) { Task { await model.loadMore() } }
                } else if model.hasMore {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await model.loadMore() } }
                } else if model.items.isEmpty, model.isSettled {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .padding(.vertical, Theme.Spacing.section)
                }

                PlayerClearanceSpacer()
            }
        }
        .navigationTitle(LocalizedStringKey(title))
        .task { await catalog.load() }
        .task(id: ExploreCategoryModel.refreshKey(of: category)) { await model.refresh(category) }
    }
}

private enum ExplorePlayback {
    @MainActor
    static func play(_ playlist: PlaylistSummary) async {
        do {
            let detail = try await MusicLibrary.playlistDetail(id: playlist.id)
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                tracks = try await MusicLibrary.songDetails(ids: Array(detail.playlist.trackIds.prefix(500).map(\.id))).songs
            }
            guard !Task.isCancelled else { return }
            PlayerService.shared.play(tracks: tracks, source: .playlist(playlist.id),
                                      context: .playlist(id: playlist.id, name: playlist.name))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
}
