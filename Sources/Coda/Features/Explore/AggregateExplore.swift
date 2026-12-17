import Combine
import Foundation

/// Top-level dimension tabs on the Explore page (Apple Music style:
/// curated trends first, then style / scene / more).
enum ExploreDimension: String, CaseIterable, Identifiable, Hashable, Sendable {
    case featured = "精选"
    case style = "风格"
    case scene = "场景"
    case more = "更多"

    var id: String { rawValue }
    var title: String { String(localized: String.LocalizationValue(rawValue)) }
}

/// One kind of playlist, gathered from every platform that offers it.
struct ExploreCategory: Identifiable, Equatable {
    struct Source: Hashable {
        let provider: MusicProvider
        let feed: ExploreFeed
    }

    let title: String
    var dimension: ExploreDimension = .featured
    var sources: [Source]
    var id: String { title }

    private struct Rule {
        let dimension: ExploreDimension
        let title: String
        let exact: [String]
        let contains: [String]
    }

    /// Canonical taxonomy ordered by display priority within each dimension.
    private static let rules: [Rule] = [
        // 精选（4 个趋势货架：推荐歌单 / 热门飙升 / 最新 / 热藏）
        .init(dimension: .featured, title: "推荐歌单",
              exact: ["推荐歌单", "推荐", "为你推荐", "官方", "官方歌单", "精品", "精品歌单", "达人精选", "精选歌单"],
              contains: ["推荐歌单", "官方歌单", "精品"]),
        .init(dimension: .featured, title: "热门飙升",
              exact: ["热门", "最热", "热门歌单", "最热歌单", "飙升", "飙升歌单", "热播", "网友精选碟", "网友精选", "精选"],
              contains: ["热门", "最热", "飙升", "热播", "精选碟"]),
        .init(dimension: .featured, title: "最新",
              exact: ["最新", "最新歌单", "新歌", "新歌歌单", "新碟"],
              contains: ["最新", "新歌"]),
        .init(dimension: .featured, title: "热藏",
              exact: ["热藏", "宝藏", "宝藏歌单", "发现好歌", "小众"],
              contains: ["热藏", "宝藏"]),

        // 风格（合并原语种与曲风）
        .init(dimension: .style, title: "华语",
              exact: ["华语", "国语", "内地", "港台", "华语流行"],
              contains: ["华语", "国语"]),
        .init(dimension: .style, title: "粤语",
              exact: ["粤语", "港乐"],
              contains: ["粤语", "港乐"]),
        .init(dimension: .style, title: "欧美",
              exact: ["欧美", "英语", "欧美流行"],
              contains: ["欧美", "英语"]),
        .init(dimension: .style, title: "日语",
              exact: ["日语", "日系", "日本"],
              contains: ["日语", "日系"]),
        .init(dimension: .style, title: "韩语",
              exact: ["韩语", "韩国", "K-Pop", "KPOP"],
              contains: ["韩语", "韩流", "K-Pop"]),
        .init(dimension: .style, title: "流行",
              exact: ["流行", "流行音乐", "Pop"],
              contains: ["流行"]),
        .init(dimension: .style, title: "说唱",
              exact: ["说唱", "嘻哈", "Rap", "Hip-Hop", "中文说唱"],
              contains: ["说唱", "嘻哈", "Rap", "Hip"]),
        .init(dimension: .style, title: "摇滚",
              exact: ["摇滚", "金属", "朋克", "英伦", "Rock"],
              contains: ["摇滚", "金属", "朋克"]),
        .init(dimension: .style, title: "民谣",
              exact: ["民谣", "独立", "乡村", "校园民谣"],
              contains: ["民谣", "独立"]),
        .init(dimension: .style, title: "电子",
              exact: ["电子", "电音", "DJ", "舞曲", "电音舞曲", "EDM"],
              contains: ["电子", "电音", "舞曲", "DJ"]),
        .init(dimension: .style, title: "R&B / 爵士",
              exact: ["R&B", "R&B/Soul", "蓝调", "爵士", "灵魂", "Soul", "Jazz", "布鲁斯"],
              contains: ["R&B", "爵士", "蓝调", "Soul", "Jazz"]),
        .init(dimension: .style, title: "轻音乐",
              exact: ["轻音乐", "纯音乐", "古典", "钢琴", "器乐", "新世纪", "世界音乐"],
              contains: ["轻音乐", "纯音乐", "古典", "钢琴", "器乐"]),
        .init(dimension: .style, title: "ACG / 影视",
              exact: ["ACG", "动漫", "二次元", "游戏", "影视", "影视原声", "OST"],
              contains: ["ACG", "动漫", "二次元", "游戏", "影视", "原声"]),
        .init(dimension: .style, title: "古风",
              exact: ["古风", "国风", "民族", "中国风", "戏腔"],
              contains: ["古风", "国风", "民族"]),

        // 场景 / 心情
        .init(dimension: .scene, title: "学习专注",
              exact: ["学习", "工作", "专注", "编程", "安静", "阅读"],
              contains: ["学习", "工作", "专注", "安静"]),
        .init(dimension: .scene, title: "运动",
              exact: ["运动", "跑步", "健身", "燃脂"],
              contains: ["运动", "跑步", "健身"]),
        .init(dimension: .scene, title: "夜晚助眠",
              exact: ["夜晚", "助眠", "午夜", "放松", "睡前", "治愈", "伤感", "孤独", "快乐", "浪漫", "清新", "温柔", "午休", "清晨", "思念", "感动", "兴奋"],
              contains: ["夜晚", "助眠", "睡前", "放松", "治愈", "伤感"]),
        .init(dimension: .scene, title: "怀旧",
              exact: ["怀旧", "老歌", "经典", "经典老歌", "80后", "90后", "00后"],
              contains: ["怀旧", "老歌", "经典"]),
        .init(dimension: .scene, title: "驾车旅行",
              exact: ["驾车", "车载", "旅行", "散步", "下午茶", "咖啡厅", "酒吧", "聚会", "校园", "KTV"],
              contains: ["驾车", "车载", "旅行", "下午茶", "KTV"]),
    ]

