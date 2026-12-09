import Combine
import Foundation

/// Where one platform keeps one kind of playlist.
enum ExploreFeed: Hashable {
    case recommended, highQuality, radios
    case netease(String), qq(Int), kugou(KugouMusicAPI.PlaylistSort), bodian(Int)
}

/// One kind of playlist, gathered from every platform that offers it.
struct ExploreCategory: Identifiable, Equatable {
    struct Source: Hashable {
        let provider: MusicProvider
        let feed: ExploreFeed
    }

    let title: String
    var sources: [Source]
    var id: String { title }

    private static let neteaseStyles = [
        "华语", "流行", "摇滚", "民谣", "电子", "轻音乐", "说唱", "爵士", "古典",
        "影视原声", "ACG", "古风", "怀旧", "治愈", "放松", "伤感", "快乐",
        "学习", "工作", "运动", "驾车", "夜晚",
    ]

    /// Platforms name the same kind differently; the shelf uses one name for all.
    private static let aliases = [
        "国语": "华语", "电音": "电子", "嘻哈": "说唱", "动漫": "ACG", "老歌": "怀旧", "官方歌单": "官方",
    ]

    /// `qqCategories` come from the server; they join existing shelves or follow them.
    static func all(of providers: [MusicProvider], qqCategories: [QQMusicCatalogOption] = [],
                    signedInProviders: Set<MusicProvider> = Set(MusicProvider.allCases)) -> [ExploreCategory] {
        var result: [ExploreCategory] = []
        func add(_ title: String, _ provider: MusicProvider, _ feed: ExploreFeed) {
            let title = aliases[title] ?? title
            let source = Source(provider: provider, feed: feed)
            if let index = result.firstIndex(where: { $0.title == title }) {
                // Two of one platform's kinds may share a name here; the first one stands.
                if !result[index].sources.contains(where: { $0.provider == provider }) { result[index].sources.append(source) }
            } else {
                result.append(.init(title: title, sources: [source]))
            }
        }
        for provider in providers {
            add("推荐歌单", provider, provider == .kugou ? .kugou(.recommended) : .recommended)
        }
        if providers.contains(.qq), signedInProviders.contains(.qq) {
            add("电台", .qq, .radios)
        }
        if providers.contains(.qishui) {
            add("电台", .qishui, .radios)
        }
        if providers.contains(.netease) {
            add("热门歌单", .netease, .netease("全部"))
        }
        if providers.contains(.kugou) {
            add("热门歌单", .kugou, .kugou(.hottest))
        }
        if providers.contains(.netease) {
            add("精品歌单", .netease, .highQuality)
            add("官方", .netease, .netease("官方"))
        }
        if providers.contains(.kugou) {
            add("最新", .kugou, .kugou(.newest))
            add("热藏", .kugou, .kugou(.mostCollected))
            add("飙升", .kugou, .kugou(.rising))
        }
        if providers.contains(.netease) {
            for style in neteaseStyles { add(style, .netease, .netease(style)) }
        }
        if providers.contains(.bodian) {
            for category in BodianMusicAPI.playlistCategories { add(category.name, .bodian, .bodian(category.id)) }
        }
        if providers.contains(.qq) {
            for category in qqCategories { add(category.name, .qq, .qq(category.id)) }
        }
        return result.map { category in
            var category = category
            category.sources.sort { order(of: $0.provider, in: providers) < order(of: $1.provider, in: providers) }
            return category
        }
    }

    private static func order(of provider: MusicProvider, in providers: [MusicProvider]) -> Int {
        providers.firstIndex(of: provider) ?? providers.count
    }
}

/// The categories of the aggregated platforms. QQ lists its own on request.
@MainActor
final class ExploreCatalog: ObservableObject {
    static let shared = ExploreCatalog()
    @Published private var qqCategories: [QQMusicCatalogOption] = []
    private let gate = PanelRefreshGate()

