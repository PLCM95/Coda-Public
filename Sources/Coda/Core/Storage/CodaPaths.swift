import Foundation

enum CodaPaths {
    static var applicationSupport: URL {
        #if DEBUG
        if let path = Bundle.main.object(forInfoDictionaryKey: "CodaTestingDirectory") as? String {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace, isDirectory: true)
    }

    static var imageCache: URL {
        #if DEBUG
        if isOfflineUITest { return applicationSupport.appendingPathComponent("images", isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(CodaIdentity.namespace + "/images", isDirectory: true)
    }

    /// Beside the image cache rather than inside it, which prunes by its own rules.
    static var motionCovers: URL {
        networkCache.appendingPathComponent("motion-covers", isDirectory: true)
    }

    static var isOfflineUITest: Bool {
        #if DEBUG
        return Bundle.main.object(forInfoDictionaryKey: "CodaTestingDirectory") is String
            && Bundle.main.object(forInfoDictionaryKey: "CodaOfflineUITest") as? Bool == true
        #else
        return false
        #endif
    }

    static var networkCache: URL {
        if isOfflineUITest { return applicationSupport.appendingPathComponent("network-cache") }
        let identifier = CodaIdentity.namespace
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(identifier, isDirectory: true)
    }

    /// Where downloaded songs live under readable names: on iOS a folder in
    /// Documents, which the Files app shows under On My iPhone ▸ Coda. The
    /// Mac keeps them in the private store.
    static var publicDownloads: URL? {
        #if os(iOS)
        if isOfflineUITest { return nil }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // A folder made under another interface language stays in use.
        for name in ["下载", "Downloads"] {
            let url = documents.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return documents.appendingPathComponent(String(localized: "下载"), isDirectory: true)
        #else
        return nil
        #endif
    }

    static var storageRoots: [URL] {
        if isOfflineUITest { return [applicationSupport] }
        #if os(iOS)
        // These are inside this app's sandbox, including preferences,
        // URLSession data and any update IPA saved to Files.
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)
            + FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            + [FileManager.default.temporaryDirectory]
        #else
        return [applicationSupport, networkCache]
        #endif
    }
}

/// The app's own scratch files, and their housekeeping.
///
/// Scratch files are created inside `scratchDirectory`, a subdirectory of
/// the temporary directory that only this app writes to, so ownership is
/// known from where a file sits — never inferred from its name. In
/// particular an extensionless UUID-named file at the temporary root is
/// not assumed to be ours (URLSession and other frameworks keep their own
/// there) and is never removed here. Cleanup removes only entries older
/// than a day inside our own directories, plus two known-prefixed shapes
/// older versions left at the root. Caches, Documents, downloads and
/// `.part` files are never touched.
enum TemporaryFiles {
    /// Where prefetch/download/decrypt scratch files live.
    static var scratchDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Coda-Scratch", isDirectory: true)
    }

    /// A fresh scratch file URL inside `scratchDirectory`, creating the
    /// directory first. The file itself is not created; the caller moves,
    /// copies or writes its bytes there as it did at the temporary root.
    static func scratchFileURL(name: String? = nil) -> URL {
        let directory = scratchDirectory
        // Never write through a planted link: replace it with the real
        // directory. Removing a symbolic link removes the link itself.
        if (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            try? FileManager.default.removeItem(at: directory)
        }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent(name ?? UUID().uuidString)
    }

    static func cleanupStale(now: Date = Date()) {
        let fileManager = FileManager.default
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        let temporary = fileManager.temporaryDirectory

        func isStale(_ url: URL) -> Bool {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate else { return false }
            return modified < cutoff
        }

        func removeStaleFiles(in directory: URL) {
            // A symbolic link where our directory should be could point
            // anywhere; its target is not ours to clean.
            guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
                  let contents = try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil) else { return }
            for url in contents {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if values?.isRegularFile == true, isStale(url) {
                    try? fileManager.removeItem(at: url)
                } else if values?.isDirectory == true, isStale(url) {
                    // A staging directory of ours (beat analysis) that was
                    // never cleaned up; the whole tree is inside our own
                    // directory, so removing it cannot reach anyone else's
                    // files.
                    try? fileManager.removeItem(at: url)
                }
            }
        }

        removeStaleFiles(in: scratchDirectory)
        removeStaleFiles(in: temporary.appendingPathComponent("Coda-Qishui-Audio", isDirectory: true))

        // Shapes older versions created at the temporary root, matched by
        // their known prefixes only. Nothing else at the root is touched,
        // whatever its name looks like.
        if let contents = try? fileManager.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
            for url in contents where isStale(url) {
                let name = url.lastPathComponent
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if name.hasPrefix("cached-import-"), values?.isRegularFile == true {
                    try? fileManager.removeItem(at: url)
                } else if name.hasPrefix("coda-beat-analysis-"), values?.isDirectory == true {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
    }
}