    private static func isRadio(_ title: String) -> Bool {
        title.localizedCaseInsensitiveContains("电台") || title.localizedCaseInsensitiveContains("radio")
    }

    private static func classify(_ shelf: ExploreShelf) -> (dimension: ExploreDimension, title: String, priority: Int) {
        let raw = shelf.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if shelf.feed == .recommended {
            return (.featured, "推荐歌单", 0)
        }
        for (index, rule) in rules.enumerated() where rule.exact.contains(where: { $0.caseInsensitiveCompare(raw) == .orderedSame }) {
            return (rule.dimension, rule.title, index)
        }
        for (index, rule) in rules.enumerated() where rule.contains.contains(where: { raw.localizedCaseInsensitiveContains($0) }) {
            return (rule.dimension, rule.title, index)
        }
        return (.more, raw, rules.count)
    }

    /// Each platform's shelves (`PlatformExplore`), normalized into unified dimensions.
    @MainActor
    static func all(of providers: [MusicProvider]) -> [ExploreCategory] {
        let shelves = providers.flatMap { provider in
            ((provider.platform as? any PlatformExplore)?.exploreShelves ?? []).map { (provider, $0) }
        }
        var result: [ExploreCategory] = []
        var priorities: [String: Int] = [:]

        for tier in [ExploreTier.recommended, .popular, .curated, .styles] {
            for (provider, shelf) in shelves where shelf.tier == tier {
                guard !isRadio(shelf.title) else { continue }
                let mapped = classify(shelf)
                let source = Source(provider: provider, feed: shelf.feed)
                if let index = result.firstIndex(where: { $0.title == mapped.title }) {
                    // Keep at most one feed per platform in a merged shelf so no platform dominates.
                    if !result[index].sources.contains(where: { $0.provider == provider }) {
                        result[index].sources.append(source)
                    }
                } else {
                    result.append(.init(title: mapped.title, dimension: mapped.dimension, sources: [source]))
                    priorities[mapped.title] = mapped.priority
                }
            }
        }

        let dimensionOrder = Dictionary(uniqueKeysWithValues: ExploreDimension.allCases.enumerated().map { ($1, $0) })
        return result.sorted { lhs, rhs in
            let ld = dimensionOrder[lhs.dimension] ?? 99
            let rd = dimensionOrder[rhs.dimension] ?? 99
            if ld != rd { return ld < rd }
            let lp = priorities[lhs.title] ?? rules.count
            let rp = priorities[rhs.title] ?? rules.count
            if lp != rp { return lp < rp }
            return false
        }
    }
}

