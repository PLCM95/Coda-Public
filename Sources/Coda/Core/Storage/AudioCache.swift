import Foundation

enum AudioCacheSource: Codable, Equatable, Sendable {
    /// The track's own platform, whichever it is (the name predates the others).
    case netease
    /// Served by another platform or a custom source, named for display.
    case external(String)

    private enum CodingKeys: String, CodingKey {
        case netease, external
        /// The key builds before 0.1.6 beta3 wrote for `external`.
        case legacyExternal = "unblock"
    }

    private enum NameKeys: String, CodingKey { case name = "_0" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        for key in [CodingKeys.external, .legacyExternal] where container.contains(key) {
            let nested = try container.nestedContainer(keyedBy: NameKeys.self, forKey: key)
            self = .external(try nested.decode(String.self, forKey: .name))
            return
        }
        guard container.contains(.netease) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown audio cache source"))
        }
        self = .netease
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .netease:
            _ = container.nestedContainer(keyedBy: NameKeys.self, forKey: .netease)
        case .external(let name):
            var nested = container.nestedContainer(keyedBy: NameKeys.self, forKey: .external)
            try nested.encode(name, forKey: .name)
        }
    }
}

struct AudioCacheMetadata: Codable, Equatable, Sendable {
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    let contentType: String?
    let fileName: String
    let byteCount: Int64
    let completedAt: Date
    /// Bits per second the source reported for this stream; absent in older
    /// entries and when the source reported none.
    var servedBitrate: Int? = nil
    /// The source that served the file and, for a custom source, the script,
    /// platform and tier; absent in older entries and for the track's own platform.
    var sourceID: String? = nil
    var pin: CustomSourcePin? = nil
    /// The goal the file was the best answer for, when every source was asked
    /// for it (`bestCheckedAt` says when): until that goes stale, playback
    /// takes this copy for the same goal without asking again.
    var bestFor: QualityRace.Goal? = nil
    var bestCheckedAt: Date? = nil
}

/// Where a cached file came from, and whether it was the best on offer.
struct AudioCacheOrigin: Sendable, Equatable {
    var sourceID: AudioSourceID? = nil
    var pin: CustomSourcePin? = nil
    /// The goal of a full resolution that chose this stream; nil when the
    /// user picked it, or after a better source failed.
    var bestFor: QualityRace.Goal? = nil
}

struct AudioCacheEntry: Sendable {
    let fileURL: URL
    let metadata: AudioCacheMetadata
}

struct AudioCacheWriteSession: Sendable {
    let id: UUID
    let partialFileURL: URL
    let finalFileURL: URL
    let trackID: Int
    let requestedQuality: String
    let servedQuality: String?
    let source: AudioCacheSource
    var servedBitrate: Int? = nil
    var origin = AudioCacheOrigin()
}

enum AudioCacheCommitResult: Sendable {
    case retained(entry: AudioCacheEntry, leaseID: UUID)
    /// The cache must not retain this entry, but its partial file remains
    /// available until the resource loader switches to direct streaming.
    case deferredDiscard
    /// The latest cache limit rejects this entry, but its partial file remains
    /// available until the resource loader switches to direct streaming.
    case rejectedForCurrentLimit
}

enum AudioCacheError: LocalizedError {
    case emptyFile
    case invalidFileName
    case missingWriteSession
    case writeFileCreationFailed(URL)
    /// The song's cached copy is better than this stream: it is kept.
    case keepsBetterCopy

    var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "Audio cache rejected an empty response."
        case .invalidFileName:
            return "Audio cache metadata contains an invalid file name."
        case .missingWriteSession:
            return "Audio cache write session is no longer active."
        case .writeFileCreationFailed(let url):
            return "Audio cache could not create \(url.lastPathComponent)."
        case .keepsBetterCopy:
            return "Audio cache already holds a better copy of this track."
        }
    }
}

