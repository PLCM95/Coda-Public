import Combine
import Foundation
import os.log

/// A recently played playlist or album kept across platforms for the Library's
/// "最近播放" shelf.
struct RecentCollectionItem: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, Hashable {
        case playlist
        case album
        case likedSongs
    }

    let kind: Kind
    let itemID: Int
    let name: String
    var coverURL: String?
    let provider: MusicProvider
    let playedAt: Date
    var trackCount: Int? = nil

    var id: String { "\(kind.rawValue):\(itemID)" }
    var destination: Destination {
        switch kind {
        case .playlist: return .playlist(itemID)
        case .album: return .album(itemID)
        case .likedSongs: return .likedSongs
        }
    }
    var kindLabel: String {
        switch kind {
        case .playlist: return String(localized: "歌单")
        case .album: return String(localized: "专辑")
        case .likedSongs: return String(localized: "本地喜欢")
        }
    }
}

/// Cross-platform history of recently played playlists and albums (newest first, max 12).
@MainActor
final class RecentCollectionHistory: ObservableObject {
    static let shared = RecentCollectionHistory(
        file: CodaPaths.applicationSupport.appendingPathComponent("recent-collections.json")
    )
    nonisolated static let limit = 12

    private nonisolated static let log = Logger(subsystem: "wow.caicai.coda", category: "recent-collections")

    @Published private(set) var items: [RecentCollectionItem] = []
    private let file: URL
    private var isLoaded = false
    private var writing: Task<Void, Never>?
    private var knownCovers: [String: String] = [:]
    private var verifiedIDs: Set<String> = []
    private var verifyingIDs: Set<String> = []

    init(file: URL) {
        self.file = file
        self.items = Self.read(file)
        self.isLoaded = true
    }

    func record(context: PlayContext, coverURL: String?, provider: MusicProvider?) {
        let kind: RecentCollectionItem.Kind
        switch context.kind {
        case .playlist: kind = .playlist
        case .album: kind = .album
        default: return
        }
        guard context.id != 0 else { return }
        let resolvedProvider = provider
            ?? PlatformCatalogStore.shared.provider(ofID: context.id)
            ?? .netease
        let authoritative = lookupAuthoritativeCover(kind: kind, id: context.id, provider: resolvedProvider)
        if let authoritative {
            let key = "\(kind.rawValue):\(context.id)"
            knownCovers[key] = authoritative
            verifiedIDs.insert(key)
        }
        let existingCover = items.first { $0.kind == kind && $0.itemID == context.id }?.coverURL
        let fallbackCover = (coverURL?.isEmpty == false ? coverURL : nil)
        let resolvedCover = authoritative ?? existingCover ?? fallbackCover
        let item = RecentCollectionItem(
            kind: kind,
            itemID: context.id,
            name: context.name,
            coverURL: resolvedCover,
            provider: resolvedProvider,
            playedAt: .now
        )
        items = Array(([item] + items.filter { !($0.kind == kind && $0.itemID == context.id) }).prefix(Self.limit))
        save()
        if self === Self.shared, authoritative == nil {
            verifyCover(for: item)
        }
    }

    /// Records playback from the local-only 「我喜欢的音乐」 page.
    func recordLikedSongs(trackCount: Int) {
        let item = RecentCollectionItem(
            kind: .likedSongs,
            itemID: 0,
            name: String(localized: "我喜欢的音乐"),
            coverURL: nil,
            provider: AccountStore.shared.provider,
            playedAt: .now,
            trackCount: trackCount > 0 ? trackCount : items.first(where: { $0.kind == .likedSongs })?.trackCount
        )
        items = Array(([item] + items.filter { $0.kind != .likedSongs }).prefix(Self.limit))
        save()
    }

    /// Keeps the local liked songs track count fresh, including falling to
    /// zero when the last local favorite is removed.
    func updateLikedSongsCount(_ count: Int) {
        guard let idx = items.firstIndex(where: { $0.kind == .likedSongs }),
              items[idx].trackCount != count else { return }
        items[idx].trackCount = count
        save()
    }

