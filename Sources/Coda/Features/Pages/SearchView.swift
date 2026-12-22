import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    static func supports(_ tab: Tab, provider: MusicProvider) -> Bool {
        switch tab {
        case .all: return true
        case .songs: return provider.supports(.searchSongs)
        case .artists: return provider.supports(.searchArtists)
        case .albums: return provider.supports(.searchAlbums)
        case .playlists: return provider.supports(.searchPlaylists)
        }
    }

    private func searchSupported(_ keyword: String, _ type: SearchKind, _ limit: Int, _ offset: Int) async throws -> SearchPage {
        let feature: MusicServiceFeature
        switch type { case .songs: feature = .searchSongs; case .artists: feature = .searchArtists; case .albums: feature = .searchAlbums; case .playlists: feature = .searchPlaylists }
        guard supports(feature) else {
            return .init(songs: nil, albums: nil, artists: nil, playlists: nil, songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
        }
        return try await search(keyword, type, limit, offset)
    }

    private struct CardPage {
        var offset: Int
        var hasMore: Bool
    }

    private struct Snapshot {
        let songs: [Track]
        let artists: [ArtistSummary]
        let albums: [AlbumSummary]
        let playlists: [PlaylistSummary]
        let songOffset: Int
        let hasMoreSongs: Bool
        let cardPages: [Tab: CardPage]
    }
    private var snapshots: [Tab: Snapshot] = [:]
    private var generation = UUID()
    @Published var errorMessage: String?
    var query: String
    @Published var tab: Tab = .all
    @Published var songs: [Track] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
    @Published var isLoading = false
    @Published var loadedTabs: Set<Tab> = []

    typealias Loader = (String, SearchKind, Int, Int) async throws -> SearchPage
    @Published private(set) var isLoadingMoreSongs = false
    @Published private(set) var hasMoreSongs = false
    @Published private(set) var songPageError: String?
    private var songOffset = 0
    private var cardPages: [Tab: CardPage] = [:]
    @Published private var loadingCards: Set<Tab> = []
    @Published private var cardErrors: [Tab: String] = [:]
    private let search: Loader
    private let supports: @MainActor (MusicServiceFeature) -> Bool

    init(query: String, supports: @escaping @MainActor (MusicServiceFeature) -> Bool = { MusicProviderContext.shared.current.supports($0) },
         search: @escaping Loader = { try await MusicLibrary.search($0, type: $1, limit: $2, offset: $3) }) {
        self.query = query
        self.supports = supports
        self.search = search
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        reset()
    }

    /// Forgets every result of the current query.
    func reset() {
        generation = UUID()
        isLoading = false
        errorMessage = nil
        isLoadingMoreSongs = false
        hasMoreSongs = false
        songPageError = nil
        songOffset = 0
        cardPages = [:]
        loadingCards = []
        cardErrors = [:]
        loadedTabs.removeAll()
        snapshots = [:]
        songs = []
        artists = []
        albums = []
        playlists = []
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isLoadingMoreSongs = false
        songPageError = nil
        loadingCards = []
        cardErrors = [:]
        if let saved = snapshots[tab] {
            generation = UUID(); isLoading = false; errorMessage = nil
            songs = saved.songs; artists = saved.artists
            albums = saved.albums; playlists = saved.playlists
            songOffset = saved.songOffset; hasMoreSongs = saved.hasMoreSongs
            cardPages = saved.cardPages
            return
        }
        let request = UUID()
        generation = request
        isLoading = true
        errorMessage = nil
        defer { if generation == request { isLoading = false } }
        do {
            switch tab {
            case .all:
                // Publish each kind as it lands instead of holding the
                // whole page behind the slowest card row; one kind
                // failing no longer blanks the others. The error is
                // surfaced only when nothing arrived at all.
                // Lock-protected: appended from the continuation closure,
                // cancelled from the (nonisolated) cancellation handler.
                final class TaskBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var tasks: [Task<Void, Never>] = []
                    func add(_ task: Task<Void, Never>) { lock.withLock { tasks.append(task) } }
                    func cancelAll() { lock.withLock { tasks }.forEach { $0.cancel() } }
                }
                // Shared landing state, touched only on the main actor.
                @MainActor final class Landing {
                    var remaining = 4
                    var anyArrived = false
                    var songsError: Error?
                }
                let box = TaskBox()
                let landing = Landing()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        func launch(_ kindTab: Tab, _ type: SearchKind, _ limit: Int) {
                            // @MainActor: the continuation closure is
                            // nonisolated, so the task would not inherit
                            // the view model's isolation on its own.
                            box.add(Task { @MainActor in
                                do {
                                    let result = try await self.searchSupported(trimmed, type, limit, 0)
                                    if !Task.isCancelled, self.generation == request,
                                       self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                                        landing.anyArrived = true
                                        switch kindTab {
                                        case .songs:
                                            self.updateSongPage(result, limit: limit)
                                            self.songs = result.songs ?? []
                                        case .artists:
                                            self.updateCardPage(.artists, count: result.artists?.count ?? 0, total: result.artistCount, limit: limit)
                                            self.artists = result.artists ?? []
                                        case .albums:
                                            self.updateCardPage(.albums, count: result.albums?.count ?? 0, total: result.albumCount, limit: limit)
                                            self.albums = result.albums ?? []
                                        default:
                                            self.updateCardPage(.playlists, count: result.playlists?.count ?? 0, total: result.playlistCount, limit: limit)
                                            self.playlists = result.playlists ?? []
                                        }
                                    }
                                } catch {
                                    if kindTab == .songs { landing.songsError = error }
                                }
                                landing.remaining -= 1
                                if landing.remaining == 0 { done.resume() }
                            })
                        }
                        launch(.songs, .songs, 28)
                        launch(.artists, .artists, 10)
                        launch(.albums, .albums, 10)
                        launch(.playlists, .playlists, 10)
                    }
                } onCancel: {
                    box.cancelAll()
                }
                guard !Task.isCancelled, generation == request, query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                if !landing.anyArrived, let songsError = landing.songsError { throw songsError }
            default:
                let type: SearchKind
                switch tab {
                case .songs: type = .songs
                case .artists: type = .artists
                case .albums: type = .albums
                default: type = .playlists
                }
                let result = try await search(trimmed, type, tab == .songs ? 100 : 50, 0)
                guard !Task.isCancelled, generation == request else { return }
                switch tab {
                case .songs:
                    songs = result.songs ?? []
                    updateSongPage(result, limit: 100)
                case .artists:
                    artists = result.artists ?? []
                    updateCardPage(tab, count: artists.count, total: result.artistCount, limit: 50)
                case .albums:
                    albums = result.albums ?? []
                    updateCardPage(tab, count: albums.count, total: result.albumCount, limit: 50)
                default:
                    playlists = result.playlists ?? []
                    updateCardPage(tab, count: playlists.count, total: result.playlistCount, limit: 50)
                }
            }
            snapshots[tab] = Snapshot(songs: songs, artists: artists, albums: albums, playlists: playlists, songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages)
            loadedTabs.insert(tab)
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func updateSongPage(_ result: SearchPage, limit: Int) {
        let count = result.songs?.count ?? 0
        songOffset = count
        hasMoreSongs = count == limit && (result.songCount.map { count < $0 } ?? true)
    }

    func loadMoreSongs() async {
        let activeTab = tab
        guard activeTab == .all || activeTab == .songs,
              loadedTabs.contains(activeTab), hasMoreSongs, !isLoading, !isLoadingMoreSongs else { return }
        let request = generation
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = songOffset
        let limit = activeTab == .all ? 28 : 100
        isLoadingMoreSongs = true
        songPageError = nil
        defer { if generation == request { isLoadingMoreSongs = false } }
        do {
            let result = try await search(keyword, .songs, limit, offset)
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            let page = result.songs ?? []
            var seen = Set(songs.map(\.id))
            let additions = page.filter { seen.insert($0.id).inserted }
            songs.append(contentsOf: additions)
            songOffset += page.count
            hasMoreSongs = !additions.isEmpty && page.count == limit
                && (result.songCount.map { songOffset < $0 } ?? true)
            snapshots[activeTab] = Snapshot(songs: songs, artists: artists, albums: albums,
                playlists: playlists, songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages)
        } catch {
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            songPageError = error.localizedDescription
        }
    }

    private func updateCardPage(_ kind: Tab, count: Int, total: Int?, limit: Int) {
        cardPages[kind] = CardPage(offset: count,
            hasMore: count == limit && (total.map { count < $0 } ?? true))
    }

    func horizontalLoading(for kind: Tab) -> HorizontalPageLoading {
        .init(hasMore: cardPages[kind]?.hasMore ?? false,
              isLoading: loadingCards.contains(kind), error: cardErrors[kind],
              loadMore: { [weak self] in await self?.loadMoreCards(kind) }, revision: cardPages[kind]?.offset ?? 0)
    }

    func loadMoreCards(_ kind: Tab) async {
        let activeTab = tab
        guard [.artists, .albums, .playlists].contains(kind),
              activeTab == .all || activeTab == kind,
              loadedTabs.contains(activeTab), !isLoading, !loadingCards.contains(kind),
              let page = cardPages[kind], page.hasMore else { return }
        let request = generation
        let limit = activeTab == .all ? 10 : 50
        let type: SearchKind = kind == .artists ? .artists : kind == .albums ? .albums : .playlists
        loadingCards.insert(kind)
        cardErrors[kind] = nil
        defer { if generation == request { loadingCards.remove(kind) } }
        do {
            let result = try await search(query.trimmingCharacters(in: .whitespacesAndNewlines), type, limit, page.offset)
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            let count: Int
            let total: Int?
            let added: Int
            switch kind {
            case .artists:
                count = result.artists?.count ?? 0; total = result.artistCount
                added = Self.appendUnique(result.artists ?? [], to: &artists)
            case .albums:
                count = result.albums?.count ?? 0; total = result.albumCount
                added = Self.appendUnique(result.albums ?? [], to: &albums)
            default:
                count = result.playlists?.count ?? 0; total = result.playlistCount
                added = Self.appendUnique(result.playlists ?? [], to: &playlists)
            }
            let offset = page.offset + count
            cardPages[kind] = CardPage(offset: offset,
                hasMore: added > 0 && count == limit && (total.map { offset < $0 } ?? true))
            snapshots[activeTab] = Snapshot(songs: songs, artists: artists, albums: albums,
                playlists: playlists, songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages)
        } catch {
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            cardErrors[kind] = error.localizedDescription
        }
    }

    private static func appendUnique<Item: Identifiable>(_ page: [Item], to items: inout [Item]) -> Int {
        var seen = Set(items.map(\.id))
        let additions = page.filter { seen.insert($0.id).inserted }
        items += additions
        return additions.count
    }

}

