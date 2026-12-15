import SwiftUI

/// Share lookups between visible cards and rows, scoped to the current login.
/// Resolved cover URLs persist on disk for a week: reopening the library
/// after a relaunch should not re-ask the platform for every card's cover
/// before the image itself can even start loading.
@MainActor
final class PlaylistArtworkStore {
    static let shared = PlaylistArtworkStore()
    private struct Key: Hashable {
        let id: Int
        let authentication: String?
    }
    private struct StoredEntry: Codable {
        var url: String
        var date: Date
    }
    private static let lifetime: TimeInterval = 7 * 86_400
    private static let capacity = 1_000
    private var cached: [Key: (url: String, date: Date)] = [:]
    private var pending: [Key: Task<String?, Never>] = [:]
    private var loadedFromDisk = false
    private var saveTask: Task<Void, Never>?

    private var fileURL: URL {
        CodaPaths.networkCache.appendingPathComponent("playlist-covers.json")
    }

    func cover(id: Int) async -> String? {
        loadFromDiskIfNeeded()
        let key = Key(id: id, authentication: MusicProviderContext.shared.authenticationKey)
        if let entry = cached[key], Date().timeIntervalSince(entry.date) < Self.lifetime { return entry.url }
        if let task = pending[key] { return await task.value }
        let task = Task { try? await MusicLibrary.playlistCover(id: id) }
        pending[key] = task
        let result = await task.value
        pending[key] = nil
        guard key.authentication == MusicProviderContext.shared.authenticationKey else { return nil }
        if let result {
            cached[key] = (result, Date())
            evictOverflow()
            scheduleSave()
        }
        return result
    }

    private func loadFromDiskIfNeeded() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode([String: StoredEntry].self, from: data) else { return }
        let now = Date()
        for (rawKey, entry) in stored where now.timeIntervalSince(entry.date) < Self.lifetime {
            guard let separator = rawKey.lastIndex(of: "|"),
                  let id = Int(rawKey[rawKey.index(after: separator)...]) else { continue }
            let authentication = String(rawKey[..<separator])
            cached[Key(id: id, authentication: authentication.isEmpty ? nil : authentication)] = (entry.url, entry.date)
        }
        evictOverflow()
    }

    /// Drops the oldest entries past the cap instead of clearing everything.
    private func evictOverflow() {
        guard cached.count > Self.capacity else { return }
        let oldest = cached.sorted { $0.value.date < $1.value.date }.prefix(cached.count - Self.capacity)
        for (key, _) in oldest { cached[key] = nil }
    }

    /// Coalesces bursts of resolutions into one small write.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            let stored = Dictionary(uniqueKeysWithValues: cached.map { key, entry in
                ("\(key.authentication ?? "")|\(key.id)", StoredEntry(url: entry.url, date: entry.date))
            })
            guard let data = try? JSONEncoder().encode(stored) else { return }
            let url = fileURL
            Task(priority: .utility) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

struct PlaylistArtwork: View {
    let coverURL: URL?
    let playlistID: Int?
    var pixelSize: Int = 384
    var animated = true
    @State private var resolvedURL: URL?
    @State private var resolvedID: Int?

    init(coverURL: URL?, playlistID: Int?, pixelSize: Int = 384, animated: Bool = true) {
        self.coverURL = coverURL
        self.playlistID = playlistID
        self.pixelSize = pixelSize
        self.animated = animated
    }

    init(playlist: PlaylistSummary, pixelSize: Int, animated: Bool = true) {
        self.init(coverURL: playlist.coverURL?.resizedImageURL(pixelSize),
                  playlistID: playlist.id, pixelSize: pixelSize, animated: animated)
    }

    var body: some View {
        if let coverURL {
            CachedAsyncImage(url: coverURL, animated: animated)
        } else {
            CachedAsyncImage(url: resolvedID == playlistID ? resolvedURL : nil, animated: animated)
                .task(id: lookupKey) {
                    guard let playlistID else { return }
                    let result = await PlaylistArtworkStore.shared.cover(id: playlistID)
                    guard !Task.isCancelled else { return }
                    resolvedURL = result?.resizedImageURL(pixelSize)
                    resolvedID = playlistID
                }
        }
    }

    private var lookupKey: String {
        "\(playlistID ?? 0)|\(MusicProviderContext.shared.authenticationKey ?? "")"
    }
}
