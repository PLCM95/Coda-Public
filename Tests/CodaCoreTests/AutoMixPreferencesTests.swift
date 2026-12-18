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
        #expect(configuration.fallbackBehavior == .shortCrossfade)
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

    /// One-time migration: values still equal to the old defaults
    /// (8 bars / tail-cut 4 / 5%) move to the new restrained defaults;
    /// values the listener changed away from the old defaults stay.
    @Test func legacyDefaultsMigrateOnce() {
        let defaults = makeDefaults()
        defaults.set(8, forKey: "autoMix.transitionBars")
        defaults.set(4, forKey: "autoMix.tailCutBars")
        defaults.set(5.0, forKey: "autoMix.maximumTempoAdjustmentPercent")
        let migrated = AutoMixPreferences(defaults: defaults).configuration
        #expect(migrated.transitionBars == 4)
        #expect(migrated.tailCutBars == 2)
        #expect(migrated.maximumTempoAdjustmentPercent == 8)

        // After migration the old values may be chosen again freely.
        let preferences = AutoMixPreferences(defaults: defaults)
        preferences.transitionBars = .eight
        preferences.maximumTempoAdjustmentPercent = 5
        let reloaded = AutoMixPreferences(defaults: defaults).configuration
        #expect(reloaded.transitionBars == 8)
        #expect(reloaded.maximumTempoAdjustmentPercent == 5)
    }

    @Test func manuallyChangedValuesSurviveMigration() {
        let defaults = makeDefaults()
        defaults.set(16, forKey: "autoMix.transitionBars")
        defaults.set(0, forKey: "autoMix.tailCutBars")
        defaults.set(3.0, forKey: "autoMix.maximumTempoAdjustmentPercent")
        let configuration = AutoMixPreferences(defaults: defaults).configuration
        #expect(configuration.transitionBars == 16)
        #expect(configuration.tailCutBars == 0)
        #expect(configuration.maximumTempoAdjustmentPercent == 3)
    }

    /// v2 migration: a stored fallback still equal to the old default
    /// (long fixed crossfade) moves to the 3 s short fade, once;
    /// deliberate other choices survive, and the migrated value can be
    /// chosen again afterwards.
    @Test func fallbackDefaultMigratesOnce() {
        let defaults = makeDefaults()
        defaults.set(1, forKey: "autoMix.defaultsMigrationVersion")
        defaults.set("crossfade", forKey: "autoMix.fallbackBehavior")
        #expect(AutoMixPreferences(defaults: defaults).fallbackBehavior
            == .shortCrossfade)

        let preferences = AutoMixPreferences(defaults: defaults)
        preferences.fallbackBehavior = .crossfade
        #expect(AutoMixPreferences(defaults: defaults).fallbackBehavior
            == .crossfade)

        let deliberate = makeDefaults()
        deliberate.set(1, forKey: "autoMix.defaultsMigrationVersion")
        deliberate.set("normal", forKey: "autoMix.fallbackBehavior")
        #expect(AutoMixPreferences(defaults: deliberate).fallbackBehavior
            == .normal)
    }

    @Test func stylePresetIsDerivedFromValues() {
        let preferences = AutoMixPreferences(defaults: makeDefaults())
        #expect(preferences.stylePreset == .restrained)
        preferences.applyStylePreset(.dj)
        #expect(preferences.transitionBars == .sixteen)
        #expect(preferences.tailCutBars == .four)
        #expect(preferences.fallbackBehavior == .crossfade)
        #expect(preferences.stylePreset == .dj)
        preferences.transitionBars = .four
        #expect(preferences.stylePreset == .custom)
        preferences.applyStylePreset(.custom)
        #expect(preferences.transitionBars == .four)
    }

    @Test func strictnessMapsToConfidence() {
        let preferences = AutoMixPreferences(defaults: makeDefaults())
        #expect(preferences.strictness == .standard)
        preferences.applyStrictness(.strict)
        #expect(preferences.minimumAnalysisConfidence == 0.60)
        #expect(preferences.strictness == .strict)
        preferences.minimumAnalysisConfidence = 0.5
        #expect(preferences.strictness == .custom)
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
        #expect(plan.style == .echoOut)
        #expect(plan.styleReason == "tempo-gap")
        #expect(abs(plan.echoDelaySeconds - 0.375) < 0.001)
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
        #expect(unknown.style == .blend)
        // Clashing keys exit through an echo tail (~1.5 bars) instead
        // of a shortened clashing blend.
        #expect(abs(clashing.duration - 3) < 0.01)
        #expect(clashing.style == .echoOut)
        #expect(clashing.eqProfile == .endBassSwap)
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
        #expect(plan.style == .echoOut)
        #expect(abs(plan.duration - 3) < 0.01)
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
        // Split compensation plus the common offset toward -16 LUFS
        // (mean -18, so +2), each deck clamped to ±6 dB.
        #expect(extreme.outgoingGainDecibels == -4)
        #expect(extreme.incomingGainDecibels == 6)
        // Unknown true peaks assume -0.3 dBTP; +6 dB compensation and
        // coherent midpoint summing must engage the limiter.
        #expect(extreme.limiterDecibels < -3)
    }

    @Test func silenceTrimAlignsFallbackAndIncomingStart() throws {
        var incoming = analysis(bpm: 120)
        incoming = AutoMixTrackAnalysis(
            bpm: incoming.bpm, confidence: incoming.confidence,
            beats: incoming.beats, downbeats: incoming.downbeats,
            regionStart: 0,
            normalizedEnergy: incoming.normalizedEnergy,
            loudnessDecibels: (0..<incoming.loudnessDecibels.count).map {
                $0 < 150 ? -90 : -14
            },
            lowFrequencyRatios: incoming.lowFrequencyRatios,
            midFrequencyRatios: incoming.midFrequencyRatios,
            highFrequencyRatios: incoming.highFrequencyRatios,
            spectralNovelty: incoming.spectralNovelty,
            modelBeatActivations: incoming.modelBeatActivations,
            modelDownbeatActivations: incoming.modelDownbeatActivations,
            featureStatistics: incoming.featureStatistics,
            finalAllZeroSegmentCount: 0, analyzedSegmentCount: 1)
        #expect(abs((incoming.leadingSilenceEnd ?? -1) - 3) < 0.1)
        let plan = try #require(makePlan(
            outgoing: analysis(bpm: 120), incoming: incoming))
        #expect(plan.incomingStartTime >= 2.9)
    }

    @Test func gatedLUFSAndLimiterMath() {
        // Constant -14 dBFS mean square gates to about -14.7 LUFS
        // (the -0.691 BS.1770 constant).
        let meanSquare = [Double](repeating: pow(10, -1.4), count: 500)
        let lufs = AutoMixTrackAnalysis.gatedLUFS(meanSquare: meanSquare)
        #expect(abs((lufs ?? 0) - (-14.691)) < 0.01)
        #expect(AutoMixFadeEnvelope.limiterGain(
            at: 0, limiterDecibels: -3) == 1)
        #expect(AutoMixFadeEnvelope.limiterGain(
            at: 1, limiterDecibels: -3) == 1)
        #expect(abs(Double(AutoMixFadeEnvelope.limiterGain(
            at: 0.5, limiterDecibels: -3)) - pow(10, -3.0 / 20)) < 0.001)
        // Echo wet opens then fully closes so the deck can be cleared.
        #expect(AutoMixFadeEnvelope.echoWetMix(at: 0) == 0)
        #expect(AutoMixFadeEnvelope.echoWetMix(at: 0.4) > 0.3)
        #expect(AutoMixFadeEnvelope.echoWetMix(at: 1) == 0)
    }

    @Test func eqProfilesHandBandsInOrder() {
        let early = AutoMixEqualizerEnvelope.adjustments(
            at: 0.2, profile: .staggered)
        // Highs move first, lows still belong to the outgoing deck.
        #expect(early.outgoing.high < -1)
        #expect(early.outgoing.low == 0)
        let late = AutoMixEqualizerEnvelope.adjustments(
            at: 0.7, profile: .endBassSwap)
        #expect(late.outgoing.low > -6)
        let center = AutoMixEqualizerEnvelope.adjustments(
            at: 0.7, profile: .centerBassSwap)
        #expect(center.outgoing.low < late.outgoing.low)
    }
}
