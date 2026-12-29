import Foundation
#if os(iOS)
import WebKit
#endif

@MainActor
final class StorageSpaceModel: ObservableObject {
    @Published private(set) var snapshot: StorageUsageSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var isClearing = false
    @Published private(set) var clearingCategory: StorageCategory?
    @Published private(set) var isClearingAllCache = false
    @Published private(set) var message: String?
    private let reader: StorageUsageReader
    private let audio: OfflineStore
    private let images: ImageCache

    init(reader: StorageUsageReader? = nil, audio: OfflineStore = .shared, images: ImageCache = .shared) {
        self.audio = audio
        self.images = images
        let musicCaches = Self.musicCacheDirectories
        self.reader = reader ?? StorageUsageReader(
            roots: CodaPaths.storageRoots + [images.directory, Bundle.main.bundleURL] + musicCaches,
            imageDirectory: images.directory, musicCacheDirectories: musicCaches,
            downloadDirectory: audio.directory.appendingPathComponent("downloads"),
            volumeURL: CodaPaths.applicationSupport,
            documentsDirectory: Self.documentsDirectory,
            cachedMetadataDirectory: CodaPaths.applicationSupport.appendingPathComponent("Offline/metadata"),
            appDataLocations: Self.appDataLocations)
    }

    /// Resumable prefetch partials (`.part` + sidecar) live directly
    /// under Caches, outside the namespaced folders. They are song
    /// bytes, so they count and clear with the song cache row.
    nonisolated static var prefetchPartialDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodaPrefetchPartial", isDirectory: true)
    }

    /// The song cache the player on this platform actually writes to.
    static var musicCacheDirectories: [URL] {
        // Decrypted Qishui songs are played from the temporary folder.
        // Decrypted/whole-file playback copies are song cache too:
        // refetchable, so they count and clear with this row instead
        // of swelling the undeletable bucket.
        [AudioCache.shared.directory, ContentDecryption.qishuiDirectory,
         CodaDirectories.caches("DecryptedPlayback"), CodaDirectories.caches("WholeFilePlayback"),
         prefetchPartialDirectory]
    }

    /// Partials older than a week are dead weight: the stream address
    /// and ETag they resume against have long expired. The prefetcher
    /// prunes on each transfer; pruning here too covers a user who
    /// opens this page without playing anything since.
    nonisolated static func pruneExpiredPartials() {
        let manager = FileManager.default
        let directory = prefetchPartialDirectory
        guard let files = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let modified, modified < cutoff { try? manager.removeItem(at: file) }
        }
    }

    /// Where each kind of app data lives. Paths not listed count as `.other`.
    static var appDataLocations: [AppDataLocation] {
        let support = CodaPaths.applicationSupport
        let network = CodaPaths.networkCache
        func at(_ kind: AppDataKind, _ base: URL, _ names: String...) -> [AppDataLocation] {
            names.map { AppDataLocation(kind: kind, url: base.appendingPathComponent($0)) }
        }
        #if os(iOS)
        // Temporary files share the network-cache row; clearing still
        // keeps recent files there (see clear).
        let temporary = [AppDataLocation(kind: .networkCache, url: FileManager.default.temporaryDirectory)]
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // Same kind, one row: interface responses, the AMLL lyrics index
        // and web-view data are all network cache. WebKit is counted here
        // but cleared through its own API (cache types only, login data
        // stays), never by deleting the folder; see clear.
        let webCache = [AppDataLocation(kind: .networkCache, url: caches.appendingPathComponent("AMLL", isDirectory: true)),
                        AppDataLocation(kind: .networkCache, url: library.appendingPathComponent("WebKit", isDirectory: true))]
        // Small non-deletable files merged into the 设置与其他 row:
        // preferences and launch snapshots are system-written, the rest
        // is the playback queue and subscription records. Registering
        // them states the intent; the row still gets no clear button.
        let smallFiles = [AppDataLocation(kind: .other, url: library.appendingPathComponent("Preferences", isDirectory: true)),
                          AppDataLocation(kind: .other, url: library.appendingPathComponent("SplashBoard", isDirectory: true))]
            + at(.other, support, "player-state.json", "player-position.json")
        #else
        let temporary: [AppDataLocation] = []
        let webCache: [AppDataLocation] = []
        let smallFiles: [AppDataLocation] = []
        #endif
        return temporary
            + at(.library, support, "playlists", "platform-catalog.json")
            + at(.networkCache, network, "Cache.db", "Cache.db-shm", "Cache.db-wal", "fsCachedData",
                 "playlist-covers.json", "PluginStaging")
            + at(.networkCache, support, "Playback")
            + webCache
            // AutoMix writes its analysis snapshots to Caches/automix-analysis;
            // support/Analysis is the legacy location, kept so old data still
            // counts here and clears with it. Deleting snapshots is safe while
            // an analysis runs: results live in memory, loads tolerate missing
            // files, and the next store recreates the folder.
            + at(.analysis, network, "automix-analysis")
            + at(.analysis, support, "Analysis")
            + at(.models, support, "Models")
            + at(.diagnostics, support, "Diagnostics", "seamtraces", "taps", "automix-feedback.jsonl")
            + at(.diagnostics, network, "playback-diagnostics.log")
            // Cached songs' lyrics/artwork (Offline/metadata) count with
            // the image cache in the reader, not here; the rest of
            // Offline is the download index.
            + at(.offlineIndex, support, "Offline")
            // Display-only rows: deleting these loses user data (ranking/
            // report history, installed plugins and sources, playback
            // history), so they never get a clear button.
            + at(.listeningLog, support, "ListeningLog", "playback-history.json", "recent-collections.json")
            + at(.plugins, support, "Plugins", "PluginData", "CustomSources")
            + at(.account, support, "cookies.json", "account-snapshot.json", "device-id")
            + smallFiles
            + [AppDataLocation(kind: .application, url: Bundle.main.bundleURL)]
    }

    nonisolated static var documentsDirectory: URL? {
        #if os(iOS)
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        #else
        nil
        #endif
    }

    @Published private(set) var clearingAppData: AppDataKind?

    /// Files written this recently may belong to a song that is playing or a
    /// download in flight, so clearing leaves them for the next time.
    static let inUseWindow: TimeInterval = 10 * 60

    func clear(_ item: StorageItem) async {
        switch item {
        case .allCache: await clearAllCache()
        case .cache(let category): await clear(category)
        case .appData(let kind): await clear(kind)
        }
    }

    /// One-click global cache clear: every merged cache item except
    /// audio analysis and diagnostics, which stay separate rows.
    /// Sequential through the existing per-item paths so each keeps
    /// its own safeguards (recent-file window, WebKit cache types,
    /// downloaded metadata sparing).
    func clearAllCache() async {
        guard !isClearing, !isLoading else { return }
        isClearingAllCache = true
        defer { isClearingAllCache = false }
        await clear(.musicCache)
        await clear(.imageCache)
        for kind in AppDataKind.visible where kind.isDeletable && kind != .diagnostics && kind != .analysis {
            await clear(kind)
        }
        message = String(localized: "全部缓存已清除")
        RunLog.info(.storage, "全部缓存已清除")
        await reload(clearMessage: false)
    }

    /// Deletes one rebuildable kind of app data. Folders are emptied rather
    /// than removed, so stores that created them at launch keep writing.
    func clear(_ kind: AppDataKind) async {
        guard kind.isDeletable, !isClearing, !isLoading else { return }
        isClearing = true
        clearingAppData = kind
        message = nil
        defer { isClearing = false; clearingAppData = nil }
        if kind == .networkCache {
            URLCache.shared.removeAllCachedResponses()
            await Self.clearWebCache()
        }
        if kind == .updatePackages {
            let failed = await Task.detached(priority: .userInitiated) { Self.removeUpdatePackages() }.value
            message = failed ? String(localized: "部分数据未能删除") : String(localized: "已删除\(kind.title)")
            RunLog.write(failed ? .warning : .info, .storage, failed ? "删除\(kind.title)：部分数据未能删除" : "已删除\(kind.title)")
            await reload(clearMessage: false)
            return
        }
        // The WebKit folder is counted as network cache but must not be
        // deleted as files; clearWebCache above handles its cache types.
        // The temporary folder shares this row but keeps recent files:
        // they may belong to a playing song or a download in flight.
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL
        let locations = Self.appDataLocations.filter { $0.kind == kind && $0.url.lastPathComponent != "WebKit" }
        let urls = locations.filter { $0.url.standardizedFileURL != temporary }.map(\.url)
        let hasTemporary = locations.contains { $0.url.standardizedFileURL == temporary }
        let cutoff = Date().addingTimeInterval(-Self.inUseWindow)
        let failed = await Task.detached(priority: .userInitiated) {
            var failed = Self.remove(urls)
            if hasTemporary {
                failed = Self.remove([temporary], keepingModifiedAfter: cutoff,
                                     sparing: [ContentDecryption.qishuiDirectory]) || failed
            }
            return failed
        }.value
        message = failed ? String(localized: "部分数据未能删除") : String(localized: "已删除\(kind.title)")
        RunLog.write(failed ? .warning : .info, .storage, failed ? "删除\(kind.title)：部分数据未能删除" : "已删除\(kind.title)")
        await reload(clearMessage: false)
    }

    /// Web-view cache only: cookies and site storage (plugin logins)
    /// are not cache and stay.
    @MainActor static func clearWebCache() async {
        #if os(iOS)
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
                                  WKWebsiteDataTypeOfflineWebApplicationCache, WKWebsiteDataTypeFetchCache]
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
        #endif
    }

    /// Deletes update IPAs under Documents, matching how the reader
    /// counts them. Nothing else in Documents is touched.
    nonisolated static func removeUpdatePackages() -> Bool {
        guard let documents = documentsDirectory,
              let files = FileManager.default.enumerator(at: documents, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                  options: [], errorHandler: { _, _ in true }) else { return false }
        var packages: [URL] = []
        for case let url as URL in files {
            let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard url.pathExtension.lowercased() == "ipa",
                  info?.isRegularFile == true, info?.isSymbolicLink != true else { continue }
            packages.append(url)
        }
        var failed = false
        for url in packages {
            do { try FileManager.default.removeItem(at: url) } catch {
                if (error as NSError).code != NSFileNoSuchFileError { failed = true }
            }
        }
        return failed
    }

    /// Empties folders and removes files. With a cutoff, recently written
    /// files are kept, and folders are entered rather than removed whole.
    nonisolated static func remove(_ urls: [URL], keepingModifiedAfter cutoff: Date? = nil, sparing: [URL] = []) -> Bool {
        let manager = FileManager.default
        let spared = Set(sparing.map(\.standardizedFileURL.path))
        var failed = false
        func delete(_ target: URL) {
            do { try manager.removeItem(at: target) } catch {
                if (error as NSError).code != NSFileNoSuchFileError { failed = true }
            }
        }
        func empty(_ directory: URL) {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
            for child in (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? [] {
                guard !spared.contains(child.standardizedFileURL.path) else { continue }
                let info = try? child.resourceValues(forKeys: Set(keys))
                guard let cutoff else { delete(child); continue }
                if info?.isDirectory == true, info?.isSymbolicLink != true {
                    empty(child)
                    if (try? manager.contentsOfDirectory(atPath: child.path))?.isEmpty == true { try? manager.removeItem(at: child) }
                } else if (info?.contentModificationDate ?? .distantFuture) < cutoff {
                    delete(child)
                }
            }
        }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { empty(url) } else { delete(url) }
        }
        return failed
    }

    func reload(clearMessage: Bool = true) async {
        guard !isLoading else { return }
        if clearMessage { message = nil }
        isLoading = true
        defer { isLoading = false }
        await Task.detached(priority: .utility) { Self.pruneExpiredPartials() }.value
        do {
            let files = try await audio.storageFiles()
            snapshot = await reader.read(audioFiles: files)
        } catch {
            // Image usage remains useful when the audio index cannot be read.
            var result = await reader.read(audioFiles: [])
            result.partial = true
            result.unavailableCategories = [.musicCache, .downloads, .appData]
            snapshot = result
            message = String(localized: "部分存储信息不可用")
        }
    }

    func clear(_ category: StorageCategory) async {
        guard !isClearing, !isLoading else { return }
        isClearing = true
        clearingCategory = category
        message = nil
        defer { isClearing = false; clearingCategory = nil }
        do {
            switch category {
            case .imageCache:
                try await images.clear()
                MotionCoverStore.shared.clear()
                // Same row: cached songs' lyrics/artwork, sparing downloads'.
                await DownloadManager.shared.clearCachedMetadata()
                message = String(localized: "图片与歌词缓存已清除")
            case .musicCache:
                try await AudioCache.shared.clear()
                let cutoff = Date().addingTimeInterval(-Self.inUseWindow)
                _ = await Task.detached(priority: .userInitiated) {
                    Self.remove([ContentDecryption.qishuiDirectory,
                                 CodaDirectories.caches("DecryptedPlayback"),
                                 CodaDirectories.caches("WholeFilePlayback"),
                                 Self.prefetchPartialDirectory],
                                keepingModifiedAfter: cutoff)
                }.value
                await DownloadManager.shared.refreshCachedTracks()
                message = String(localized: "歌曲缓存已清除")
            default: return
            }
            RunLog.info(.storage, message ?? "已清除缓存")
        } catch {
            message = String(localized: "缓存清除失败")
            RunLog.error(.storage, "清除缓存失败：\(RunLog.describe(error))")
        }
        await reload(clearMessage: false)
    }
}
