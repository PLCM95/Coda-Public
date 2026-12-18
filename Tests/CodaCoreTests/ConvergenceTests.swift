import Foundation
import Testing
@testable import CodaCore

/// Pure-function tests for the first-principles convergence round:
/// bandwidth gate, custom-source provenance, local ranking.
@Suite("Bandwidth gate")
struct PlaybackBandwidthGateTests {
    @Test func leadNeedsProgressAndDuration() {
        #expect(PlaybackBandwidthGate.leadSeconds(progress: nil, duration: 200, playhead: 10) == -1)
        #expect(PlaybackBandwidthGate.leadSeconds(progress: 0.5, duration: 0, playhead: 10) == -1)
        #expect(PlaybackBandwidthGate.leadSeconds(progress: 0.5, duration: 200, playhead: 50) == 50)
        // Playhead past the end clamps instead of inflating the lead.
        #expect(PlaybackBandwidthGate.leadSeconds(progress: 1, duration: 200, playhead: 300) == 0)
    }

    @Test func prefetchStagesOpenAtTheirThresholds() {
        func held(progress: Double?, lead: Double = -1, local: Bool = false,
                  fallback: Bool = false, buffering: Bool = false, lowWater: Bool = false)
            -> (downloadHeld: Bool, resolveHeld: Bool) {
            PlaybackBandwidthGate.prefetchHeld(
                isLocal: local, fallbackOpen: fallback, progress: progress,
                leadSeconds: lead, isBuffering: buffering, lowWaterHeld: lowWater)
        }
        #expect(held(progress: 0.49) == (true, true))
        #expect(held(progress: 0.5) == (true, false))
        #expect(held(progress: 0.8) == (false, false))
        // The lead opens both stages even below 50% cached.
        #expect(held(progress: 0.1, lead: 45) == (false, false))
        #expect(held(progress: nil, local: true) == (false, false))
        #expect(held(progress: nil, fallback: true) == (false, false))
        // Buffering and low water hold everything regardless.
        #expect(held(progress: 1, buffering: true) == (true, true))
        #expect(held(progress: 1, lowWater: true) == (true, true))
    }

    @Test func starvationMirrorsTheOldAutoMixYield() {
        func starved(buffering: Bool = false, progress: Double?) -> Bool {
            PlaybackBandwidthGate.isStarved(isBuffering: buffering, cacheProgress: progress,
                                            duration: 200, playhead: 100)
        }
        #expect(starved(buffering: true, progress: 1))
        #expect(starved(progress: 0.6))          // 120 s cached, 20 s lead
        #expect(!starved(progress: 0.8))         // at the download threshold
        #expect(!starved(progress: 0.75))        // 150 s cached, 50 s lead
        #expect(!starved(progress: 0))           // no progress reported
        #expect(!starved(progress: nil))
    }
}

@Suite("Custom source provenance")
struct CustomSourceProvenanceTests {
    private func source(id: String, name: String, origin: String? = nil) -> CustomSource {
        CustomSource(id: id, name: name, summary: "", version: "", author: "", homepage: "",
                     script: "", sourceURL: nil, origin: origin, isEnabled: true,
                     importedAt: Date(), capabilities: nil)
    }

