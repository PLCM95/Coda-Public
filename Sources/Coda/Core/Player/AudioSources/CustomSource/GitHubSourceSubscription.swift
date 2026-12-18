import Combine
import Foundation
import os.log

/// One GitHub repository the user subscribed to for LX custom-source scripts.
/// The scripts themselves live in `CustomSourceStore`; this record only tracks
/// where they came from and how the last sync went. Removing a subscription
/// never removes the sources it imported.
struct GitHubRepoSubscription: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var owner: String
    var repo: String
    /// `nil` until the first sync resolves the repository's default branch.
    var branch: String?
    /// Only `.js` files under this directory are considered; `nil` is the root.
    var subdirectory: String?
    var addedAt: Date
    var lastAttemptAt: Date?
    var lastSyncAt: Date?
    var lastError: String?
    /// Every source this subscription has ever imported (merged across syncs,
    /// so a script later removed from the repo stays accounted for).
    var sourceIDs: [String]

    var displayTitle: String { "\(owner)/\(repo)" }

    /// "main · scripts" style detail for the settings row.
    var locationDetail: String? {
        let parts = [branch, subdirectory].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Outcome of one sync run, across however many repositories it covered.
struct GitHubSyncSummary: Equatable, Sendable {
    var imported = 0
    var updated = 0
    var skipped = 0
    var failed = 0

    mutating func add(_ other: GitHubSyncSummary) {
        imported += other.imported
        updated += other.updated
        skipped += other.skipped
        failed += other.failed
    }

    /// "新增 1 个，更新 2 个，跳过 3 个，失败 0 个", for composing toasts.
    var countsText: String {
        String(localized: "新增 \(imported) 个，更新 \(updated) 个，跳过 \(skipped) 个，失败 \(failed) 个")
    }

    var toastText: String {
        if imported + updated + skipped + failed == 0 {
            return String(localized: "没有可同步的音源")
        }
        return String(localized: "音源同步完成：\(countsText)")
    }
}

/// Subscriptions to GitHub repositories that host LX Music custom-source
/// scripts. Syncing lists the repo tree, downloads the `.js` files that look
/// like LX scripts and imports them through `CustomSourceStore` with a
/// provenance identity (owner/repo@branch/path), so only the script this
/// subscription imported before is replaced in place (keeping its id and
/// enabled state); a same-named manual source is never overwritten.
///
/// Repositories are synced one at a time and scripts one at a time: each
/// import also loads the script's runtime, and a sequential pass keeps the
/// GitHub API usage (and the failure list) easy to reason about.
@MainActor
public final class GitHubSourceSubscriptionStore: ObservableObject {
    public static let shared = GitHubSourceSubscriptionStore()

    enum SubscriptionError: LocalizedError {
        case invalidInput
        case duplicate(String)
        case http(Int)
        case rateLimited
        case emptyRepository

        var errorDescription: String? {
            switch self {
            case .invalidInput:
                return String(localized: "请输入 owner/repo 或 GitHub 仓库链接")
            case .duplicate(let title):
                return String(localized: "已订阅 \(title)")
            case .http(let status) where status == 404:
                return String(localized: "仓库、分支或文件不存在（HTTP 404），私有仓库暂不支持")
            case .http(let status) where status == 401 || status == 403:
                return String(localized: "GitHub 拒绝访问（HTTP \(status)），私有仓库暂不支持")
            case .http(let status):
                return String(localized: "GitHub 请求失败（HTTP \(status)）")
            case .rateLimited:
                return String(localized: "GitHub API 请求过于频繁，请稍后再试")
            case .emptyRepository:
                return String(localized: "仓库中没有找到 LX 音源脚本（.js）")
            }
        }
    }

    /// Parsed `owner/repo`, a repo URL, or a `/tree/<branch>[/<subdir>]` URL.
    struct ParsedRepository: Equatable, Sendable {
        var owner: String
        var repo: String
        var branch: String?
        var subdirectory: String?
    }

    private struct RepositoryInfo: Decodable {
        var defaultBranch: String?
        enum CodingKeys: String, CodingKey { case defaultBranch = "default_branch" }
    }

    private struct TreeResponse: Decodable {
        struct Entry: Decodable {
            var path: String
            var type: String
            var size: Int?
        }
        var tree: [Entry]
        var truncated: Bool?
    }

    static let autoUpdateDefaultsKey = "settings.githubSourceAutoUpdate"
    /// Scripts considered per repository per sync; the rest count as skipped.
    static let maximumScriptsPerRepository = 50
    private static let autoUpdateInterval: TimeInterval = 24 * 60 * 60
    private static let log = Logger(subsystem: "wow.caicai.coda", category: "github-source")

    @Published private(set) var subscriptions: [GitHubRepoSubscription] = []
    @Published private(set) var isSyncing = false
    /// Off (the default) means syncing only happens from 「立即更新音源」.
    @Published var autoUpdateEnabled: Bool {
        didSet { UserDefaults.standard.set(autoUpdateEnabled, forKey: Self.autoUpdateDefaultsKey) }
    }

    private let fileURL: URL

    init(fileURL: URL = CodaDirectories.applicationSupport("CustomSources").appendingPathComponent("github-subscriptions.json")) {
        self.fileURL = fileURL
        autoUpdateEnabled = UserDefaults.standard.bool(forKey: Self.autoUpdateDefaultsKey)
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([GitHubRepoSubscription].self, from: data) {
            subscriptions = stored
        }
    }

    // MARK: - Subscriptions

    /// Adds a subscription without syncing it; the caller decides when to sync
    /// (the settings page syncs a new subscription right away).
    @discardableResult
    func addSubscription(input: String) throws -> GitHubRepoSubscription {
        let parsed = try Self.parse(input)
        let duplicate = subscriptions.contains {
            $0.owner.lowercased() == parsed.owner.lowercased()
                && $0.repo.lowercased() == parsed.repo.lowercased()
                && $0.branch == parsed.branch
                && $0.subdirectory == parsed.subdirectory
        }
        guard !duplicate else {
            throw SubscriptionError.duplicate("\(parsed.owner)/\(parsed.repo)")
        }
        let subscription = GitHubRepoSubscription(
            id: UUID().uuidString,
            owner: parsed.owner,
            repo: parsed.repo,
            branch: parsed.branch,
            subdirectory: parsed.subdirectory,
            addedAt: Date(),
            lastAttemptAt: nil,
            lastSyncAt: nil,
            lastError: nil,
            sourceIDs: [])
        subscriptions.append(subscription)
        save()
        RunLog.info(.source, "订阅 GitHub 音源仓库 \(subscription.displayTitle)")
        return subscription
    }

    /// Removes the subscription only; already-imported sources stay.
    func removeSubscription(id: String) {
        guard let subscription = subscriptions.first(where: { $0.id == id }) else { return }
        RunLog.info(.source, "移除 GitHub 音源订阅 \(subscription.displayTitle)（已导入的音源保留）")
        subscriptions.removeAll { $0.id == id }
        save()
    }

    // MARK: - Syncing

    /// Syncs every subscription; `nil` when a sync is already running.
    func syncAll() async -> GitHubSyncSummary? {
        await sync(ids: subscriptions.map(\.id))
    }

    /// Syncs one subscription; `nil` when a sync is already running.
    func syncSubscription(id: String) async -> GitHubSyncSummary? {
        await sync(ids: [id])
    }

    /// Launch-time check: with the toggle on, sync everything once the most
    /// recent attempt (manual or automatic, successful or not) is over a day
    /// old. Called from the app delegate at launch only — there is no
    /// background refresh, so a subscription is never updated while the app
    /// is not being opened.
    public func autoUpdateIfNeeded() async {
        guard autoUpdateEnabled, !subscriptions.isEmpty, !isSyncing else { return }
        if let lastAttempt = subscriptions.compactMap(\.lastAttemptAt).max(),
           Date().timeIntervalSince(lastAttempt) < Self.autoUpdateInterval {
            return
        }
        RunLog.info(.source, "定时更新 GitHub 音源订阅（\(subscriptions.count) 个仓库）")
        _ = await syncAll()
    }

    private func sync(ids: [String]) async -> GitHubSyncSummary? {
        guard !isSyncing else { return nil }
        isSyncing = true
        defer { isSyncing = false }
        var summary = GitHubSyncSummary()
        for id in ids {
            // Re-read each time: a subscription removed mid-sync is skipped,
            // and one removed while it syncs is not written back afterwards.
            guard let subscription = subscriptions.first(where: { $0.id == id }) else { continue }
            summary.add(await syncOne(subscription))
        }
        return summary
    }

    private func syncOne(_ subscription: GitHubRepoSubscription) async -> GitHubSyncSummary {
        var summary = GitHubSyncSummary()
        var working = subscription
        // Record the attempt up front so the 24-hour gate also covers failed
        // syncs and a crash mid-sync cannot turn into a retry loop at launch.
        working.lastAttemptAt = Date()
        update(working)

        do {
            let (branch, subdirectory, tree) = try await fetchTree(for: working)
            working.branch = branch
            working.subdirectory = subdirectory
            if tree.truncated == true {
                RunLog.warning(.source, "GitHub 仓库 \(working.displayTitle) 文件过多，目录列表被截断，可能漏掉部分脚本")
            }

            let candidates = Self.candidatePaths(in: tree, subdirectory: subdirectory, summary: &summary)
            var failures: [String] = []
            for path in candidates {
                do {
                    let data = try await downloadScript(owner: working.owner, repo: working.repo,
                                                        branch: branch, path: path)
                    guard data.count <= CustomSourceStore.maximumScriptSize,
                          let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16),
                          Self.looksLikeLXScript(text) else {
                        summary.skipped += 1
                        continue
                    }
                    let fileName = (path as NSString).lastPathComponent
                    let headerName = CustomSourceStore.header(of: text)["name"]?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let expectedName = String(((headerName?.isEmpty == false ? headerName : nil)
                        ?? (fileName as NSString).deletingPathExtension).prefix(48))
                    let origin = Self.origin(owner: working.owner, repo: working.repo,
                                             branch: branch, path: path)
                    let replacesExisting = CustomSourceStore.replacementIndex(
                        in: CustomSourceStore.shared.sources, name: expectedName,
                        origin: origin, adoptingIDs: Set(working.sourceIDs)) != nil
                    let source = try await CustomSourceStore.shared.importScript(
                        data, fileName: fileName,
                        sourceURL: Self.rawURL(owner: working.owner, repo: working.repo,
                                               branch: branch, path: path)?.absoluteString,
                        origin: origin, adoptingIDs: Set(working.sourceIDs))
                    if replacesExisting { summary.updated += 1 } else { summary.imported += 1 }
                    if !working.sourceIDs.contains(source.id) { working.sourceIDs.append(source.id) }
                } catch {
                    summary.failed += 1
                    failures.append("\((path as NSString).lastPathComponent)：\(error.localizedDescription)")
                    RunLog.warning(.source, "GitHub 音源同步失败 \(working.displayTitle)/\(path)：\(error.localizedDescription)")
                }
            }

            working.lastSyncAt = Date()
            if !failures.isEmpty {
                working.lastError = failures.count == 1
                    ? failures[0]
                    : String(localized: "\(failures.count) 个脚本同步失败：") + failures.joined(separator: "；")
            } else if summary.imported + summary.updated == 0 {
                working.lastError = SubscriptionError.emptyRepository.errorDescription
            } else {
                working.lastError = nil
            }
            RunLog.info(.source, "GitHub 音源同步 \(working.displayTitle)：新增 \(summary.imported)，更新 \(summary.updated)，跳过 \(summary.skipped)，失败 \(summary.failed)")
        } catch {
            summary.failed += 1
            working.lastError = error.localizedDescription
            RunLog.error(.source, "GitHub 音源同步失败 \(working.displayTitle)：\(error.localizedDescription)")
        }
        update(working)
        return summary
    }

    /// `.js` blobs under the subdirectory, smallest surprises first: sorted by
    /// path, `node_modules` ignored entirely, oversize files and anything past
    /// the per-repo cap counted as skipped.
    private static func candidatePaths(in tree: TreeResponse, subdirectory: String?,
                                       summary: inout GitHubSyncSummary) -> [String] {
        let prefix = subdirectory.map { $0 + "/" }
        var paths: [String] = []
        for entry in tree.tree where entry.type == "blob" && entry.path.lowercased().hasSuffix(".js") {
            if let prefix, !entry.path.hasPrefix(prefix) { continue }
            if entry.path.hasPrefix("node_modules/") || entry.path.contains("/node_modules/") { continue }
            if let size = entry.size, size > CustomSourceStore.maximumScriptSize {
                summary.skipped += 1
                continue
            }
            paths.append(entry.path)
        }
        paths.sort()
        if paths.count > maximumScriptsPerRepository {
            summary.skipped += paths.count - maximumScriptsPerRepository
            paths = Array(paths.prefix(maximumScriptsPerRepository))
        }
        return paths
    }

    /// A script is worth importing when it carries an LX header `@name` or
    /// talks to the `lx` global; everything else in the repo is skipped
    /// without bothering `CustomSourceStore`.
    static func looksLikeLXScript(_ text: String) -> Bool {
        if let name = CustomSourceStore.header(of: text)["name"],
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return text.contains("lx.") || text.contains("lx.on")
    }

    // MARK: - GitHub fetching

    /// Resolves the branch (the repo's default when unspecified) and lists the
    /// recursive tree. A branch name containing `/` cannot be told apart from
    /// the subdirectory in a `/tree/<branch>/<subdir>` URL, so on a 404 the
    /// split point is moved one component at a time until the tree resolves.
    private func fetchTree(for subscription: GitHubRepoSubscription) async throws
        -> (branch: String, subdirectory: String?, tree: TreeResponse) {
        let owner = subscription.owner
        let repo = subscription.repo
        guard let branch = subscription.branch else {
            let infoURL = try Self.apiURL(path: "repos/\(owner)/\(repo)")
            let info = try JSONDecoder().decode(RepositoryInfo.self, from: try await fetchData(infoURL))
            guard let defaultBranch = info.defaultBranch, !defaultBranch.isEmpty else {
                throw SubscriptionError.http(404)
            }
            let tree = try await fetchTree(owner: owner, repo: repo, branch: defaultBranch)
            return (defaultBranch, subscription.subdirectory, tree)
        }

        var attempts: [(branch: String, subdirectory: String?)] = [(branch, subscription.subdirectory)]
        var mergedBranch = branch
        var rest = subscription.subdirectory?.split(separator: "/").map(String.init) ?? []
        while !rest.isEmpty {
            mergedBranch += "/" + rest.removeFirst()
            attempts.append((mergedBranch, rest.isEmpty ? nil : rest.joined(separator: "/")))
        }
        var lastError: Error = SubscriptionError.http(404)
        for attempt in attempts {
            do {
                let tree = try await fetchTree(owner: owner, repo: repo, branch: attempt.branch)
                return (attempt.branch, attempt.subdirectory, tree)
            } catch let error as SubscriptionError {
                guard case .http(404) = error else { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private func fetchTree(owner: String, repo: String, branch: String) async throws -> TreeResponse {
        // The branch is one path component here, so its slashes are encoded.
        let url = try Self.apiURL(path: "repos/\(owner)/\(repo)/git/trees/\(Self.encodedComponent(branch))",
                                  query: "recursive=1")
        return try JSONDecoder().decode(TreeResponse.self, from: try await fetchData(url))
    }

    /// Raw file first; jsDelivr as a fallback for networks where
    /// `raw.githubusercontent.com` is unreachable. The imported source keeps
    /// the raw URL either way, so 「重新下载」 goes to the canonical address.
    private func downloadScript(owner: String, repo: String, branch: String, path: String) async throws -> Data {
        guard let raw = Self.rawURL(owner: owner, repo: repo, branch: branch, path: path),
              let mirror = Self.jsDelivrURL(owner: owner, repo: repo, branch: branch, path: path) else {
            throw SubscriptionError.invalidInput
        }
        do {
            return try await fetchData(raw)
        } catch {
            RunLog.warning(.source, "raw.githubusercontent.com 下载失败，改用 jsDelivr：\(path)（\(error.localizedDescription)）")
            return try await fetchData(mirror)
        }
    }

    private func fetchData(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Coda", forHTTPHeaderField: "User-Agent")
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
            if (http.statusCode == 403 || http.statusCode == 429), remaining == "0" {
                throw SubscriptionError.rateLimited
            }
            throw SubscriptionError.http(http.statusCode)
        }
        return data
    }

    /// Provenance identity of one script in one subscription. Owner/repo
    /// are case-insensitive on GitHub; branch and path are not.
    nonisolated static func origin(owner: String, repo: String, branch: String, path: String) -> String {
        "github:\(owner.lowercased())/\(repo.lowercased())@\(branch)/\(path)"
    }

    // MARK: - URLs

    private static func apiURL(path: String, query: String? = nil) throws -> URL {
        var text = "https://api.github.com/" + path
        if let query { text += "?" + query }
        guard let url = URL(string: text) else { throw SubscriptionError.invalidInput }
        return url
    }

    static func rawURL(owner: String, repo: String, branch: String, path: String) -> URL? {
        URL(string: "https://raw.githubusercontent.com/\(owner)/\(repo)/\(encodedPath(branch))/\(encodedPath(path))")
    }

    static func jsDelivrURL(owner: String, repo: String, branch: String, path: String) -> URL? {
        URL(string: "https://cdn.jsdelivr.net/gh/\(owner)/\(repo)@\(encodedPath(branch))/\(encodedPath(path))")
    }

    /// Percent-encodes each `/`-separated component, keeping the slashes.
    private static func encodedPath(_ path: String) -> String {
        path.split(separator: "/").map { encodedComponent(String($0)) }.joined(separator: "/")
    }

    private static func encodedComponent(_ component: String) -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        return component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }

    // MARK: - Parsing

    /// Accepts `owner/repo`, `owner/repo/subdir`, `github.com/owner/repo`,
    /// `https://github.com/owner/repo(.git)` and
    /// `https://github.com/owner/repo/tree/<branch>[/<subdir>]`
    /// (plus the `git@github.com:owner/repo.git` SSH spelling).
    static func parse(_ rawInput: String) throws -> ParsedRepository {
        var input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { throw SubscriptionError.invalidInput }
        if input.hasPrefix("git@github.com:") {
            input = String(input.dropFirst("git@github.com:".count))
        }

        let components: [String]
        if input.contains("://") {
            guard let url = URL(string: input),
                  let host = url.host?.lowercased(),
                  host == "github.com" || host == "www.github.com" else {
                throw SubscriptionError.invalidInput
            }
            components = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        } else {
            let path = input.split(separator: "?", maxSplits: 1).first.map(String.init) ?? input
            let pathOnly = path.split(separator: "#", maxSplits: 1).first.map(String.init) ?? path
            var parts = pathOnly.split(separator: "/").map(String.init)
            if parts.first?.lowercased() == "github.com" || parts.first?.lowercased() == "www.github.com" {
                parts.removeFirst()
            }
            components = parts.map { $0.removingPercentEncoding ?? $0 }
        }

        guard components.count >= 2 else { throw SubscriptionError.invalidInput }
        let owner = components[0]
        var repo = components[1]
        if repo.lowercased().hasSuffix(".git") { repo = String(repo.dropLast(4)) }
        guard Self.isValidName(owner), Self.isValidName(repo) else {
            throw SubscriptionError.invalidInput
        }

        var branch: String?
        var subdirectory: String?
        let rest = Array(components.dropFirst(2))
        if rest.first == "tree" {
            guard rest.count >= 2 else { throw SubscriptionError.invalidInput }
            branch = rest[1]
            if rest.count > 2 { subdirectory = rest.dropFirst(2).joined(separator: "/") }
        } else if !rest.isEmpty {
            // owner/repo/subdir shorthand; the branch stays the default.
            subdirectory = rest.joined(separator: "/")
        }
        if let branch, branch.isEmpty || branch == "." || branch == ".." {
            throw SubscriptionError.invalidInput
        }
        if let subdirectory,
           subdirectory.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) {
            throw SubscriptionError.invalidInput
        }
        return ParsedRepository(owner: owner, repo: repo, branch: branch, subdirectory: subdirectory)
    }

    private static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    // MARK: - Persistence

    private func update(_ subscription: GitHubRepoSubscription) {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) else { return }
        subscriptions[index] = subscription
        save()
    }

    private func save() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(subscriptions).write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