    /// Records the collection's own cover (from its detail page or library model)
    /// so song-row taps never fall back to an individual track's album cover.
    func rememberCover(kind: RecentCollectionItem.Kind, id: Int, coverURL: String?) {
        guard id != 0, let coverURL, !coverURL.isEmpty else { return }
        let key = "\(kind.rawValue):\(id)"
        knownCovers[key] = coverURL
        verifiedIDs.insert(key)
        guard let idx = items.firstIndex(where: { $0.kind == kind && $0.itemID == id }),
              items[idx].coverURL != coverURL else { return }
        items[idx].coverURL = coverURL
        save()
    }

    func updateCover(kind: RecentCollectionItem.Kind, id: Int, coverURL: String?) {
        rememberCover(kind: kind, id: id, coverURL: coverURL)
    }

    /// Repairs any previously saved entries whose cover was polluted by a track's album art.
    func refreshCoversIfNeeded() {
        for item in items where item.kind != .likedSongs && !verifiedIDs.contains(item.id) {
            if let local = lookupAuthoritativeCover(kind: item.kind, id: item.itemID, provider: item.provider) {
                rememberCover(kind: item.kind, id: item.itemID, coverURL: local)
            } else {
                verifyCover(for: item)
            }
        }
    }

    private func lookupAuthoritativeCover(kind: RecentCollectionItem.Kind, id: Int, provider: MusicProvider) -> String? {
        let key = "\(kind.rawValue):\(id)"
        if let known = knownCovers[key], !known.isEmpty { return known }
        switch kind {
        case .playlist:
            if let cover = PlatformCatalogStore.shared.likedCover(for: id), !cover.isEmpty { return cover }
            if let summary = AccountStore.shared.userPlaylists.first(where: { $0.id == id }),
               let cover = summary.coverURL, !cover.isEmpty { return cover }
            if let summary = AggregateMode.shared.playlists(of: provider).first(where: { $0.id == id }),
               let cover = summary.coverURL, !cover.isEmpty { return cover }
            return nil
        case .album:
            if let album = AccountStore.shared.likedAlbums.first(where: { $0.id == id }),
               let cover = album.picUrl, !cover.isEmpty { return cover }
            for group in AggregateCollections.shared.albums where group.hits.contains(where: { $0.item.id == id }) {
                if let hit = group.hits.first(where: { $0.item.id == id }),
                   let cover = hit.item.picUrl, !cover.isEmpty { return cover }
                if let cover = group.shown.picUrl, !cover.isEmpty { return cover }
            }
            return nil
        case .likedSongs:
            return nil
        }
    }

    private func verifyCover(for item: RecentCollectionItem) {
        guard item.kind != .likedSongs else { return }
        guard !verifiedIDs.contains(item.id), !verifyingIDs.contains(item.id) else { return }
        if DownloadManager.shared.network.isKnown && !DownloadManager.shared.network.connected { return }
        verifyingIDs.insert(item.id)
        Task { @MainActor [weak self] in
            defer { self?.verifyingIDs.remove(item.id) }
            let fetched: String? = await MusicProviderContext.scope(item.provider) { () async -> String? in
                switch item.kind {
                case .playlist:
                    if let liked = PlatformCatalogStore.shared.likedCover(for: item.itemID), !liked.isEmpty {
                        return liked
                    }
                    return try? await MusicLibrary.playlistCover(id: item.itemID)
                case .album:
                    return (try? await MusicLibrary.album(id: item.itemID))?.album.picUrl
                case .likedSongs:
                    return nil
                }
            }
            guard let self, let fetched, !fetched.isEmpty else { return }
            self.rememberCover(kind: item.kind, id: item.itemID, coverURL: fetched)
        }
    }

    func remove(_ item: RecentCollectionItem) {
        let before = items.count
        items.removeAll { $0.kind == item.kind && $0.itemID == item.itemID }
        if items.count != before { save() }
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let before = items.count
        items.removeAll { ids.contains($0.id) }
        if items.count != before { save() }
    }

    private nonisolated static func read(_ file: URL) -> [RecentCollectionItem] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        guard let decoded = try? JSONDecoder().decode([RecentCollectionItem].self, from: data) else {
            log.error("The saved recent collections file is damaged; starting over")
            return []
        }
        return Array(decoded.prefix(limit))
    }

    private func save() {
        let snapshot = items
        let previous = writing
        writing = Task.detached(priority: .utility) { [file] in
            await previous?.value
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
                try DownloadFileProtection.protect(file)
            } catch {
                Self.log.error("Recent collections were not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
