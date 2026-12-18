import CoreML
import Foundation
import Testing

@testable import CodaCore

@Suite @MainActor struct AutoMixPreferencesTests {
    private func makeDefaults() -> UserDefaults {
        let name = "automix-preferences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func startsFromDefaults() {
        let configuration = AutoMixPreferences(defaults: makeDefaults()).configuration
        #expect(configuration.mode == .smart)
        #expect(configuration.transitionBars == 4)
        #expect(configuration.tailCutBars == 2)
        #expect(configuration.fixedDuration == 8)
        #expect(configuration.preloadLeadTime == 90)
        #expect(configuration.fadeCurve == .equalPower)
        #expect(configuration.tempoMatchingEnabled)
        #expect(configuration.maximumTempoAdjustmentPercent == 8)
        #expect(configuration.skipsQuietOpening)
        #expect(configuration.minimumAnalysisConfidence == 0.42)
        #expect(configuration.analyzesStreamingTracks)
        #expect(configuration.fallbackBehavior == .crossfade)
    }

    @Test func persistsAndClampsChoices() {
        let defaults = makeDefaults()
        let preferences = AutoMixPreferences(defaults: defaults)
        preferences.mode = .fixed
        preferences.tailCutBars = .none
        preferences.fixedDuration = 60
        preferences.minimumAnalysisConfidence = 0
        #expect(preferences.fixedDuration == AutoMixPreferences.fixedDurationRange.upperBound)
        #expect(preferences.minimumAnalysisConfidence == AutoMixPreferences.minimumAnalysisConfidenceRange.lowerBound)

        let reloaded = AutoMixPreferences(defaults: defaults)
        #expect(reloaded.mode == .fixed)
        #expect(reloaded.tailCutBars == .none)
        #expect(reloaded.fixedDuration == AutoMixPreferences.fixedDurationRange.upperBound)

        reloaded.reset()
        #expect(AutoMixPreferences(defaults: defaults).configuration == AutoMixPreferences(defaults: makeDefaults()).configuration)
    }

    /// Values stored under the old defaults survive the new defaults:
    /// defaults only apply to fresh installs and `reset()`.
    @Test func storedValuesSurviveNewDefaults() {
        let defaults = makeDefaults()
        let preferences = AutoMixPreferences(defaults: defaults)
        preferences.transitionBars = .eight
        preferences.tailCutBars = .four
        preferences.maximumTempoAdjustmentPercent = 5

        let reloaded = AutoMixPreferences(defaults: defaults).configuration
        #expect(reloaded.transitionBars == 8)
        #expect(reloaded.tailCutBars == 4)
        #expect(reloaded.maximumTempoAdjustmentPercent == 5)
    }

    /// The analyzer looks the compiled model up in the package's resource bundle.
    @Test func bundlesTheBeatNetModel() throws {
        let url = try #require(AutoMixAudioAnalyzer.bundledModelURL)
        let model = try MLModel(contentsOf: url)
        #expect(!model.modelDescription.inputDescriptionsByName.isEmpty)
    }
}

@Suite struct AutoMixTransitionPlannerTests {
    private func analysis(
        bpm: Double,
        duration: Double = 240,
        loudness: Float = -14,
        key: AutoMixMusicalKey = .unknown
    ) -> AutoMixTrackAnalysis {
        let frames = Int(duration * 50)
        let beatInterval = 60 / bpm
        var result = AutoMixTrackAnalysis(
            bpm: bpm,
            confidence: 0.9,
            beats: stride(from: 0.0, to: duration, by: beatInterval).map { $0 },
            downbeats: stride(from: 0.0, to: duration, by: beatInterval * 4).map { $0 },
            regionStart: 0,
            normalizedEnergy: [Float](repeating: 0.6, count: frames),
            loudnessDecibels: [Float](repeating: loudness, count: frames),
            lowFrequencyRatios: [Float](repeating: 0.3, count: frames),
            midFrequencyRatios: [Float](repeating: 0.4, count: frames),
            highFrequencyRatios: [Float](repeating: 0.3, count: frames),
            spectralNovelty: [Float](repeating: 0.3, count: frames),
            modelBeatActivations: [Float](repeating: 0, count: frames),
            modelDownbeatActivations: [Float](repeating: 0, count: frames),
            featureStatistics: BeatNetFeatureStatistics(values: []),
            finalAllZeroSegmentCount: 0,
            analyzedSegmentCount: 1
        )
        result.musicalKey = key
        return result
    }

    private var configuration: AutoMixConfiguration {
        AutoMixConfiguration(
            mode: .smart,
            transitionBars: 4,
            tailCutBars: 2,
            fixedDuration: 8,
            preloadLeadTime: 90,
            fadeCurve: .equalPower,
            tempoMatchingEnabled: true,
            maximumTempoAdjustmentPercent: 8,
            skipsQuietOpening: true,
            minimumAnalysisConfidence: 0.42,
            analyzesStreamingTracks: true,
            fallbackBehavior: .crossfade
        )
    }

