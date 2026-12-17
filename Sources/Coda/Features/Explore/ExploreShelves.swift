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

/// The explore page's browse content: top dimension pills (loaded on demand when selected),
/// with 1-row 2.5-card shelves on compact iOS and unchanged full-size 2-row shelves on iPad/macOS.
struct ExploreShelves: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared
    @State private var selectedDimension: ExploreDimension = .featured
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var sectionWidth: CGFloat = 0
    #endif
    private var phoneLayout = PhonePageLayout()

    private var isCompactPhone: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    /// Matches Library's 2.5 cards across on compact iOS; full `HomeLayout.coverSize` on iPad regular & macOS.
    private var shelfCardWidth: CGFloat {
        #if os(iOS)
        guard isCompactPhone else { return HomeLayout.coverSize }
        guard sectionWidth > 0 else { return 136 }
        let usable = sectionWidth - phoneLayout.contentInset - Theme.Spacing.component * 2
        return max(124, floor(usable / 2.5))
        #else
        return HomeLayout.coverSize
        #endif
    }

    private var shelfRows: Int { isCompactPhone ? 1 : 2 }
    private var shelfCornerRadius: CGFloat {
        #if os(iOS)
        isCompactPhone ? Theme.Radius.shelfCover : HomeLayout.coverCornerRadius
        #else
        HomeLayout.coverCornerRadius
        #endif
    }

    var body: some View {
        let dimensions = catalog.availableDimensions
        let activeDimension = dimensions.contains(selectedDimension) ? selectedDimension : (dimensions.first ?? .featured)
        let activeCategories = catalog.categories(in: activeDimension)

        VStack(alignment: .leading, spacing: isCompactPhone ? 18 : HomeLayout.sectionSpacing) {
            if dimensions.count > 1 {
                dimensionBar(dimensions: dimensions, active: activeDimension)
            }

            // Only the selected dimension's shelves are mounted, so unselected dimensions
            // trigger zero network requests until tapped.
            PageSectionStack(spacing: isCompactPhone ? 22 : HomeLayout.sectionSpacing) {
                ForEach(activeCategories) { category in
                    ExploreCategoryShelf(
                        category: category,
                        cardWidth: shelfCardWidth,
                        rows: shelfRows,
                        cornerRadius: shelfCornerRadius
                    )
                    .pageSection(kind: "explore-category", estimatedHeight: isCompactPhone ? 240 : 480)
                }
            }
            .id(activeDimension)
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sectionWidth = $0 }
        #endif
        .task(id: ExploreCatalog.providers) { await catalog.load() }
    }

    private func dimensionBar(dimensions: [ExploreDimension], active: ExploreDimension) -> some View {
        ScenePreservingScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(dimensions) { dimension in
                    let isSelected = dimension == active
                    Button {
                        withAnimation(AppAnimation.quick) {
                            selectedDimension = dimension
                        }
                    } label: {
                        Text(dimension.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? AnyShapeStyle(.background) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                            .padding(.horizontal, 15)
                            .frame(minWidth: 52, minHeight: 34)
                            .background {
                                if isSelected {
                                    Capsule().fill(.primary)
                                }
                            }
                            .modifier(ExploreChipGlassModifier(isSelected: isSelected))
                    }
                    .buttonStyle(.pressable)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, phoneLayout.contentInset)
        }
        .aboveHorizontalScroller()
    }
}

private struct ExploreChipGlassModifier: ViewModifier {
    let isSelected: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isSelected {
            content.contentShape(Capsule())
        } else {
            content.libraryGlass(in: Capsule())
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
    let cardWidth: CGFloat
    let rows: Int
    let cornerRadius: CGFloat
    private var phoneLayout = PhonePageLayout()
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var model: ExploreCategoryModel

    init(category: ExploreCategory, cardWidth: CGFloat, rows: Int, cornerRadius: CGFloat) {
        self.category = category
        self.cardWidth = cardWidth
        self.rows = rows
        self.cornerRadius = cornerRadius
        model = .shared(category.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: rows == 1 ? 12 : HomeLayout.headerSpacing) {
            SectionHeader(title: LocalizedStringKey(category.title), action: {
                openDestination(.exploreCategory(category.title))
            })
                .frame(maxWidth: .infinity, minHeight: rows == 1 ? nil : HomeLayout.headerHeight, alignment: .leading)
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
                HomeCoverShelf(items: model.items, loading: pageLoading, cardWidth: cardWidth, rows: rows) { item in
                    NavigationLink(value: Destination.playlist(item.playlist.id)) {
                        PlaylistCoverCard(playlist: item.playlist,
                                          size: cardWidth,
                                          cornerRadius: cornerRadius, badge: item.provider) {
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
        let category = catalog.category(titled: title) ?? ExploreCategory(title: title, dimension: .more, sources: [])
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