/// The models behind the search page: one for the active platform, or one for
/// the merged results and one per platform while aggregating.
@MainActor
final class SearchSession: ObservableObject {
    enum Scope: Hashable {
        case all
        case platform(MusicProvider)

        var title: String {
            switch self {
            case .all: return String(localized: "综合")
            case .platform(let provider): return provider.shortName
            }
        }
    }

    @Published var scope: Scope = .all
    let aggregate = AggregateSearch()
    private let single: SearchViewModel
    private let merged: SearchViewModel
    private var platforms: [MusicProvider: SearchViewModel] = [:]
    private var query: String

    init(query: String) {
        self.query = query
        single = SearchViewModel(query: query)
        let aggregate = aggregate
        merged = SearchViewModel(query: query, supports: { feature in
            AggregateMode.shared.searchProviders.contains { $0.supports(feature) }
        }, search: { try await aggregate.search($0, $1, $2, $3) })
    }

    func model(aggregating: Bool) -> SearchViewModel {
        guard aggregating else { return single }
        guard case .platform(let provider) = scope else { return merged }
        if let model = platforms[provider] { return model }
        let model = SearchViewModel(query: query, supports: { provider.supports($0) }, search: { keyword, type, limit, offset in
            try await AggregateSearch.request(provider, keyword, type, limit, offset)
        })
        platforms[provider] = model
        return model
    }