    /// Guests browse the platform they chose.
    static var providers: [MusicProvider] {
        let mode = AggregateMode.shared
        if !mode.browsingProviders.isEmpty { return mode.browsingProviders }
        return AccountStore.shared.hasAuthCookie ? [] : [AccountStore.shared.provider]
    }

    var categories: [ExploreCategory] {
        let signedIn = Set(Self.providers.filter { AggregateMode.shared.userID(of: $0) != nil })
        return ExploreCategory.all(of: Self.providers, qqCategories: qqCategories, signedInProviders: signedIn)
    }

    func category(titled title: String) -> ExploreCategory? { categories.first { $0.title == title } }

    /// Without the answer QQ still takes part in 「推荐歌单」; the next visit asks again.
    func load() async {
        guard Self.providers.contains(.qq), let ticket = gate.begin(key: "qq", lifetime: 3600) else { return }
        await Task {
            let fresh = try? await MusicProviderContext.scope(.qq) { try await QQMusicAPI.shared.playlistCategories() }
            if let fresh, gate.accepts(ticket), fresh.map(\.id) != qqCategories.map(\.id) { qqCategories = fresh }
            gate.finish(ticket, success: fresh != nil)
        }.value
    }
}

/// Where a platform's next page starts.
struct ExploreCursor: Equatable {
    var offset = 0
    var before = 0
    var exposureIDs: [UInt64] = []
}

struct ExplorePage {
    var playlists: [PlaylistSummary]
    /// Nil after the last page.
    var next: ExploreCursor?
}

/// One category's playlists, page by page from all its platforms at once.
@MainActor
final class ExploreCategoryModel: ObservableObject {
    typealias Fetch = @MainActor (ExploreCategory.Source, ExploreCursor) async throws -> ExplorePage

    struct Item: Identifiable {
        let playlist: PlaylistSummary
        let provider: MusicProvider
        var id: Int { playlist.id }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    /// Whether the category has answered once, successfully or not.
    @Published private(set) var isSettled = false
    @Published private var states: [Key: State] = [:]

    private struct Key: Hashable {
        let source: ExploreCategory.Source
        let userID: String?
    }
    private struct State {
        var next: ExploreCursor? = .init()
        var error: String?
    }

    private var keys: [Key] = []
    /// Each round holds one page of every platform that still has one, so later
    /// pages never move the cards already shown.
    private var rounds: [[Key: [PlaylistSummary]]] = []
    private let gate = PanelRefreshGate()
    private var generation = UUID()
    private let fetch: Fetch

    init(fetch: @escaping Fetch = ExploreCategoryModel.request) { self.fetch = fetch }

    /// A shelf and the page behind its header share what is already loaded.
    private static var models: [String: ExploreCategoryModel] = [:]
    static func shared(_ title: String) -> ExploreCategoryModel {
        if let model = models[title] { return model }
        let model = ExploreCategoryModel()
        models[title] = model
        return model
    }

    private var eligible: [Key] { keys.filter { states[$0]?.next != nil && states[$0]?.error == nil } }
    private var failed: [Key] { keys.filter { states[$0]?.error != nil } }
    var hasMore: Bool { !eligible.isEmpty }
    /// A failed platform only interrupts once the others have nothing left.
    var errorMessage: String? { !isLoading && eligible.isEmpty ? failed.first.flatMap { states[$0]?.error } : nil }
    /// Not the shown count: a page of known playlists must still let the next one load.
    private(set) var revision = 0

    static func refreshKey(of category: ExploreCategory) -> String {
        category.sources.map { "\($0.provider.rawValue):\(AggregateMode.shared.userID(of: $0.provider) ?? "")" }
            .joined(separator: "|") + ":\(MusicProviderContext.shared.ticket)"
    }

    /// Not cancelled by the shelf that asked for it, which may scroll away.
    func refresh(_ category: ExploreCategory, force: Bool = false) async {
        await Task {
            let key = Self.refreshKey(of: category)
            guard let ticket = gate.begin(key: key, lifetime: 900, force: force) else { return }
            keys = category.sources.map { Key(source: $0, userID: AggregateMode.shared.userID(of: $0.provider)) }
            generation = UUID()
            states = Dictionary(uniqueKeysWithValues: keys.map { ($0, State()) })
            // The first cards stay until their platform answers again.
            rounds = [(rounds.first ?? [:]).filter { keys.contains($0.key) }]
            mix()
            await run(keys, round: 0)
            gate.finish(ticket, success: failed.isEmpty)
        }.value
    }

