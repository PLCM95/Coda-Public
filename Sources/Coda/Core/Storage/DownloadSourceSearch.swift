import Foundation

/// One script, one platform and one LX tier: the download address the user
/// picked from the source list. A job that carries it asks that script again
/// on every attempt, instead of racing all sources.
struct CustomSourcePin: Codable, Hashable, Sendable {
    let sourceID: String
    let sourceName: String
    let platform: String
    let token: String

    static func quality(token: String) -> AudioQuality {
        switch token {
        case "128k": return .standard
        case "320k": return .exhigh
        case "flac": return .lossless
        default: return .hires
        }
    }

    static func platformName(_ platform: String) -> String {
        switch platform {
        case "wy": return MusicProvider.netease.name
        case "tx": return MusicProvider.qq.name
        case "kg": return MusicProvider.kugou.name
        case "kw": return String(localized: "酷我音乐")
        case "mg": return String(localized: "咪咕音乐")
        default: return platform
        }
    }
}

/// What one script answers for one platform and tier, after the first bytes
/// of the address were read.
enum DownloadCandidateResult: Sendable, Equatable {
    struct Found: Sendable, Equatable {
        let quality: AudioQuality
        let format: OfflineAudioFormat
        let byteCount: Int64
        let bitrate: Double?
        let elapsed: TimeInterval
    }

    case found(Found)
    case failed(String)
}

/// Every enabled custom source, asked on every platform it can match and
/// every tier it declares, so the user sees all answers before downloading.
@MainActor
final class DownloadSourceSearch: ObservableObject {
    struct Row: Identifiable, Equatable {
        let pin: CustomSourcePin
        var result: DownloadCandidateResult?
        var id: String { "\(pin.platform)|\(pin.token)" }
    }

    struct Platform: Identifiable, Equatable {
        let code: String
        var rows: [Row]
        var id: String { code }
        var name: String { CustomSourcePin.platformName(code) }
    }

    struct Source: Identifiable, Equatable {
        let id: String
        let name: String
        var platforms: [Platform] = []
        var failure: String?
        var hasStarted = false
        var isLoading = false

        /// All candidate rows flattened with available (`.found`) tiers first
        /// (highest quality first), followed by in-flight rows, then failures.
        var sortedEntries: [(platform: Platform, row: Row)] {
            let flat = platforms.flatMap { platform in
                platform.rows.map { (platform: platform, row: $0) }
            }
            var found: [(platform: Platform, row: Row, value: DownloadCandidateResult.Found)] = []
            var pending: [(platform: Platform, row: Row)] = []
            var failed: [(platform: Platform, row: Row)] = []
            for entry in flat {
                switch entry.row.result {
                case .found(let value)?:
                    found.append((entry.platform, entry.row, value))
                case nil:
                    pending.append(entry)
                case .failed?:
                    failed.append(entry)
                }
            }
            found.sort { lhs, rhs in
                let l = DownloadSourceSearch.rank(lhs.value.quality)
                let r = DownloadSourceSearch.rank(rhs.value.quality)
                if l != r { return l > r }
                return lhs.value.byteCount > rhs.value.byteCount
            }
            return found.map { ($0.platform, $0.row) } + pending + failed
        }

        var foundCount: Int {
            platforms.reduce(0) { total, platform in
                total + platform.rows.filter {
                    if case .found? = $0.result { return true }
                    return false
                }.count
            }
        }
    }

    @Published private(set) var sources: [Source] = []
    @Published private(set) var isSearching = false

    let track: Track
    private let store: CustomSourceStore
    /// Stops each platform at its first tier that answers, highest first:
    /// enough to learn the best a source offers, at a fraction of the requests.
    private let firstFoundOnly: Bool
    private var task: Task<Void, Never>?
    private var sourceTasks: [String: Task<Void, Never>] = [:]

    init(track: Track, store: CustomSourceStore? = nil, firstFoundOnly: Bool = false) {
        self.track = track
        self.store = store ?? .shared
        self.firstFoundOnly = firstFoundOnly
    }

    /// Runs the whole search and returns once every source has answered.
    func run() async {
        start()
        await task?.value
    }

    /// The best result found and what it serves.
    var best: (pin: CustomSourcePin, found: DownloadCandidateResult.Found)? {
        guard let pin = bestPin, let row = sources.flatMap({ $0.platforms.flatMap(\.rows) }).first(where: { $0.pin == pin }),
              case .found(let found)? = row.result else { return nil }
        return (pin, found)
    }

    deinit {
        task?.cancel()
        sourceTasks.values.forEach { $0.cancel() }
    }