    func setQuery(_ newQuery: String) {
        query = newQuery
        for model in [single, merged] + platforms.values { model.setQuery(newQuery) }
    }

    /// The platform order changed: every merged result may be out of date.
    func platformsChanged(to providers: [MusicProvider]) {
        if case .platform(let provider) = scope, !providers.contains(provider) { scope = .all }
        platforms = platforms.filter { providers.contains($0.key) }
        retryMerged()
    }

    func retryMerged() {
        aggregate.reset()
        merged.reset()
    }
}

struct SearchView: View {
    private var phoneLayout = PhonePageLayout()
    @StateObject private var session: SearchSession
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var searchHistory = SearchHistoryStore.shared
    @State private var confirmingClearHistory = false
    @EnvironmentObject private var account: AccountStore
    @State private var searchText: String = ""
    /// The trimmed term whose results are shown, or nil while the field is
    /// still being edited (suggestions only). Typing never searches: only
    /// submitting the field or tapping a suggestion sets this.
    @State private var submittedQuery: String?
    /// The submitted term already written to history, so the field's own
    /// submit and the `.search` submit firing for one key press record once.
    @State private var recordedSubmittedQuery: String?
    @State private var searchKeywords: [String] = []
    @FocusState private var searchFocused: Bool
    @Binding private var focusRequested: Bool