    @Test func managedImportReplacesOnlyItsOwnProvenance() {
        let manual = source(id: "m", name: "Fixture")
        let otherRepo = source(id: "o", name: "Fixture", origin: "github:b/r@main/x.js")
        let mine = source(id: "g", name: "Fixture", origin: "github:a/r@main/x.js")
        let sources = [manual, otherRepo, mine]
        #expect(CustomSourceStore.replacementIndex(
            in: sources, name: "Fixture", origin: "github:a/r@main/x.js", adoptingIDs: []) == 2)
        // A new subscription script never overwrites a same-named manual one.
        #expect(CustomSourceStore.replacementIndex(
            in: [manual], name: "Fixture", origin: "github:a/r@main/x.js", adoptingIDs: []) == nil)
        // Renamed upstream script still replaces by provenance.
        #expect(CustomSourceStore.replacementIndex(
            in: sources, name: "Renamed", origin: "github:a/r@main/x.js", adoptingIDs: []) == 2)
    }

    @Test func manualImportReplacesOnlyManualSources() {
        let managed = source(id: "g", name: "Fixture", origin: "github:a/r@main/x.js")
        let manual = source(id: "m", name: "Fixture")
        #expect(CustomSourceStore.replacementIndex(
            in: [managed], name: "Fixture", origin: nil, adoptingIDs: []) == nil)
        #expect(CustomSourceStore.replacementIndex(
            in: [managed, manual], name: "Fixture", origin: nil, adoptingIDs: []) == 1)
    }

    @Test func legacySourceIsAdoptedByIDAndNameOnly() {
        let legacy = source(id: "old", name: "Fixture")
        #expect(CustomSourceStore.replacementIndex(
            in: [legacy], name: "Fixture", origin: "github:a/r@main/x.js",
            adoptingIDs: ["old"]) == 0)
        #expect(CustomSourceStore.replacementIndex(
            in: [legacy], name: "Fixture", origin: "github:a/r@main/x.js",
            adoptingIDs: []) == nil)
        #expect(CustomSourceStore.replacementIndex(
            in: [legacy], name: "Other", origin: "github:a/r@main/x.js",
            adoptingIDs: ["old"]) == nil)
    }

    @Test func gitHubOriginNormalizesOwnerAndRepoCase() {
        #expect(GitHubSourceSubscriptionStore.origin(
            owner: "Owner", repo: "Repo", branch: "Main", path: "Dir/X.js")
            == "github:owner/repo@Main/Dir/X.js")
    }

    @Test func legacyJSONWithoutOriginStillDecodes() throws {
        let json = """
        [{"id":"x","name":"Fixture","summary":"","version":"","author":"","homepage":"",
          "script":"","isEnabled":true,"importedAt":0}]
        """
        let decoded = try JSONDecoder().decode([CustomSource].self, from: Data(json.utf8))
        #expect(decoded.first?.origin == nil)
    }
}

@Suite("Local play ranking")
struct ListeningRankingTests {
    private func track(_ id: Int) throws -> Track {
        try JSONDecoder().decode(Track.self, from: JSONSerialization.data(
            withJSONObject: ["id": id, "name": "Track \(id)", "dt": 200_000]))
    }

    private func event(_ trackID: Int, at date: Date, seconds: TimeInterval,
                       duration: TimeInterval = 200) -> ListeningEvent {
        ListeningEvent(id: UUID(), trackID: trackID, startedAt: date,
                       seconds: seconds, duration: duration)
    }

    @Test func weekWindowCountsPlaysAndBreaksTiesBySeconds() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tracks = [1: try track(1), 2: try track(2), 3: try track(3)]
        let events = [
            event(1, at: now.addingTimeInterval(-3600), seconds: 60),
            event(1, at: now.addingTimeInterval(-7200), seconds: 10),   // skip: seconds only
            event(2, at: now.addingTimeInterval(-3600), seconds: 45),
            event(3, at: now.addingTimeInterval(-8 * 24 * 3600), seconds: 200),  // outside week
            event(99, at: now, seconds: 200),                            // unknown track
        ]
        let week = ListeningLog.playRanking(events: events, tracks: tracks,
                                            week: true, now: now, limit: 100)
        #expect(week.map(\.song.id) == [1, 2])
        #expect(week.map(\.playCount) == [1, 1])
        let all = ListeningLog.playRanking(events: events, tracks: tracks,
                                           week: false, now: now, limit: 2)
        #expect(all.map(\.song.id) == [1, 2])
        #expect(ListeningLog.playRanking(events: [], tracks: tracks,
                                         week: true, now: now, limit: 100).isEmpty)
    }

    @Test func shortSongsCountAtHalfLength() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(event(1, at: now, seconds: 30).countsAsPlay)
        #expect(!event(1, at: now, seconds: 29).countsAsPlay)
        #expect(event(1, at: now, seconds: 20, duration: 40).countsAsPlay)
        #expect(!event(1, at: now, seconds: 19, duration: 40).countsAsPlay)
    }
}