    /// Results found so far, best first: higher tier, then larger file.
    var bestPin: CustomSourcePin? {
        let found = sources.flatMap { $0.platforms.flatMap(\.rows) }.compactMap { row -> (CustomSourcePin, DownloadCandidateResult.Found)? in
            if case .found(let value)? = row.result { return (row.pin, value) }
            return nil
        }
        return found.max { lhs, rhs in
            let l = Self.rank(lhs.1.quality), r = Self.rank(rhs.1.quality)
            return l == r ? lhs.1.byteCount < rhs.1.byteCount : l < r
        }?.0
    }

    /// Comparable tiers: the two "high" tiers are the same tier.
    nonisolated static func rank(_ quality: AudioQuality) -> Int {
        switch quality {
        case .standard: return 0
        case .higher, .exhigh: return 1
        case .lossless: return 2
        case .hires: return 3
        case .jyeffect, .sky, .jymaster: return 4
        }
    }

    /// Populates enabled custom sources without firing any network requests.
    func prepare() {
        cancel()
        sources = store.enabledSources.map { Source(id: $0.id, name: $0.name, hasStarted: false, isLoading: false) }
        isSearching = false
    }

    /// Queries a single custom source on demand (e.g. when the user expands it).
    func startSource(id: String, force: Bool = false) {
        if sources.isEmpty {
            sources = store.enabledSources.map { Source(id: $0.id, name: $0.name, hasStarted: false, isLoading: false) }
        }
        guard let idx = sources.firstIndex(where: { $0.id == id }) else { return }
        if !force, sources[idx].hasStarted { return }
        sourceTasks[id]?.cancel()
        let script = (id: sources[idx].id, name: sources[idx].name)
        sources[idx].platforms = []
        sources[idx].failure = nil
        sources[idx].hasStarted = true
        sources[idx].isLoading = true
        updateSearchingState()

        let query = UnblockQuery(track: track)
        let duration = track.duration
        let store = store
        let firstFoundOnly = firstFoundOnly
        sourceTasks[id] = Task { [weak self] in
            await Self.search(script: script, query: query, duration: duration, store: store,
                              firstFoundOnly: firstFoundOnly) { [weak self] update in
                await self?.apply(sourceID: script.id, update)
            }
            guard !Task.isCancelled else { return }
            self?.sourceTasks[id] = nil
            self?.updateSearchingState()
        }
    }