/// The categories of the aggregated platforms. Some platforms list theirs on request.
@MainActor
final class ExploreCatalog: ObservableObject {
    static let shared = ExploreCatalog()
    /// Changes when a platform's categories arrive.
    @Published private var revision = 0
    private let gate = PanelRefreshGate()

    /// Guests browse the platform they chose.
    static var providers: [MusicProvider] {
        let mode = AggregateMode.shared
        if !mode.browsingProviders.isEmpty { return mode.browsingProviders }
        return AccountStore.shared.hasAuthCookie ? [] : [AccountStore.shared.provider]
    }

    /// Classifying every platform's shelves is the expensive part, and the
    /// page asks several times per body pass (dimensions, active tab,
    /// category lookup). Cache on the shelves themselves, so a platform
    /// whose categories arrive late (or change without a revision bump)
    /// still invalidates.
    private struct ShelfKey: Equatable {
        let provider: MusicProvider
        let title: String
        let feed: ExploreFeed
        let tier: Int
    }
    private var cached: (revision: Int, shelves: [ShelfKey], categories: [ExploreCategory])?

    var categories: [ExploreCategory] {
        let providers = Self.providers
        let shelves = providers.flatMap { provider in
            ((provider.platform as? any PlatformExplore)?.exploreShelves ?? [])
                .map { ShelfKey(provider: provider, title: $0.title, feed: $0.feed, tier: $0.tier.rawValue) }
        }
        if let cached, cached.revision == revision, cached.shelves == shelves {
            return cached.categories
        }
        let built = ExploreCategory.all(of: providers)
        cached = (revision, shelves, built)
        return built
    }

    func categories(in dimension: ExploreDimension) -> [ExploreCategory] {
        categories.filter { $0.dimension == dimension }
    }

    /// Dimensions that have at least one category.
    var availableDimensions: [ExploreDimension] {
        let present = Set(categories.map(\.dimension))
        return ExploreDimension.allCases.filter { present.contains($0) }
    }

    func category(titled title: String) -> ExploreCategory? { categories.first { $0.title == title } }

    /// Without the answer a platform still takes part in 「推荐歌单」; the next visit asks again.
    func load() async {
        for provider in Self.providers {
            guard let explore = provider.platform as? any PlatformExplore,
                  let ticket = gate.begin(key: provider.rawValue, lifetime: 3600) else { continue }
            await Task {
                let changed = await MusicProviderContext.scope(provider) { await explore.refreshExploreShelves() }
                if changed == true, gate.accepts(ticket) { revision += 1 }
                gate.finish(ticket, success: changed != nil)
            }.value
        }
    }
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
            let fetch = fetch
            let tasks = targets.map { key in
                let cursor = states[key]?.next ?? .init()
                return Task { @MainActor in
                    let result: Result<ExplorePage, Error>
                    do { result = .success(try await fetch(key.source, cursor)) }
                    catch { result = .failure(error) }
                    guard self.generation == request else { return }
                    switch result {
                    case .success(let page):
                        self.rounds[round][key] = page.playlists
                        self.states[key]?.next = page.next
                        self.mix()
                    case .failure(let error):
                        self.states[key]?.error = error.localizedDescription
                    }
                }
            }
            for task in tasks { await task.value }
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
        guard let explore = source.provider.platform as? any PlatformExplore else { throw MusicProviderError.unsupported }
        return try await MusicProviderContext.scope(source.provider) { try await explore.explorePage(source.feed, cursor: cursor) }
    }
}
