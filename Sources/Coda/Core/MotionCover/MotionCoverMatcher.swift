import Foundation

/// Finds the Apple Music release a song belongs to. Motion artwork is made for
/// one release, so the release has to match, not just the song: the wrong
/// moving cover is worse than the right still one.
struct MotionCoverMatcher: Sendable {
    enum Outcome: Equatable, Sendable {
        case video(albumID: String, playlist: URL)
        /// The release was found and has no motion artwork.
        case noVideo
        case unmatched
    }

    /// Album pages opened per song at most.
    static let pageLimit = 4

    /// The search page for a term, and the page of an album or artist. All throw
    /// when the network fails, which must not be remembered as "no such album".
    let searchPage: @Sendable (String) async throws -> String
    let albumPage: @Sendable (String) async throws -> String
    var artistPage: (@Sendable (String) async throws -> String)? = nil

    func find(_ track: Track) async throws -> Outcome {
        let target = RecordingTarget(track: track)
        guard !target.album.isEmpty, let artist = track.artists.first?.name, !artist.isEmpty else { return .unmatched }
        var opened = Set<String>()
        var matched = false

        func open(_ ids: [String]) async throws -> Outcome? {
            for id in ids where opened.count < Self.pageLimit && opened.insert(id).inserted {
                try Task.checkCancellation()
                guard let album = AppleMusicPage.album(try await albumPage(id)),
                      Self.accepts(album, track: track, target: target) else { continue }
                matched = true
                if let playlist = album.tallVideo ?? album.squareVideo { return .video(albumID: album.id, playlist: playlist) }
            }
            return nil
        }

        // By album first: its own page settles both questions at once.
        if let hits = AppleMusicPage.search(try await searchPage("\(track.album.name) \(artist)")) {
            let albums = hits.albums.filter {
                Self.sameRelease($0.title, track.album.name) && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            // "Midnights" before "Midnights (3am Edition)", whose cover differs.
            let exact = albums.filter { Self.exactTitle($0.title, track.album.name) }
            if let found = try await open((exact.isEmpty ? albums : exact).map(\.id)) { return found }
        }
        if matched { return .noVideo }
        // Compilations and albums filed under another artist: by the song.
        if let hits = AppleMusicPage.search(try await searchPage(RecordingTitle.searchKeyword(for: track))) {
            let songs = hits.songs.filter {
                RecordingMatcher.titleMatch($0.title, target: target) != nil
                    && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            if let found = try await open(songs.map(\.albumID)) { return found }
        }
        return matched ? .noVideo : .unmatched
    }

    /// Matches an album directly (used by the album detail page when a track
    /// isn't enough or the track list is still empty).
    func findAlbum(name: String, artist: String, tracks: [Track]) async throws -> Outcome {
        if let first = tracks.first,
           !first.album.name.isEmpty,
           !(first.artists.first?.name ?? "").isEmpty {
            return try await find(first)
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanArtist.isEmpty else { return .unmatched }
        let artistSpellings = RecordingArtistName.spellings(of: cleanArtist)
        guard !artistSpellings.isEmpty else { return .unmatched }
        guard let hits = AppleMusicPage.search(try await searchPage("\(cleanName) \(cleanArtist)")) else { return .unmatched }
        let albums = hits.albums.filter { hit in
            Self.sameRelease(hit.title, cleanName)
                && hit.artists.contains { !RecordingArtistName.spellings(of: $0).isDisjoint(with: artistSpellings) }
        }
        let exact = albums.filter { Self.exactTitle($0.title, cleanName) }
        var opened = Set<String>()
        var matched = false
        for id in (exact.isEmpty ? albums : exact).map(\.id) where opened.count < Self.pageLimit && opened.insert(id).inserted {
            try Task.checkCancellation()
            guard let album = AppleMusicPage.album(try await albumPage(id)),
                  Self.sameRelease(album.title, cleanName) else { continue }
            matched = true
            if let playlist = album.tallVideo ?? album.squareVideo {
                return .video(albumID: album.id, playlist: playlist)
            }
        }
        return matched ? .noVideo : .unmatched
    }

    /// Matches an artist page on Apple Music and returns its motion hero video.
    func findArtist(name: String, aliases: [String] = []) async throws -> Outcome {
        guard let artistPage else { return .unmatched }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return .unmatched }
        var spellings = RecordingArtistName.spellings(of: cleanName)
        for alias in aliases {
            spellings.formUnion(RecordingArtistName.spellings(of: alias))
        }
        guard !spellings.isEmpty else { return .unmatched }
        let primarySpellings = RecordingArtistName.spellings(of: cleanName)
        guard let hits = AppleMusicPage.searchArtists(try await searchPage(cleanName)) else { return .unmatched }
        let matching = hits.filter { !RecordingArtistName.spellings(of: $0.name).isDisjoint(with: spellings) }
        let exact = matching.filter { !RecordingArtistName.spellings(of: $0.name).isDisjoint(with: primarySpellings) }
        let ordered = exact.isEmpty ? matching : exact
        var opened = Set<String>()
        var matched = false
        for hit in ordered where opened.count < 2 && opened.insert(hit.id).inserted {
            try Task.checkCancellation()
            guard let artist = AppleMusicPage.artist(try await artistPage(hit.id)) else { continue }
            guard !RecordingArtistName.spellings(of: artist.name).isDisjoint(with: spellings) else { continue }
            matched = true
            if let playlist = artist.squareVideo ?? artist.wideVideo {
                return .video(albumID: "artist-\(artist.id)", playlist: playlist)
            }
        }
        return matched ? .noVideo : .unmatched
    }

    /// The same release, and the song is on it at the same length.
    static func accepts(_ album: AppleMusicPage.Album, track: Track, target: RecordingTarget) -> Bool {
        guard sameRelease(album.title, track.album.name) else { return false }
        return album.tracks.contains {
            RecordingMatcher.score(title: $0.title, artists: [$0.artist] + album.artists, album: album.title,
                                   duration: $0.duration, target: target, policy: .playback) != nil
        }
    }

    static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = RecordingTitle(plainAlbum(lhs)), rhs = RecordingTitle(plainAlbum(rhs))
        return !lhs.base.isEmpty && lhs.base == rhs.base && lhs.versions == rhs.versions
    }

    private static func exactTitle(_ lhs: String, _ rhs: String) -> Bool {
        RecordingMatcher.normalized(plainAlbum(lhs)) == RecordingMatcher.normalized(plainAlbum(rhs))
    }

    /// Apple files singles as "稻香 - Single"; other catalogs use the bare title.
    private static func plainAlbum(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s+-\s+(single|ep)$"#, with: "", options: [.regularExpression, .caseInsensitive])
    }
}