    init(query: String, focusRequested: Binding<Bool> = .constant(false)) {
        _focusRequested = focusRequested
        _session = StateObject(wrappedValue: SearchSession(query: query))
        _searchText = State(initialValue: query)
        // A deep link (Destination.search) lands on its results at once;
        // the empty tab roots start unsubmitted. Neither records history
        // until the user actually submits.
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        _submittedQuery = State(initialValue: trimmed.isEmpty ? nil : trimmed)
    }

    var body: some View {
        searchPage
        .onSubmit(of: .search) {
            submitSearch(searchText)
        }
        .onChange(of: searchText) { newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                // Clearing the field releases every model's results.
                submittedQuery = nil
                recordedSubmittedQuery = nil
                session.setQuery("")
            } else if let submittedQuery, trimmed != submittedQuery {
                // Editing a submitted term returns to suggestions. The
                // models keep the old results until the next submission
                // replaces them (or the field is cleared).
                self.submittedQuery = nil
                recordedSubmittedQuery = nil
            }
        }
        .appTabRootNavigationTitle(searchText.isEmpty
                                ? String(localized: "搜索")
                                : String(localized: "搜索：\(searchText)"))
        .onChange(of: mode.searchProviders) { session.platformsChanged(to: $0) }
        .task(id: "\(MusicProviderContext.shared.current.rawValue):keywords:\(searchText.trimmingCharacters(in: .whitespacesAndNewlines)):\(submittedQuery ?? "")") {
            searchKeywords = []
            // Suggestions are only listed while editing; a submitted term
            // needs none until it is edited again.
            guard submittedQuery == nil else { return }
            let provider = MusicProviderContext.shared.current
            let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard provider.supports(.searchSuggestions) else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let items = try await SearchKeywords.load(provider: provider, keyword: keyword)
                guard !Task.isCancelled, keyword == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
                searchKeywords = Array(items.filter { $0 != keyword }.prefix(8))
            } catch { }
        }
    }

    @ViewBuilder
    private var searchPage: some View {
        if phoneLayout.isEnabled {
            // The field scrolls with the page instead of living in the tab bar.
            searchContent
        } else {
            #if os(iOS)
            searchContent
            #else
            VStack(spacing: 0) {
                inlineSearchField
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .pageHeaderTopPadding(8)
                    .padding(.bottom, Theme.Spacing.component)
                searchContent
            }
            #endif
        }
    }

    private var inlineSearchField: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌手、专辑、歌单", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                #if os(iOS)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .onSubmit {
                    // The inline field is a plain TextField, so its submit
                    // may not reach the .search handler above; submitting
                    // twice for one key press records history only once.
                    submitSearch(searchText)
                }
                .accessibilityLabel("搜索歌曲、歌手、专辑、歌单")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.leading, Theme.Spacing.component)
        .padding(.trailing, searchText.isEmpty ? 16 : 4)
        #if os(iOS)
        .frame(minHeight: 46)
        .libraryGlass(in: Capsule())
        #else
        .frame(minHeight: 48)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("iPadSearchBar")
        .task(id: focusRequested) {
            guard focusRequested else { return }
            // Only a sidebar click requests focus. Consume it once the field is
            // visible so returning from a pushed destination cannot replay it.
            await Task.yield()
            guard !Task.isCancelled, focusRequested else { return }
            focusRequested = false
            #if os(macOS)
            // On iPad, opening Explore must not raise the keyboard; the field
            // focuses only when tapped.
            searchFocused = true
            #endif
        }
        .onDisappear { searchFocused = false }
    }

    @ViewBuilder
    private var searchContent: some View {
        mixedResults
    }

    private var mixedResults: some View {
        ScenePreservingScrollView {
            #if os(iOS)
            let stackSpacing: CGFloat = phoneLayout.isEnabled ? 18 : Theme.Spacing.section
            #else
            let stackSpacing: CGFloat = Theme.Spacing.section
            #endif
            VStack(alignment: .leading, spacing: stackSpacing) {
                #if os(iOS)
                AppTabRootTitleHeader(pageGapBelow: stackSpacing + 6)
                if UIDevice.current.userInterfaceIdiom == .pad || phoneLayout.isEnabled {
                    inlineSearchField
                        .padding(.horizontal, phoneLayout.contentInset)
                        .pageHeaderTopPadding(8)
                        .aboveHorizontalScroller()
                }
                #else
                if phoneLayout.isEnabled {
                    inlineSearchField
                        .padding(.horizontal, phoneLayout.contentInset)
                        .pageHeaderTopPadding(8)
                        .aboveHorizontalScroller()
                }
                #endif
                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   MusicProviderContext.shared.current.supports(.searchSuggestions) {
                    // Hot words only while the field is empty; typing swaps
                    // the chips for the vertical suggestion list below.
                    keywordChips
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("searchKeywordChips")
                        .accessibilityLabel("热搜")
                        .accessibilityHidden(searchKeywords.isEmpty)
                }
                if let submittedQuery {
                    let aggregating = !mode.searchProviders.isEmpty
                    let model = session.model(aggregating: aggregating)
                    if aggregating { scopePicker } else { SearchTabPicker(model: model) }
                    SearchResultsView(model: model, query: submittedQuery,
                                      merged: aggregating && session.scope == .all ? session : nil,
                                      providers: mode.searchProviders,
                                      source: resultsSource(aggregating: aggregating))
                        .id(aggregating ? session.scope.title : "")
                        .contentCrossfade(on: session.scope)
                } else if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    suggestionList
                } else {
                    if !searchHistory.terms.isEmpty {
                        searchHistorySection
                    }
                    let chartProviders = mode.browsingProviders.isEmpty
                        ? [MusicProviderContext.shared.current]
                        : mode.browsingProviders
                    if chartProviders.contains(where: { $0.supports(.toplists) }) {
                        ExploreToplists(providers: chartProviders)
                    }
                }
                PlayerClearanceSpacer()
            }
            .appTabRootTitleLift()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Shared scrolling gives the row room for a finger's contact radius on
    /// iPadOS 16; the minimum width and spacing keep one finger contact from
    /// also covering the neighbouring chip, which iOS 16 resolves as no tap.
    /// The row always keeps one chip's height, so loading or clearing the
    /// keywords never shifts the content below it.
    private var keywordChips: some View {
        ZStack(alignment: .leading) {
            // An invisible chip sizes the row while no keywords are shown.
            #if os(iOS)
            Text("热搜")
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 14)
                .frame(minWidth: 52, minHeight: 34)
                .hidden()
            #else
            Button("热搜") {}.buttonStyle(.bordered).hidden()
            #endif
            ScenePreservingScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(searchKeywords, id: \.self) { keyword in
                        #if os(iOS)
                        Button { applyKeyword(keyword) } label: {
                            Text(keyword)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 14)
                                .frame(minWidth: 52, minHeight: 34)
                                .libraryGlass(in: Capsule())
                        }
                        .buttonStyle(.pressable)
                        #else
                        Button { applyKeyword(keyword) } label: {
                            Text(keyword).frame(minWidth: 52)
                        }
                        .buttonStyle(.bordered)
                        #endif
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeOut(duration: 0.2), value: searchKeywords)
    }

    private func resultsSource(aggregating: Bool) -> SearchKindRoute.Source {
        guard aggregating else { return .current }
        if case .platform(let provider) = session.scope { return .platform(provider) }
        return .merged
    }

    /// While editing, only suggestions are listed: the typed term itself
    /// first, then history terms it prefixes, then the platform's
    /// suggestions. Tapping a row (or the keyboard's search key) submits.
    private var suggestionList: some View {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let historyMatches = Array(searchHistory.terms.filter { term in
            term.caseInsensitiveCompare(keyword) != .orderedSame
                && term.lowercased().hasPrefix(keyword.lowercased())
        }.prefix(4))
        let suggestions = Array(searchKeywords.filter { suggestion in
            !historyMatches.contains { $0.caseInsensitiveCompare(suggestion) == .orderedSame }
        }.prefix(max(0, 8 - historyMatches.count)))
        return VStack(alignment: .leading, spacing: 0) {
            suggestionRow(icon: "magnifyingglass", title: "搜索“\(keyword)”") {
                submitSearch(searchText)
            }
            ForEach(historyMatches, id: \.self) { term in
                Divider().padding(.leading, Theme.Layout.contentInset + 28)
                suggestionRow(icon: "clock", title: term) { submitSearch(term) }
            }
            ForEach(suggestions, id: \.self) { suggestion in
                Divider().padding(.leading, Theme.Layout.contentInset + 28)
                suggestionRow(icon: "magnifyingglass", title: suggestion) { submitSearch(suggestion) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("searchSuggestions")
        .accessibilityLabel("搜索建议")
    }

    private func suggestionRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.control) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(Theme.Typography.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(title)
    }

    /// The one way a search starts: the keyboard's search key, a
    /// suggestion/history/hot-word tap. History is recorded once per
    /// submission, however many submit handlers fire for it.
    private func submitSearch(_ raw: String) {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        // End text input before replacing the query: an active iPad input
        // session can otherwise keep its own text and swallow the tap.
        searchFocused = false
        if recordedSubmittedQuery != keyword {
            searchHistory.record(keyword)
            recordedSubmittedQuery = keyword
        }
        // Set the submission before the text, so the text change cannot
        // read as an edit of the term being submitted.
        submittedQuery = keyword
        if searchText != raw { searchText = raw }
        session.setQuery(keyword)
    }

    private func applyKeyword(_ keyword: String) {
        submitSearch(keyword)
    }

    /// Recent terms above the toplists while the query is empty. Chips
    /// mirror `keywordChips`: bordered buttons in a horizontal scroller,
    /// with an inline xmark (plus a context menu) to drop a single term.
    private var searchHistorySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack {
                Text("搜索记录")
                    .font(Theme.Typography.body.weight(.semibold))
                Spacer()
                Button("清空") { confirmingClearHistory = true }
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            ScenePreservingScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(searchHistory.terms, id: \.self) { term in
                        historyChip(term)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
        .animation(.easeOut(duration: 0.2), value: searchHistory.terms)
        .confirmationDialog("清空全部搜索记录？", isPresented: $confirmingClearHistory,
                            titleVisibility: .visible) {
            Button("清空", role: .destructive) { searchHistory.clear() }
            Button("取消", role: .cancel) {}
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("searchHistorySection")
    }

    private func historyChip(_ term: String) -> some View {
        // The hidden xmark reserves room inside the bordered button; the
        // visible delete button overlays it so the two taps stay separate
        // while the chip keeps the exact hot-search chip styling.
        Button { applyKeyword(term) } label: {
            HStack(spacing: Theme.Spacing.small) {
                Text(term)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .hidden()
            }
            .frame(minWidth: 52)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(term)
        .overlay(alignment: .trailing) {
            Button { searchHistory.remove(term) } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 2)
            .accessibilityLabel("删除搜索记录 \(term)")
        }
        .contextMenu {
            Button(role: .destructive) { searchHistory.remove(term) } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private var scopePicker: some View {
        Picker("", selection: $session.scope) {
            Text("综合").tag(SearchSession.Scope.all)
            ForEach(mode.searchProviders) { provider in
                Text(provider.shortName).tag(SearchSession.Scope.platform(provider))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
        .accessibilityIdentifier("searchScopePicker")
    }
}

private struct SearchTabPicker: View {
    @ObservedObject var model: SearchViewModel

    var body: some View {
        Picker("", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases.filter { SearchViewModel.supports($0, provider: MusicProviderContext.shared.current) }) { tab in
                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}

/// One kind of search result in full, pushed from a section title of the
/// mixed results so the back button returns to them.
struct SearchKindRoute: Hashable {
    enum Source: Hashable {
        /// The active platform outside aggregate mode.
        case current
        /// Every searched platform merged.
        case merged
        case platform(MusicProvider)
    }

    let query: String
    let kind: SearchViewModel.Tab
    let source: Source
}

struct SearchKindView: View {
    let route: SearchKindRoute
    @StateObject private var session: SearchSession
    @ObservedObject private var mode = AggregateMode.shared

    init(route: SearchKindRoute) {
        self.route = route
        _session = StateObject(wrappedValue: Self.makeSession(route))
    }

    private static func makeSession(_ route: SearchKindRoute) -> SearchSession {
        let session = SearchSession(query: route.query)
        if case .platform(let provider) = route.source { session.scope = .platform(provider) }
        session.model(aggregating: route.source != .current).tab = route.kind
        return session
    }

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SearchResultsView(model: session.model(aggregating: route.source != .current),
                                  query: route.query,
                                  merged: route.source == .merged ? session : nil,
                                  providers: mode.searchProviders,
                                  source: route.source)
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.contentInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(LocalizedStringKey(route.kind.rawValue))
    }
}

/// One scope's results: every kind side by side, or one kind in full.
private struct SearchResultsView: View {
    @ObservedObject var model: SearchViewModel
    let query: String
    /// Set for the merged results of every platform.
    let merged: SearchSession?
    let providers: [MusicProvider]
    /// Where a section title's full list loads its results from.
    let source: SearchKindRoute.Source
    private var phoneLayout = PhonePageLayout()
    @ObservedObject private var aggregate: AggregateSearch
    @Environment(\.openDestination) private var openDestination

    init(model: SearchViewModel, query: String, merged: SearchSession?, providers: [MusicProvider],
         source: SearchKindRoute.Source) {
        self.model = model
        self.query = query
        self.merged = merged
        self.providers = providers
        self.source = source
        _aggregate = ObservedObject(wrappedValue: merged?.aggregate ?? Self.unused)
    }

    private static let unused = AggregateSearch()

    private struct LoadKey: Hashable {
        let tab: SearchViewModel.Tab
        let query: String
        let providers: [MusicProvider]
    }

    /// Nothing is known yet: the request itself shows the skeleton.
    private var isPending: Bool {
        currentEmpty && model.errorMessage == nil && (model.isLoading || !model.loadedTabs.contains(model.tab))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: model.tab == .all ? HomeLayout.sectionSpacing : 0) {
            if merged != nil, !aggregate.failedProviders.isEmpty, model.errorMessage == nil { failureNotice }
            if let error = model.errorMessage {
                ErrorStateView(message: error) { Task { await model.load(tab: model.tab) } }
                    .frame(minHeight: 300)
            } else if isPending {
                if model.tab == .all || model.tab == .songs {
                    VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                        if model.tab == .all { songsHeader }
                        MusicLibraryLoadingView(rowsPerColumn: model.tab == .all ? SearchLayout.songRows : 7,
                                                scrollsHorizontally: model.tab == .all, showsHorizontalPanel: false)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                }
            } else {
                tabContent
            }
        }
        .environment(\.denseTrackRows, model.tab == .all)
        .environment(\.trackVersions, merged == nil ? [:] : aggregate.versions.songs)
        .environment(\.showsTrackPlatformMarks, false)
        .contentCrossfade(on: model.tab)
        .loadingCrossfade(isPending)
        // The query only changes on submission, so load at once: no
        // typing debounce to wait out. A loaded tab restores its snapshot.
        .task(id: LoadKey(tab: model.tab, query: query, providers: merged == nil ? [] : providers)) {
            await model.load(tab: model.tab)
        }
    }

    private var failureNotice: some View {
        let names = providers.filter(aggregate.failedProviders.contains).map(\.shortName).joined(separator: "、")
        return HStack(spacing: Theme.Spacing.control) {
            Text("\(names)搜索失败").foregroundStyle(.secondary)
            Button("重试") {
                merged?.retryMerged()
                Task { await model.load(tab: model.tab) }
            }
        }
        .font(Theme.Typography.secondary)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var songsHeader: some View {
        SectionHeader(title: "单曲") { showAll(.songs) }
            .frame(minHeight: HomeLayout.songHeaderHeight)
            .padding(.horizontal, Theme.Layout.contentInset)
    }

    /// A section title opens that kind's full list as its own page.
    private func showAll(_ kind: SearchViewModel.Tab) {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        openDestination(.searchKind(SearchKindRoute(query: keyword, kind: kind, source: source)))
    }

    private var currentEmpty: Bool {
        switch model.tab {
        case .all: return model.songs.isEmpty && model.artists.isEmpty && model.albums.isEmpty && model.playlists.isEmpty
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    @ViewBuilder
    private func songResults(_ tracks: [Track]) -> some View {
        MusicTrackPanel(tracks: tracks, onLastTrackAppear: requestMoreSongs, tapAction: .insertPlay)
    }

    private func requestMoreSongs() {
        guard model.songPageError == nil else { return }
        Task { await model.loadMoreSongs() }
    }

    @ViewBuilder
    private var songPageFooter: some View {
        if model.isLoadingMoreSongs, model.tab == .songs {
            MusicLibraryLoadingView(rowsPerColumn: 2)
        } else if model.songPageError != nil {
            Button("加载更多失败，点击重试") {
                Task { await model.loadMoreSongs() }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                    songsHeader
                    MusicTrackPanel(tracks: model.songs, scrollsHorizontally: true,
                                    horizontalRowLimit: SearchLayout.songRows,
                                    showsHorizontalPanel: false,
                                    horizontalLoading: .init(hasMore: model.hasMoreSongs,
                                        isLoading: model.isLoadingMoreSongs, error: model.songPageError,
                                        loadMore: { await model.loadMoreSongs() }),
                                    showsRowSeparators: false, tapAction: .insertPlay)
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { showAll(.artists) },
                      itemCount: model.artists.count, resetKey: model.artists.first?.id,
                      loading: model.horizontalLoading(for: .artists), cornerRadius: SearchLayout.artistSize / 2, cardWidth: SearchLayout.artistSize, cardKind: .artist) { visibleCount in
                    artistCards(model.artists.prefix(visibleCount))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", seeAll: { showAll(.albums) },
                      itemCount: model.albums.count, resetKey: model.albums.first?.id,
                      loading: model.horizontalLoading(for: .albums)) { visibleCount in
                    albumCards(model.albums.prefix(visibleCount))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", seeAll: { showAll(.playlists) },
                      itemCount: model.playlists.count, resetKey: model.playlists.first?.id,
                      loading: model.horizontalLoading(for: .playlists), cardKind: .coverTitleOnly) { visibleCount in
                    playlistCards(model.playlists.prefix(visibleCount))
                }
            }
            if currentEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        case .songs:
            songResults(model.songs)
            songPageFooter
        case .artists:
            CardGrid(minWidth: 140, fixedColumnWidth: false) {
                artistCards(model.artists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .albums:
            CardGrid {
                albumCards(model.albums)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .playlists:
            CardGrid {
                playlistCards(model.playlists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistCards(_ items: some Collection<ArtistSummary>) -> some View {
        ForEach(Array(items)) { artist in
            // Use the shared route so pushed pages receive iPad clearance,
            // the back row, and navigation-path lifecycle handling.
            NavigationLink(value: Destination.artist(artist.id)) {
                VStack(spacing: Theme.Spacing.small) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                        .frame(width: SearchLayout.artistSize, height: SearchLayout.artistSize)
                        .clipShape(Circle())
                    Text(artist.name)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: SearchLayout.artistSize)
            }
            .buttonStyle(.cardPress)
            .contextMenu { versionMenu(aggregate.versions.artists[artist.id]) { .artist($0.id) } }
        }
    }

    private func albumCards(_ items: some Collection<AlbumSummary>) -> some View {
        ForEach(Array(items)) { album in
            NavigationLink(value: Destination.album(album.id)) {
                CoverCardBody(
                    coverURL: album.picUrl?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName
                )
            }
            .buttonStyle(.cardPress)
            .contextMenu { versionMenu(aggregate.versions.albums[album.id]) { .album($0.id) } }
        }
    }

    private func playlistCards(_ items: some Collection<PlaylistSummary>) -> some View {
        ForEach(Array(items)) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id)) {
                PlaylistCoverCard(playlist: playlist, badge: merged == nil ? nil : PlatformCatalogStore.shared.provider(ofID: playlist.id))
            }
            .buttonStyle(.cardPress)
        }
    }

    @ViewBuilder
    private func versionMenu<Item>(_ hits: [AggregateSearch.Hit<Item>]?,
                                   destination: @escaping (Item) -> Destination) -> some View {
        if merged != nil, let hits, hits.count > 1 {
            ForEach(hits, id: \.provider) { hit in
                Button("在\(hit.provider.name)中查看") { openDestination(destination(hit.item)) }
            }
        }
    }
}

private enum SearchLayout {
    static let songRows = 5
    static let artistSize: CGFloat = 128
}