    func loadMore() async {
        guard !isLoading else { return }
        let targets = eligible.isEmpty ? failed : eligible
        guard !targets.isEmpty else { return }
        rounds.append([:])
        await run(targets, round: rounds.count - 1)
    }

    private func run(_ targets: [Key], round: Int) async {
        let request = generation
        isLoading = true
        for key in targets { states[key]?.error = nil }
        await Task {
            await withTaskGroup(of: (Key, Result<ExplorePage, Error>).self) { group in
                for key in targets {
                    let cursor = states[key]?.next ?? .init()
                    let fetch = fetch
                    group.addTask { @MainActor in
                        do { return (key, .success(try await fetch(key.source, cursor))) }
                        catch { return (key, .failure(error)) }
                    }
                }
                for await (key, result) in group {
                    guard generation == request else { continue }
                    switch result {
                    case .success(let page):
                        rounds[round][key] = page.playlists
                        states[key]?.next = page.next
                        mix()
                    case .failure(let error):
                        states[key]?.error = error.localizedDescription
                    }
                }
            }
        }.value
        guard generation == request else { return }
        revision += 1
        isSettled = true
        isLoading = false
    }

    /// Platforms take turns, so each appears near the start.
    private func mix() {
        var seen = Set<Int>()
        items = rounds.flatMap { round -> [Item] in
            let groups = keys.map { key in (round[key] ?? []).map { Item(playlist: $0, provider: key.source.provider) } }
            return (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
                groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
            }
        }.filter { seen.insert($0.id).inserted }
    }

    static func request(_ source: ExploreCategory.Source, _ cursor: ExploreCursor) async throws -> ExplorePage {
        try await MusicProviderContext.scope(source.provider) {
            let api = PlatformMusicAPI.shared
            let size = 50
            var next = cursor
            next.offset += size
            switch source.feed {
            case .recommended where source.provider == .qishui:
                let page = try await api.qishuiFeaturedPlaylists(excluding: cursor.exposureIDs)
                var seen = Set(cursor.exposureIDs)
                let fresh = page.exposureIDs.filter { seen.insert($0).inserted }
                next.exposureIDs += fresh
                return .init(playlists: page.playlists, next: page.hasMore && !fresh.isEmpty ? next : nil)
            case .recommended:
                return .init(playlists: try await NeteaseAPI.personalizedPlaylists(limit: 100), next: nil)
            case .highQuality:
                let page = try await NeteaseAPI.highQualityPlaylists(before: cursor.before)
                next.before = page.lasttime ?? 0
                return .init(playlists: page.playlists, next: page.more == true && next.before != cursor.before ? next : nil)
            case .radios:
                return .init(playlists: try await api.radios(), next: nil)
            case .netease(let category):
                let page = try await NeteaseAPI.topPlaylists(category: category, limit: size, offset: cursor.offset)
                return .init(playlists: page.playlists, next: page.more == true && next.offset < 500 ? next : nil)
            case .qq(let id):
                // QQ counts pages.
                let page = try await api.qqCategoryPlaylists(id: id, page: cursor.offset)
                next.offset = cursor.offset + 1
                return .init(playlists: page.items, next: page.more && !page.items.isEmpty ? next : nil)
            case .kugou(let sort):
                // 酷狗分类每次固定返回 40 个，没有下一页。
                return .init(playlists: try await api.kugouSortedPlaylists(sort), next: nil)
            case .bodian(let id):
                let page = try await api.bodianCategoryPlaylists(id: id, limit: size, offset: cursor.offset)
                return .init(playlists: page.playlists, next: page.hasMore ? next : nil)
            }
        }
    }
}