    func start() {
        cancel()
        let query = UnblockQuery(track: track)
        let duration = track.duration
        sources = store.enabledSources.map { Source(id: $0.id, name: $0.name, hasStarted: true, isLoading: true) }
        isSearching = !sources.isEmpty
        let scripts = sources.map { (id: $0.id, name: $0.name) }
        let store = store
        let firstFoundOnly = firstFoundOnly
        task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for script in scripts {
                    group.addTask { [weak self] in
                        await Self.search(script: script, query: query, duration: duration, store: store,
                                          firstFoundOnly: firstFoundOnly) { [weak self] update in
                            await self?.apply(sourceID: script.id, update)
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            self?.updateSearchingState()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        sourceTasks.values.forEach { $0.cancel() }
        sourceTasks.removeAll()
        for i in sources.indices {
            sources[i].isLoading = false
        }
        isSearching = false
    }

    private func updateSearchingState() {
        isSearching = sources.contains(where: \.isLoading)
    }

    private enum Update: Sendable {
        case platforms([Platform])
        case failed(String)
        case result(platform: String, token: String, DownloadCandidateResult)
        case finished
    }

    private func apply(sourceID: String, _ update: Update) {
        guard !Task.isCancelled, let i = sources.firstIndex(where: { $0.id == sourceID }) else { return }
        switch update {
        case .platforms(let platforms):
            sources[i].platforms = platforms
        case .failed(let reason):
            sources[i].failure = reason
            sources[i].isLoading = false
        case .result(let platform, let token, let result):
            guard let p = sources[i].platforms.firstIndex(where: { $0.code == platform }),
                  let r = sources[i].platforms[p].rows.firstIndex(where: { $0.pin.token == token }) else { return }
            sources[i].platforms[p].rows[r].result = result
        case .finished:
            sources[i].isLoading = false
        }
    }

    /// Platforms the script declares and Coda can find the song on, the
    /// track's own first.
    nonisolated static func platforms(for query: UnblockQuery, declared: LXScriptRuntime.Capabilities) -> [String] {
        var platforms = CustomUnblockSource.platforms(for: query.origin, declared: declared)
        if declared["kw"] != nil, query.kuwoID != nil, !platforms.contains("kw") { platforms.append("kw") }
        return platforms
    }

    /// Every tier the script lists for the platform, highest first; all four
    /// when it lists none.
    nonisolated static func tokens(declared: [String]) -> [String] {
        let known = CustomUnblockSource.tokenOrder.filter(declared.contains)
        return (known.isEmpty ? CustomUnblockSource.tokenOrder : known).reversed()
    }

    private nonisolated static func search(script: (id: String, name: String), query: UnblockQuery, duration: TimeInterval,
                                           store: CustomSourceStore, firstFoundOnly: Bool,
                                           report: @escaping @Sendable (Update) async -> Void) async {
        let runtime: LXScriptRuntime
        let capabilities: LXScriptRuntime.Capabilities
        do {
            (runtime, capabilities) = try await store.runtime(for: script.id)
        } catch {
            await report(.failed(String(localized: "音源加载失败：\(PlaybackFailure.describe(error))")))
            return
        }
        let platforms = platforms(for: query, declared: capabilities)
        guard !platforms.isEmpty else {
            await report(.failed(String(localized: "脚本不支持可匹配的平台")))
            return
        }
        await report(.platforms(platforms.map { code in
            Platform(code: code, rows: tokens(declared: capabilities[code] ?? []).map {
                Row(pin: CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: code, token: $0))
            })
        }))
        await withTaskGroup(of: Void.self) { group in
            for platform in platforms {
                group.addTask {
                    let tokens = tokens(declared: capabilities[platform] ?? [])
                    let info: [String: Any]
                    do {
                        guard let found = try await CustomUnblockSource.musicInfo(platform: platform, query: query) else {
                            for token in tokens {
                                await report(.result(platform: platform, token: token, .failed(String(localized: "未在该平台找到这首歌"))))
                            }
                            return
                        }
                        info = found
                    } catch {
                        let reason = PlaybackFailure.describe(error)
                        for token in tokens { await report(.result(platform: platform, token: token, .failed(reason))) }
                        return
                    }
                    var answered = false
                    for token in tokens {
                        guard !Task.isCancelled else { return }
                        if answered {
                            await report(.result(platform: platform, token: token, .failed(String(localized: "已找到更高音质，未查询"))))
                            continue
                        }
                        let result = await check(platform: platform, token: token, info: info, runtime: runtime, duration: duration)
                        await report(.result(platform: platform, token: token, result))
                        if firstFoundOnly, case .found = result { answered = true }
                    }
                }
            }
        }
        await report(.finished)
    }

    /// Asks the script for one tier's address and reads its first bytes.
    nonisolated static func check(platform: String, token: String, info: [String: Any], runtime: LXScriptRuntime,
                                  duration: TimeInterval) async -> DownloadCandidateResult {
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
            guard let url = LXScriptRuntime.url(address), url.host != nil,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return .failed(String(localized: "返回的下载地址无效"))
            }
            let probe = try await CustomUnblockSource.downloadProbe(url)
            guard let format = CustomSourceDownload.format(header: probe.header) else {
                return .failed(String(localized: "音源返回的音频格式不支持下载"))
            }
            let bitrate = AudioQualityOption.estimatedBitrate(byteCount: Double(probe.byteCount), durationSeconds: duration)
            let minimum = format == .m4a ? CustomUnblockSource.minimumBitrate / 2 : CustomUnblockSource.minimumBitrate
            if let bitrate, bitrate < minimum { return .failed(String(localized: "仅提供试听片段")) }
            let quality = CustomSourceDownload.servedQuality(header: probe.header, format: format,
                                                             byteCount: probe.byteCount, duration: duration)
                ?? CustomSourcePin.quality(token: token)
            let elapsed = (clock.now - start).components
            return .found(.init(quality: quality, format: format, byteCount: probe.byteCount, bitrate: bitrate,
                                elapsed: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18))
        } catch {
            return .failed(PlaybackFailure.describe(error))
        }
    }
}

/// What the source picker on the player asks for: the platform's own stream
/// at one tier, or one custom source's address.
enum PlaybackSourceChoice: Equatable, Sendable {
    case official(AudioQuality)
    case custom(CustomSourcePin)

    static func switchedMessage(external: ResolvedAudioSource?, served: AudioQuality?) -> String {
        let quality = served.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        if external != nil { return String(localized: "已切换到自定义音源（\(quality)）") }
        return String(localized: "已切换到官方音源（\(quality)）")
    }
}

struct PinnedPlaybackSource: Equatable, Sendable {
    let trackID: Int
    let pin: CustomSourcePin
}

extension CustomUnblockSource {
    /// The stream one custom source gives for one platform and tier.
    static func resolve(track: Track, pin: CustomSourcePin) async throws -> ResolvedAudioSource {
        guard await CustomSourceStore.shared.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw UnblockMiss.noStream(String(localized: "音源「\(pin.sourceName)」已被删除"))
        }
        let (runtime, _) = try await CustomSourceStore.shared.runtime(for: pin.sourceID)
        let query = UnblockQuery(track: track)
        guard let info = try await musicInfo(platform: pin.platform, query: query) else { throw UnblockMiss.noMatch }
        let address = try await runtime.musicURL(platform: pin.platform, quality: pin.token, musicInfo: info)
        try Task.checkCancellation()
        return ResolvedAudioSource(id: .custom, stream: try await stream(address, durationMS: query.durationMS))
    }
}
