import Foundation

/// The user's recent search terms, most recent first, persisted in
/// `UserDefaults`. Terms are stored trimmed; recording a term that is
/// already present (compared case-insensitively) moves it to the front
/// with the newest casing instead of duplicating it.
@MainActor
final class SearchHistoryStore: ObservableObject {
    static let shared = SearchHistoryStore()

    static let limit = 20
    private static let defaultsKey = "settings.searchHistory"

    @Published private(set) var terms: [String] = []

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        terms = Self.sanitized(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    /// Records a submitted term. Blank terms are ignored.
    func record(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = terms.filter { !Self.matches($0, trimmed) }
        updated.insert(trimmed, at: 0)
        terms = Array(updated.prefix(Self.limit))
        persist()
    }

    func remove(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = terms.filter { !Self.matches($0, trimmed) }
        guard updated.count != terms.count else { return }
        terms = updated
        persist()
    }

    func clear() {
        guard !terms.isEmpty else { return }
        terms = []
        persist()
    }

    private func persist() {
        defaults.set(terms, forKey: Self.defaultsKey)
    }

    private static func matches(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive]) == .orderedSame
    }

    /// Trims, drops blanks and case-insensitive duplicates (keeping the
    /// first, i.e. most recent, occurrence), and caps the count, so a
    /// hand-edited or older stored value cannot break the invariants.
    private static func sanitized(_ stored: [String]) -> [String] {
        var result: [String] = []
        for term in stored {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !result.contains(where: { matches($0, trimmed) }) else { continue }
            result.append(trimmed)
            if result.count == limit { break }
        }
        return result
    }
}