    private func makePlan(
        outgoing: AutoMixTrackAnalysis,
        incoming: AutoMixTrackAnalysis,
        keyCompatibility: AutoMixKeyCompatibility? = nil
    ) -> AutoMixTransitionPlan? {
        AutoMixTransitionPlanner.makePlan(
            configuration: configuration,
            outgoingDuration: 240,
            incomingDuration: 240,
            analysis: AutoMixPairAnalysis(outgoing: outgoing, incoming: incoming),
            keyCompatibility: keyCompatibility
        )
    }

    @Test func exactTempoMatchKeepsRequestedLength() throws {
        let plan = try #require(makePlan(
            outgoing: analysis(bpm: 120),
            incoming: analysis(bpm: 126)
        ))
        #expect(abs(plan.duration - 7.81) < 0.01)
        #expect(abs(plan.outgoingEndPlaybackRate - 1.05) < 0.001)
        #expect(abs(plan.incomingStartPlaybackRate - 120.0 / 126.0) < 0.001)
        // The blend starts near the end of the outgoing track and the
        // incoming intro skip is capped at 16 seconds.
        #expect(plan.outgoingStartTime >= 211.9)
        #expect(plan.incomingStartTime <= 16)
        #expect(plan.outgoingGainDecibels == 0)
        #expect(plan.incomingGainDecibels == 0)
    }

    @Test func overLimitTempoSplitsAdjustmentAndShortens() throws {
        let plan = try #require(makePlan(
            outgoing: analysis(bpm: 120),
            incoming: analysis(bpm: 138)
        ))
        // Each deck moves half the log gap (sqrt of the ratio), staying
        // inside the 8% limit, and the overlap shrinks from ~7.5 s.
        #expect(abs(plan.outgoingEndPlaybackRate - sqrt(1.15)) < 0.001)
        #expect(abs(plan.incomingStartPlaybackRate - 1 / sqrt(1.15)) < 0.001)
        #expect(plan.duration > 3.5 && plan.duration < 5)
    }

    @Test func hugeTempoGapFallsBackToShortFade() throws {
        let plan = try #require(makePlan(
            outgoing: analysis(bpm: 120),
            incoming: analysis(bpm: 160)
        ))
        #expect(plan.duration == 3)
        #expect(plan.outgoingEndPlaybackRate == 1)
        #expect(plan.incomingStartPlaybackRate == 1)
    }

    @Test func keyCompatibilityScalesOverlap() throws {
        let outgoing = analysis(bpm: 120)
        let incoming = analysis(bpm: 120)
        let unknown = try #require(makePlan(
            outgoing: outgoing, incoming: incoming, keyCompatibility: .unknown
        ))
        let clashing = try #require(makePlan(
            outgoing: outgoing, incoming: incoming, keyCompatibility: .clashing
        ))
        let compatible = try #require(makePlan(
            outgoing: outgoing, incoming: incoming, keyCompatibility: .compatible
        ))
        #expect(abs(unknown.duration - 8) < 0.01)
        #expect(abs(clashing.duration - 4) < 0.01)
        #expect(abs(compatible.duration - 12) < 0.01)
    }

    @Test func keyCompatibilityDerivedFromDetectedKeys() throws {
        let cMajor = AutoMixMusicalKey(pitchClass: 0, isMinor: false, confidence: 0.9)
        let gMajor = AutoMixMusicalKey(pitchClass: 7, isMinor: false, confidence: 0.9)
        let fSharpMajor = AutoMixMusicalKey(pitchClass: 6, isMinor: false, confidence: 0.9)
        #expect(AutoMixTransitionPlanner.keyCompatibility(
            outgoing: cMajor, incoming: gMajor
        ) == .compatible)
        #expect(AutoMixTransitionPlanner.keyCompatibility(
            outgoing: cMajor, incoming: fSharpMajor
        ) == .clashing)
        #expect(AutoMixTransitionPlanner.keyCompatibility(
            outgoing: cMajor, incoming: .unknown
        ) == .unknown)

        let plan = try #require(makePlan(
            outgoing: analysis(bpm: 120, key: cMajor),
            incoming: analysis(bpm: 120, key: fSharpMajor)
        ))
        #expect(abs(plan.duration - 4) < 0.01)
    }

    @Test func loudnessDifferenceIsCompensatedHalfAndHalf() throws {
        let plan = try #require(makePlan(
            outgoing: analysis(bpm: 120, loudness: -12),
            incoming: analysis(bpm: 120, loudness: -20)
        ))
        #expect(abs(plan.outgoingGainDecibels - (-4)) < 0.01)
        #expect(abs(plan.incomingGainDecibels - 4) < 0.01)

        let extreme = try #require(makePlan(
            outgoing: analysis(bpm: 120, loudness: -6),
            incoming: analysis(bpm: 120, loudness: -30)
        ))
        #expect(extreme.outgoingGainDecibels == -6)
        #expect(extreme.incomingGainDecibels == 6)
    }
}
