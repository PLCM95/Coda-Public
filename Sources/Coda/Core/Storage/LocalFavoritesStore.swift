import Combine
import Foundation

/// Songs favorited inside Coda itself (「Coda 本地喜欢」), independent of any
/// platform account: no sign-in needed, and toggling here never touches a
/// platform's red-heart state. Most recently favorited first, persisted as
/// JSON in Application Support so the full track (including its platform
/// song payload) can be played back later.
///
/// The file is the only copy of these favorites, so it is never silently
/// discarded: every successful save also writes a `.bak` twin, and a main
/// file that no longer decodes is quarantined aside (never overwritten by
/// the next toggle) while the backup — or whatever tracks can still be
/// salvaged element by element — takes its place.
@MainActor
final class LocalFavoritesStore: ObservableObject {
    static let shared = LocalFavoritesStore()

    @Published private(set) var tracks: [Track] = []
    /// Bumped on every tracks mutation, so views can memoize derived
    /// arrays against an exact key instead of guessing from count/first/last.
    private(set) var tracksVersion = 0
    /// The last save failure, for any surface that wants to show it inline;
    /// failures are also toasted as they happen. Nil after a clean save.
    @Published private(set) var persistenceError: String?

    private let url: URL
    private var backupURL: URL { url.appendingPathExtension("bak") }
    /// A corrupt main file that could not be quarantined: saves must not
    /// overwrite it (it may be the only copy) until quarantine succeeds.
    private var mainFileBlocked = false
    private var persistGeneration = 0
    /// Serializes writes so rapid toggles land on disk in order; encoding
    /// happens on the main actor (small file), only the write is offloaded.
    private static let writeQueue = DispatchQueue(label: "coda.local-favorites.write", qos: .utility)

    init(url: URL = CodaPaths.applicationSupport.appendingPathComponent("local-favorites.json")) {
        self.url = url
        let loaded = Self.load(from: url)
        tracks = loaded.tracks
        mainFileBlocked = loaded.mainFileBlocked
        if loaded.needsRewrite, !tracks.isEmpty {
            // Make the recovery durable now; waiting for the next toggle
            // would lose salvaged tracks if the app quits first. A blocked
            // main file still keeps this save to the backup alone.
            persist()
        }
        if let notice = loaded.notice {
            // Deferred: the shared store is first touched while a view is
            // updating, and the toast host must not change mid-update.
            Task { @MainActor in ToastCenter.shared.show(notice) }
        }
    }

    func contains(_ trackID: Int) -> Bool {
        tracks.contains { $0.id == trackID }
    }

    func contains(_ track: Track) -> Bool {
        contains(track.id)
    }

    /// Adds the track at the front, or removes it if already favorited.
    /// Returns whether the track is favorited after the toggle.
    @discardableResult
    func toggle(_ track: Track) -> Bool {
        if contains(track.id) {
            remove(track)
            return false
        }
        tracks.insert(track, at: 0)
        tracksVersion += 1
        persist()
        return true
    }

    func remove(_ track: Track) {
        remove(id: track.id)
    }

    func remove(id: Int) {
        let updated = tracks.filter { $0.id != id }
        guard updated.count != tracks.count else { return }
        tracks = updated
        tracksVersion += 1
        persist()
    }

    // MARK: - Saving

    private func persist() {
        let data: Data
        do {
            data = try JSONEncoder().encode(tracks)
        } catch {
            // Supersede any in-flight save's outcome, which would
            // otherwise clear this failure when it lands.
            persistGeneration += 1
            reportFailure(String(localized: "本地喜欢保存失败：\(error.localizedDescription)"))
            return
        }
        persistGeneration += 1
        let generation = persistGeneration
        let url = url
        let backupURL = backupURL
        let blocked = mainFileBlocked
        Self.writeQueue.async { [weak self] in
            let outcome = Self.write(data, to: url, backup: backupURL, mainFileBlocked: blocked)
            Task { @MainActor [weak self] in
                // Rapid toggles queue in order on disk; only the newest
                // save's outcome describes the state the user is in now.
                guard let self, generation == persistGeneration else { return }
                mainFileBlocked = outcome.mainFileBlocked
                if let message = outcome.errorMessage {
                    reportFailure(message)
                } else {
                    persistenceError = nil
                }
            }
        }
    }

    private func reportFailure(_ message: String) {
        persistenceError = message
        ToastCenter.shared.show(message)
    }

    private struct WriteOutcome {
        var errorMessage: String?
        var mainFileBlocked: Bool
    }

    /// Runs on the write queue. The backup is written even when the main
    /// file cannot be, so the newest favorites survive somewhere on disk.
    private nonisolated static func write(_ data: Data, to url: URL, backup: URL,
                                          mainFileBlocked: Bool) -> WriteOutcome {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
        } catch {
            return WriteOutcome(
                errorMessage: String(localized: "本地喜欢保存失败：\(error.localizedDescription)"),
                mainFileBlocked: mainFileBlocked)
        }

        var blocked = mainFileBlocked
        if blocked {
            // Retry the quarantine the load could not do; only a preserved
            // copy of the corrupt file makes overwriting it safe.
            blocked = !quarantine(url)
            if blocked {
                let backupSaved = (try? data.write(to: backup, options: .atomic)) != nil
                return WriteOutcome(
                    errorMessage: backupSaved
                        ? String(localized: "本地喜欢原文件损坏且无法隔离，本次已先保存到备份文件")
                        : String(localized: "本地喜欢保存失败：原文件损坏且无法隔离，备份也未能写入"),
                    mainFileBlocked: true)
            }
        }