/// Disk-backed, size-bounded audio cache. Completed entries are keyed by track
/// id, while their metadata preserves the requested quality and the source
/// the file came from.
actor AudioCache {
    static let shared = AudioCache()
    static let defaultMaximumSizeMB = 500

    private let fileManager: FileManager
    private let cacheDirectory: URL
    private let partialDirectory: URL
    private var activeWrites: [UUID: AudioCacheWriteSession] = [:]
    private var clearAfterWrite: Set<UUID> = []
    private struct IndexedEntry {
        var entry: AudioCacheEntry
        var allocatedBytes: Int64
        var modifiedAt: Date
    }

    private var leases: [UUID: URL] = [:]
    /// Bytes each active write has reserved against the budget, keyed by
    /// session id. A writer reserves its file's total length before
    /// downloading fill chunks, so concurrent writers cannot each pass
    /// a size check and together exceed the limit; the reservation is
    /// released on commit/discard. Unreserved active partials still
    /// count at their allocated size in `enforce`.
    private var writeReservations: [UUID: Int64] = [:]
    private var clearAfterRelease: Set<URL> = []
    private var maximumSizeMB = AudioCache.defaultMaximumSizeMB
    private var index: [Int: IndexedEntry]?
    private var totalIndexedBytes: Int64 = 0

    /// Where the cache lives, for storage accounting.
    nonisolated var directory: URL { cacheDirectory }

    init(cacheDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.cacheDirectory = cacheDirectory ?? fileManager.urls(
            for: .cachesDirectory, in: .userDomainMask
        )[0].appendingPathComponent(CodaIdentity.namespace + "/audio", isDirectory: true)
        partialDirectory = self.cacheDirectory.appendingPathComponent("partial", isDirectory: true)
    }

    func entry(
        for trackID: Int,
        requestedQuality: String,
        requiresServedQuality: Bool = false
    ) throws -> AudioCacheEntry? {
        let all = try entries(for: trackID)
        let match: AudioCacheEntry?
        if requiresServedQuality {
            match = all.first { $0.metadata.servedQuality == requestedQuality }
        } else {
            match = all.first { $0.metadata.servedQuality == requestedQuality }
                ?? all.first { $0.metadata.requestedQuality == requestedQuality }
        }
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func entry(for trackID: Int, quality: AudioQuality) throws -> AudioCacheEntry? {
        let all = try entries(for: trackID)
        let match = all.first { $0.metadata.servedQuality == quality.rawValue }
            ?? all.first { $0.metadata.requestedQuality == quality.rawValue }
        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    func cachedQualities(for trackID: Int) throws -> Set<AudioQuality> {
        Set(try entries(for: trackID).compactMap { entry in
            AudioQuality(rawValue: entry.metadata.servedQuality ?? entry.metadata.requestedQuality)
        })
    }

    func cachedEntries(for trackID: Int) throws -> [AudioCacheEntry] {
        try entries(for: trackID)
    }

    func bestEntry(for trackID: Int, minimumQuality: AudioQuality? = nil) throws -> AudioCacheEntry? {
        let all = try entries(for: trackID)
        guard !all.isEmpty else { return nil }

        let match: AudioCacheEntry?
        if let minimumQuality {
            let minRank = AudioQuality.allCases.firstIndex(of: minimumQuality) ?? 0
            if let exact = all.first(where: { $0.metadata.servedQuality == minimumQuality.rawValue })
                ?? all.first(where: { $0.metadata.requestedQuality == minimumQuality.rawValue }) {
                match = exact
            } else {
                match = all
                    .filter { Self.qualityRank($0.metadata.servedQuality ?? $0.metadata.requestedQuality) >= minRank }
                    .max { lhs, rhs in
                        let lRank = Self.qualityRank(lhs.metadata.servedQuality ?? lhs.metadata.requestedQuality)
                        let rRank = Self.qualityRank(rhs.metadata.servedQuality ?? rhs.metadata.requestedQuality)
                        if lRank != rRank { return lRank < rRank }
                        return lhs.metadata.completedAt < rhs.metadata.completedAt
                    }
            }
        } else {
            match = all.max { lhs, rhs in
                let lRank = Self.qualityRank(lhs.metadata.servedQuality ?? lhs.metadata.requestedQuality)
                let rRank = Self.qualityRank(rhs.metadata.servedQuality ?? rhs.metadata.requestedQuality)
                if lRank != rRank { return lRank < rRank }
                return lhs.metadata.completedAt < rhs.metadata.completedAt
            }
        }

        guard let match else { return nil }
        try touch(match.fileURL)
        return match
    }

    /// How long "the best on offer" is believed before the sources are asked again.
    static let bestLifetime: TimeInterval = 3 * 24 * 3600

    /// The song's cached copy when it is good enough for `goal`, judged by the
    /// tier it actually serves rather than the tier it was asked for: one that
    /// meets the goal's tier, or one that was the best every source had for
    /// the same goal or a higher one, within `bestLifetime`.
    func entry(for trackID: Int, goal: QualityRace.Goal, now: Date = Date()) throws -> AudioCacheEntry? {
        guard let entry = try entries(for: trackID).first(where: { Self.satisfies($0.metadata, goal: goal, now: now) }) else { return nil }
        try touch(entry.fileURL)
        return entry
    }

    nonisolated static func satisfies(_ metadata: AudioCacheMetadata, goal: QualityRace.Goal,
                                      now: Date = Date()) -> Bool {
        let served = metadata.servedQuality.flatMap(AudioQuality.init(rawValue:))
        if goal.meetsTier(served) { return true }
        guard served != nil else { return false }
        if let best = metadata.bestFor, let checked = metadata.bestCheckedAt,
           now.timeIntervalSince(checked) < bestLifetime, best.covers(goal) { return true }
        return false
    }

    /// Whether a stream served at `served` would replace the song's cached
    /// copy: never with a worse one. A stream of unknown tier ranks lowest.
    func keeps(trackID: Int, served: String?) throws -> Bool {
        guard let previous = try bestEntry(for: trackID) else { return true }
        return Self.rank(served) >= Self.rank(previous.metadata.servedQuality)
    }

    nonisolated static func rank(_ quality: String?) -> Int {
        quality.flatMap(AudioQuality.init(rawValue:)).map(DownloadSourceSearch.rank) ?? -1
    }

    /// Whether a copy served at `served` meets the tier asked for: that tier
    /// or a better one. A copy whose tier is unknown does not.
    nonisolated static func serves(_ served: String?, _ requested: String) -> Bool {
        guard let served = served.flatMap(AudioQuality.init(rawValue:)) else { return false }
        guard let requested = AudioQuality(rawValue: requested) else { return served.rawValue == requested }
        return DownloadSourceSearch.rank(served) >= DownloadSourceSearch.rank(requested)
    }

    func fallbackEntry(for trackID: Int) throws -> AudioCacheEntry? {
        try bestEntry(for: trackID, minimumQuality: nil)
    }

    private func entries(for trackID: Int) throws -> [AudioCacheEntry] {
        try ensureDirectories()
        let contents = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        )
        let legacyName = "\(trackID).json"
        let prefix = "\(trackID)-"
        let metadataFiles = contents.filter { url in
            guard url.pathExtension == "json" else { return false }
            let name = url.lastPathComponent
            return name == legacyName || name.hasPrefix(prefix)
        }
        var results: [AudioCacheEntry] = []
        for url in metadataFiles {
            if let entry = try loadEntry(at: url, trackID: trackID) {
                results.append(entry)
            }
        }
        return results.sorted { $0.metadata.completedAt > $1.metadata.completedAt }
    }

    /// The song's cached copy, for 音源优选 to show; unlike `fallbackEntry`
    /// it does not count as a use.
    func storedEntry(for trackID: Int) throws -> AudioCacheEntry? {
        try bestEntry(for: trackID)
    }

    /// Tracks with a complete cached copy this player may use, for offline
    /// availability; the same rule as `fallbackEntry`.
    func cachedTrackIDs() throws -> Set<Int> {
        let map = try ensureIndex()
        return Set(map.keys)
    }

    func retain(_ entry: AudioCacheEntry) -> UUID {
        let leaseID = UUID()
        leases[leaseID] = entry.fileURL
        return leaseID
    }

    func release(_ leaseID: UUID) throws {
        guard let fileURL = leases.removeValue(forKey: leaseID) else { return }
        if !leases.values.contains(fileURL), clearAfterRelease.remove(fileURL) != nil {
            try removeCompletedFile(at: fileURL)
        }
        try enforce(maximumBytes: Int64(maximumSizeMB) * 1_000_000)
    }

    func beginWrite(
        trackID: Int,
        requestedQuality: String,
        servedQuality: String?,
        source: AudioCacheSource,
        servedBitrate: Int? = nil,
        origin: AudioCacheOrigin = AudioCacheOrigin(),
        fileExtension: String,
        maximumSizeMB: Int
    ) throws -> AudioCacheWriteSession {
        self.maximumSizeMB = max(maximumSizeMB, 0)
        try ensureDirectories()
        if let previous = try bestEntry(for: trackID),
           Self.rank(servedQuality) < Self.rank(previous.metadata.servedQuality) {
            // Every source was asked and the best is below the cached copy:
            // the cached copy is still the best there is for that goal.
            if let goal = origin.bestFor { try confirmBest(previous, for: goal) }
            throw AudioCacheError.keepsBetterCopy
        }
        try removeInactivePartialFiles()
        let id = UUID()
        let normalizedFileExtension = try sanitizedFileExtension(fileExtension)
        let partialFileURL = partialDirectory.appendingPathComponent("\(id.uuidString).part")
        guard fileManager.createFile(atPath: partialFileURL.path, contents: nil) else {
            throw AudioCacheError.writeFileCreationFailed(partialFileURL)
        }
        let session = AudioCacheWriteSession(
            id: id,
            partialFileURL: partialFileURL,
            finalFileURL: cacheDirectory.appendingPathComponent(
                "\(trackID)-\(id.uuidString).\(normalizedFileExtension)"
            ),
            trackID: trackID,
            requestedQuality: requestedQuality,
            servedQuality: servedQuality,
            source: source,
            servedBitrate: servedBitrate,
            origin: origin
        )
        activeWrites[id] = session
        return session
    }

    func commitAndRetain(
        _ session: AudioCacheWriteSession,
        byteCount: Int64,
        contentType: String?,
        fileExtension: String? = nil
    ) throws -> AudioCacheCommitResult {
        guard activeWrites[session.id] != nil else {
            throw AudioCacheError.missingWriteSession
        }
        guard byteCount > 0 else {
            activeWrites.removeValue(forKey: session.id)
            writeReservations.removeValue(forKey: session.id)
            clearAfterWrite.remove(session.id)
            try removePartialFile(at: session.partialFileURL)
            throw AudioCacheError.emptyFile
        }
        guard !clearAfterWrite.contains(session.id) else {
            return .deferredDiscard
        }
        guard byteCount <= Int64(maximumSizeMB) * 1_000_000 else {
            return .rejectedForCurrentLimit
        }
        activeWrites.removeValue(forKey: session.id)
        writeReservations.removeValue(forKey: session.id)
        clearAfterWrite.remove(session.id)

        try ensureDirectories()
        let finalFileURL: URL
        if let fileExtension {
            finalFileURL = session.finalFileURL.deletingPathExtension()
                .appendingPathExtension(try sanitizedFileExtension(fileExtension))
        } else {
            finalFileURL = session.finalFileURL
        }
        let fileName = finalFileURL.lastPathComponent
        let qualityKey = Self.qualityKey(served: session.servedQuality, requested: session.requestedQuality)
        let targetMetadataURL = metadataURL(for: session.trackID, qualityKey: qualityKey)
        let existingEntries = try entries(for: session.trackID)
        let matchingPrevious = existingEntries.filter { entry in
            Self.qualityKey(served: entry.metadata.servedQuality, requested: entry.metadata.requestedQuality) == qualityKey
        }

        try fileManager.moveItem(at: session.partialFileURL, to: finalFileURL)
        let metadata = AudioCacheMetadata(
            trackID: session.trackID,
            requestedQuality: session.requestedQuality,
            servedQuality: session.servedQuality,
            source: session.source,
            contentType: contentType,
            fileName: fileName,
            byteCount: byteCount,
            completedAt: .now,
            servedBitrate: session.servedBitrate,
            sourceID: session.origin.sourceID?.rawValue,
            pin: session.origin.pin,
            bestFor: session.origin.bestFor,
            bestCheckedAt: session.origin.bestFor == nil ? nil : .now
        )
        do {
            try JSONEncoder().encode(metadata).write(
                to: targetMetadataURL, options: .atomic
            )
        } catch {
            do {
                try fileManager.removeItem(at: finalFileURL)
            } catch {
                print("Audio cache could not remove incomplete entry: \(error)")
            }
            throw error
        }

        // Remove superseded legacy metadata files pointing at replaced copies for this track & quality.
        let legacyURL = metadataURL(for: session.trackID)
        if legacyURL != targetMetadataURL,
           matchingPrevious.contains(where: { _ in fileManager.fileExists(atPath: legacyURL.path) }),
           let legacyEntry = try loadEntry(at: legacyURL, trackID: session.trackID),
           Self.qualityKey(served: legacyEntry.metadata.servedQuality, requested: legacyEntry.metadata.requestedQuality) == qualityKey {
            try removeFileIfPresent(at: legacyURL)
        }

        for previousEntry in matchingPrevious where previousEntry.fileURL != finalFileURL {
            if leases.values.contains(previousEntry.fileURL) {
                clearAfterRelease.insert(previousEntry.fileURL)
            } else {
                try removeFileIfPresent(at: previousEntry.fileURL)
            }
        }
        let entry = AudioCacheEntry(fileURL: finalFileURL, metadata: metadata)
        if index != nil {
            let bytes = (try? allocatedSize(of: finalFileURL)) ?? byteCount
            let modDate = (try? modificationDate(of: finalFileURL)) ?? Date()
            if let old = index?[session.trackID] {
                totalIndexedBytes -= old.allocatedBytes
            }
            index?[session.trackID] = IndexedEntry(entry: entry, allocatedBytes: bytes, modifiedAt: modDate)
            totalIndexedBytes += bytes
        }
        let leaseID = retain(entry)
        do {
            try enforce(maximumBytes: Int64(maximumSizeMB) * 1_000_000)
        } catch {
            print("Audio cache committed a track but could not enforce its size limit: \(error)")
        }
        return .retained(entry: entry, leaseID: leaseID)
    }

    /// Reserves `totalBytes` of the budget for an active write before it
    /// downloads fill chunks. Completed entries, other writes'
    /// reservations and unreserved active partials all count; unleased
    /// LRU entries are evicted to make room, leased (playing / standby /
    /// rollback-protected) files never are. False when it cannot fit:
    /// the caller must not start the download, and the failed attempt
    /// leaves no reservation behind — any reservation the session
    /// already held is restored, so a ghost claim never eats budget
    /// that later writes could have used. Re-reserving the same
    /// session replaces its reservation only on success.
    func reserveWrite(_ session: AudioCacheWriteSession, totalBytes: Int64,
                      maximumSizeMB: Int) -> Bool {
        guard activeWrites[session.id] != nil, totalBytes > 0 else { return false }
        self.maximumSizeMB = max(maximumSizeMB, 0)
        let maximumBytes = Int64(self.maximumSizeMB) * 1_000_000
        guard totalBytes <= maximumBytes else { return false }
        // No suspension points below (actor-isolated, synchronous), so
        // nothing can interleave between writing the tentative
        // reservation and rolling it back on failure.
        let previousReservation = writeReservations[session.id]
        writeReservations[session.id] = totalBytes
        do {
            try enforce(maximumBytes: maximumBytes, protecting: session.id)
        } catch {
            // Without a completed enforce the budget is unproven
            // (the index may not even be built), so fail closed
            // instead of trusting a partial byte count.
            print("Audio cache could not enforce its size limit for a reservation: \(error)")
            writeReservations[session.id] = previousReservation
            return false
        }
        guard budgetBytes(excludingReservation: nil) <= maximumBytes else {
            // Assigning nil removes the key: a first-time failure
            // leaves no reservation, a failed re-reservation keeps
            // the claim that was already in force.
            writeReservations[session.id] = previousReservation
            return false
        }
        return true
    }

    /// Completed indexed bytes plus every active write's claim: its
    /// reservation when it has one, otherwise its partial file's
    /// allocated size. `.part` files are never free.
    private func budgetBytes(excludingReservation excluded: UUID?) -> Int64 {
        var bytes = totalIndexedBytes
        for (id, session) in activeWrites {
            if let reserved = writeReservations[id] {
                if id != excluded { bytes += reserved }
            } else {
                bytes += (try? allocatedSize(of: session.partialFileURL)) ?? 0
            }
        }
        return bytes
    }

    func discard(_ session: AudioCacheWriteSession) throws {
        activeWrites.removeValue(forKey: session.id)
        writeReservations.removeValue(forKey: session.id)
        clearAfterWrite.remove(session.id)
        try removePartialFile(at: session.partialFileURL)
    }

    func enforce(maximumSizeMB: Int) throws {
        self.maximumSizeMB = max(maximumSizeMB, 0)
        try enforce(maximumBytes: Int64(self.maximumSizeMB) * 1_000_000)
    }

    func usage() throws -> CacheUsage {
        try removeInactivePartialFiles()
        _ = try ensureIndex()
        return CacheUsage(bytes: max(0, totalIndexedBytes))
    }

    func clear() throws {
        let map = try ensureIndex()
        for item in map.values {
            if leases.values.contains(item.entry.fileURL) {
                clearAfterRelease.insert(item.entry.fileURL)
            } else {
                try removeEntry(item.entry)
            }
        }

        clearAfterWrite.formUnion(activeWrites.keys)
        let partialFiles = try fileManager.contentsOfDirectory(
            at: partialDirectory,
            includingPropertiesForKeys: nil
        )
        let activePartialFilePaths = activePartialFilePaths()
        for partialFile in partialFiles
        where !activePartialFilePaths.contains(partialFile.resolvingSymlinksInPath().path) {
            try fileManager.removeItem(at: partialFile)
        }
    }

    private func enforce(maximumBytes: Int64, protecting protectedSession: UUID? = nil) throws {
        let map = try ensureIndex()
        // Active writes count too: reservations at their reserved total,
        // unreserved partials at allocated size. Leased files (playing,
        // standby, rollback-protected) are never evicted; if only leased
        // files and active writes remain over budget, they stay and the
        // next reservation simply fails.
        var bytes = budgetBytes(excludingReservation: nil)
        guard bytes > maximumBytes else { return }
        for item in map.values.sorted(by: { $0.modifiedAt < $1.modifiedAt }) where bytes > maximumBytes {
            guard !leases.values.contains(item.entry.fileURL) else { continue }
            // Never evict the reserving track's own existing copy to make
            // room for its replacement; commit supersedes it atomically.
            if let protectedSession,
               activeWrites[protectedSession]?.trackID == item.entry.metadata.trackID { continue }
            try removeEntry(item.entry)
            bytes -= item.allocatedBytes
        }
    }

    private func ensureIndex() throws -> [Int: IndexedEntry] {
        if let existing = index { return existing }
        let entries = try completedEntries()
        var built: [Int: IndexedEntry] = [:]
        built.reserveCapacity(entries.count)
        var total: Int64 = 0
        for entry in entries {
            let bytes = (try? allocatedSize(of: entry.fileURL)) ?? entry.metadata.byteCount
            let modDate = (try? modificationDate(of: entry.fileURL)) ?? entry.metadata.completedAt
            built[entry.metadata.trackID] = IndexedEntry(entry: entry, allocatedBytes: bytes, modifiedAt: modDate)
            total += bytes
        }
        index = built
        totalIndexedBytes = total
        return built
    }

    /// The resolution for `goal` found nothing better than the song's copy.
    func confirmBest(trackID: Int, for goal: QualityRace.Goal) throws {
        guard let entry = try bestEntry(for: trackID) else { return }
        try confirmBest(entry, for: goal)
    }

    private func confirmBest(_ entry: AudioCacheEntry, for goal: QualityRace.Goal) throws {
        var metadata = entry.metadata
        metadata.bestFor = goal
        metadata.bestCheckedAt = .now
        try JSONEncoder().encode(metadata).write(to: metadataURL(for: metadata.trackID), options: .atomic)
        if var existing = index?[metadata.trackID] {
            existing.entry = AudioCacheEntry(fileURL: entry.fileURL, metadata: metadata)
            index?[metadata.trackID] = existing
        }
    }

    private func ensureDirectories() throws {
        try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
    }

    private func loadEntry(at metadataURL: URL, trackID: Int) throws -> AudioCacheEntry? {
        try ensureDirectories()
        guard fileManager.fileExists(atPath: metadataURL.path) else { return nil }
        let metadata: AudioCacheMetadata
        do {
            metadata = try JSONDecoder().decode(
                AudioCacheMetadata.self,
                from: Data(contentsOf: metadataURL)
            )
        } catch {
            try fileManager.removeItem(at: metadataURL)
            print("Audio cache removed invalid metadata for track \(trackID): \(error)")
            return nil
        }
        guard metadata.trackID == trackID else {
            try fileManager.removeItem(at: metadataURL)
            print("Audio cache removed metadata stored under the wrong track id: \(trackID)")
            return nil
        }
        let fileURL: URL
        do {
            fileURL = try completedFileURL(for: metadata)
        } catch {
            try fileManager.removeItem(at: metadataURL)
            print("Audio cache removed invalid metadata for track \(trackID): \(error)")
            return nil
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            try fileManager.removeItem(at: metadataURL)
            return nil
        }
        let entry = AudioCacheEntry(fileURL: fileURL, metadata: metadata)
        guard try fileSize(of: fileURL) == metadata.byteCount else {
            try removeFileIfPresent(at: fileURL)
            try removeFileIfPresent(at: metadataURL)
            print("Audio cache removed an incomplete file for track \(trackID).")
            return nil
        }
        return entry
    }

    private func completedEntries() throws -> [AudioCacheEntry] {
        try ensureDirectories()
        let cacheContents = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        let metadataFiles = cacheContents.filter { $0.pathExtension == "json" }
        var entries: [AudioCacheEntry] = []
        for metadataFile in metadataFiles {
            do {
                let metadata = try JSONDecoder().decode(
                    AudioCacheMetadata.self,
                    from: Data(contentsOf: metadataFile)
                )
                let name = metadataFile.lastPathComponent
                guard name == "\(metadata.trackID).json" || name.hasPrefix("\(metadata.trackID)-") else {
                    throw AudioCacheError.invalidFileName
                }
                let fileURL = try completedFileURL(for: metadata)
                guard fileManager.fileExists(atPath: fileURL.path) else {
                    try fileManager.removeItem(at: metadataFile)
                    continue
                }
                let entry = AudioCacheEntry(fileURL: fileURL, metadata: metadata)
                let hasExpectedSize = leases.values.contains(fileURL)
                    ? true
                    : try fileSize(of: fileURL) == metadata.byteCount
                guard hasExpectedSize else {
                    try removeEntry(entry)
                    print("Audio cache removed an incomplete file for track \(metadata.trackID).")
                    continue
                }
                entries.append(entry)
            } catch {
                try removeFileIfPresent(at: metadataFile)
                print("Audio cache removed invalid metadata \(metadataFile.lastPathComponent): \(error)")
            }
        }

        let protectedFilePaths = Set(
            entries.map { $0.fileURL.resolvingSymlinksInPath().path }
                + leases.values.map { $0.resolvingSymlinksInPath().path }
        )
        for fileURL in cacheContents where fileURL.pathExtension != "json" {
            let values = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory != true,
                  !protectedFilePaths.contains(fileURL.resolvingSymlinksInPath().path) else { continue }
            try fileManager.removeItem(at: fileURL)
            print("Audio cache removed orphaned file \(fileURL.lastPathComponent).")
        }
        return entries
    }

    private func metadataURL(for trackID: Int) -> URL {
        cacheDirectory.appendingPathComponent("\(trackID).json")
    }

    private func metadataURL(for trackID: Int, qualityKey: String) -> URL {
        cacheDirectory.appendingPathComponent("\(trackID)-\(qualityKey).json")
    }

    private static func qualityRank(_ raw: String?) -> Int {
        guard let raw, let quality = AudioQuality(rawValue: raw) else { return -1 }
        return AudioQuality.allCases.firstIndex(of: quality) ?? -1
    }

    private static func qualityKey(served: String?, requested: String) -> String {
        let raw = (served?.isEmpty == false ? served! : requested).lowercased()
        let filtered = String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return filtered.isEmpty ? "default" : filtered
    }

    private func completedFileURL(for metadata: AudioCacheMetadata) throws -> URL {
        guard metadata.fileName == URL(fileURLWithPath: metadata.fileName).lastPathComponent,
              !metadata.fileName.isEmpty else {
            throw AudioCacheError.invalidFileName
        }
        return cacheDirectory.appendingPathComponent(metadata.fileName)
    }

    private func sanitizedFileExtension(_ value: String) throws -> String {
        let allowed = CharacterSet.alphanumerics
        guard !value.isEmpty,
              value.count <= 10,
              value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw AudioCacheError.invalidFileName
        }
        return value.lowercased()
    }

    private func touch(_ fileURL: URL) throws {
        let now = Date()
        try fileManager.setAttributes([.modificationDate: now], ofItemAtPath: fileURL.path)
        if let existing = index?.first(where: { $0.value.entry.fileURL == fileURL }) {
            index?[existing.key]?.modifiedAt = now
        }
    }

    private func modificationDate(of fileURL: URL) throws -> Date {
        let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey])
        return values.contentModificationDate ?? .distantPast
    }

    private func allocatedSize(of fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
        return Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    private func fileSize(of fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func removeEntry(_ entry: AudioCacheEntry) throws {
        try removeCompletedFile(at: entry.fileURL)
    }

    private func removeCompletedFile(at fileURL: URL) throws {
        try removeFileIfPresent(at: fileURL)
        if let match = index?.first(where: { $0.value.entry.fileURL == fileURL }) {
            let metadataURL = metadataURL(for: match.key)
            if fileManager.fileExists(atPath: metadataURL.path) {
                try fileManager.removeItem(at: metadataURL)
            }
            if let removed = index?.removeValue(forKey: match.key) {
                totalIndexedBytes = max(0, totalIndexedBytes - removed.allocatedBytes)
            }
            return
        }
        let metadataFiles = try fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        for metadataFile in metadataFiles {
            let metadata = try JSONDecoder().decode(AudioCacheMetadata.self, from: Data(contentsOf: metadataFile))
            if try completedFileURL(for: metadata) == fileURL {
                try fileManager.removeItem(at: metadataFile)
                if let removed = index?.removeValue(forKey: metadata.trackID) {
                    totalIndexedBytes = max(0, totalIndexedBytes - removed.allocatedBytes)
                }
                return
            }
        }
    }

    private func removePartialFile(at fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    private func removeInactivePartialFiles() throws {
        try ensureDirectories()
        let activePartialFilePaths = activePartialFilePaths()
        let partialFiles = try fileManager.contentsOfDirectory(
            at: partialDirectory,
            includingPropertiesForKeys: nil
        )
        for partialFile in partialFiles
        where !activePartialFilePaths.contains(partialFile.resolvingSymlinksInPath().path) {
            try fileManager.removeItem(at: partialFile)
        }
    }

    private func activePartialFilePaths() -> Set<String> {
        Set(activeWrites.values.map { $0.partialFileURL.resolvingSymlinksInPath().path })
    }

    private func removeFileIfPresent(at fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }
}