        do {
            try data.write(to: url, options: .atomic)
        } catch {
            let backupSaved = (try? data.write(to: backup, options: .atomic)) != nil
            return WriteOutcome(
                errorMessage: backupSaved
                    ? String(localized: "本地喜欢保存失败，已先保存到备份文件：\(error.localizedDescription)")
                    : String(localized: "本地喜欢保存失败：\(error.localizedDescription)"),
                mainFileBlocked: blocked)
        }
        do {
            try data.write(to: backup, options: .atomic)
        } catch {
            return WriteOutcome(
                errorMessage: String(localized: "本地喜欢已保存，但备份文件写入失败：\(error.localizedDescription)"),
                mainFileBlocked: blocked)
        }
        return WriteOutcome(errorMessage: nil, mainFileBlocked: blocked)
    }

    // MARK: - Loading and recovery

    private struct LoadResult {
        var tracks: [Track] = []
        var notice: String?
        var mainFileBlocked = false
        /// Recovered from salvage or the backup: write the main file back.
        var needsRewrite = false
    }

    /// A missing file with no backup is a fresh start. Anything else that
    /// cannot be read whole is quarantined before it can be overwritten,
    /// and recovery merges main salvage with the backup (whole, else salvaged).
    private nonisolated static func load(from url: URL) -> LoadResult {
        let backup = url.appendingPathExtension("bak")
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: url.path) {
            if let tracks = decode(url) {
                return LoadResult(tracks: tracks)
            }
            // Corrupt main file: read what can be salvaged, then preserve
            // the original aside before anything can overwrite it.
            let salvaged = salvage(url)
            let preserved = quarantine(url)
            // Merge, don't choose: salvage may hold a toggle the backup
            // never reached, and the backup may hold tracks salvage had
            // to drop. Salvaged order first, backup-only tracks after.
            let fromBackup = decode(backup) ?? salvage(backup)
            let recovered = deduplicated(salvaged + fromBackup)
            if !recovered.isEmpty {
                let notice: String
                if salvaged.isEmpty {
                    notice = preserved
                        ? String(localized: "本地喜欢文件损坏，已隔离原文件并从备份恢复")
                        : String(localized: "本地喜欢文件损坏且无法隔离，已从备份恢复，原文件保留未覆盖")
                } else {
                    notice = preserved
                        ? String(localized: "本地喜欢文件损坏，已隔离原文件并恢复了可读的歌曲")
                        : String(localized: "本地喜欢文件损坏且无法隔离，已恢复可读的歌曲，原文件保留未覆盖")
                }
                return LoadResult(tracks: recovered, notice: notice,
                                  mainFileBlocked: !preserved, needsRewrite: true)
            }
            return LoadResult(
                notice: preserved
                    ? String(localized: "本地喜欢文件损坏，已隔离原文件，未能恢复歌曲")
                    : String(localized: "本地喜欢文件损坏且无法隔离，原文件保留未覆盖"),
                mainFileBlocked: !preserved)
        }

        // No main file: a backup alone means an earlier quarantine (or a
        // save that only reached the backup); it is the favorites now.
        guard fileManager.fileExists(atPath: backup.path) else { return LoadResult() }
        if let tracks = decode(backup) {
            return LoadResult(tracks: tracks, needsRewrite: true)
        }
        let salvaged = salvage(backup)
        if !salvaged.isEmpty {
            _ = quarantine(backup)
            return LoadResult(
                tracks: salvaged,
                notice: String(localized: "本地喜欢备份损坏，已隔离原文件并恢复了可读的歌曲"),
                needsRewrite: true)
        }
        _ = quarantine(backup)
        return LoadResult(
            notice: String(localized: "本地喜欢备份损坏，已隔离原文件，未能恢复歌曲"))
    }

    /// Whole-file decode; ids are de-duplicated keeping the first
    /// (most recent) occurrence.
    private nonisolated static func decode(_ url: URL) -> [Track]? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([Track].self, from: data) else { return nil }
        return deduplicated(decoded)
    }

    /// Element-by-element decode for a file whose array no longer decodes
    /// whole (one track's payload changed shape): keep every track that
    /// still reads instead of losing the list to its worst element.
    private nonisolated static func salvage(_ url: URL) -> [Track] {
        guard let data = try? Data(contentsOf: url),
              let elements = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        let decoder = JSONDecoder()
        let tracks = elements.compactMap { element -> Track? in
            guard let elementData = try? JSONSerialization.data(withJSONObject: element) else { return nil }
            return try? decoder.decode(Track.self, from: elementData)
        }
        return deduplicated(tracks)
    }

    private nonisolated static func deduplicated(_ tracks: [Track]) -> [Track] {
        var seen = Set<Int>()
        return tracks.filter { seen.insert($0.id).inserted }
    }

    /// Moves a corrupt file aside under a unique name; falls back to a copy
    /// when the move fails. True only when a preserved copy exists, which
    /// is what makes overwriting the original safe.
    @discardableResult
    private nonisolated static func quarantine(_ url: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return true }
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(8)
        let base = url.deletingPathExtension().lastPathComponent
        let destination = url.deletingLastPathComponent()
            .appendingPathComponent("\(base).corrupt-\(stamp)-\(suffix).json")
        if (try? fileManager.moveItem(at: url, to: destination)) != nil { return true }
        return (try? fileManager.copyItem(at: url, to: destination)) != nil
    }
}
