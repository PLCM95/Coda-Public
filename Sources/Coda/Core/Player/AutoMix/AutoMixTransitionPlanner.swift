// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Foundation

enum AutoMixTransitionKind: String, Sendable {
    case smart
    case fixed
    case fallback
}

/// Harmonic relationship between the outgoing and incoming tracks.
/// `makePlan` derives it from `AutoMixTrackAnalysis.musicalKey` on both
/// sides unless the caller passes an explicit value; `.unknown` leaves
/// planning exactly as it was before this input existed.
nonisolated enum AutoMixKeyCompatibility: String, Sendable, Equatable {
    /// Same/adjacent Camelot key: a long overlap is harmonically safe.
    case compatible
    /// Distant keys: sustained overlap would clash, so shorten it.
    case clashing
    /// Not analyzed.
    case unknown
}

struct AutoMixTransitionPlan: Equatable, Sendable {
    let kind: AutoMixTransitionKind
    let outgoingStartTime: TimeInterval
    let duration: TimeInterval
    let incomingStartTime: TimeInterval
    let outgoingEndPlaybackRate: Double
    let incomingStartPlaybackRate: Double
    let fadeCurve: AutoMixFadeCurve
    let confidence: Double?
    /// Loudness compensation for the overlap, split half/half between the
    /// decks and clamped to ±6 dB each. Zero when no analysis was available
    /// (fixed/fallback plans) or the tracks already match within 1 dB.
    /// Apply through `AutoMixFadeEnvelope.gains(at:curve:
    /// outgoingGainDecibels:incomingGainDecibels:)`, which ramps the
    /// outgoing offset in and releases the incoming offset by the end of
    /// the transition so neither deck steps in level.
    let outgoingGainDecibels: Double
    let incomingGainDecibels: Double
}

enum AutoMixTransitionPlanner {
    /// Overlap used when the tempo gap is too wide to beat-match: a short
    /// crossfade at native pitch instead of a long, drifting overlap.
    static let shortFadeDuration: TimeInterval = 3
    /// Longest overlap allowed when the keys clash.
    static let clashingKeyMaximumDuration: TimeInterval = 4
    /// A compatible key may stretch the requested overlap by this factor
    /// (tempo permitting), up to `compatibleKeyMaximumDuration`.
    static let compatibleKeyDurationFactor = 1.5
    static let compatibleKeyMaximumDuration: TimeInterval = 20
    /// Per-deck loudness compensation limit.
    static let maximumGainCompensationDecibels = 6.0

    private struct TempoDecision {
        let alignedIncomingBPM: Double
        let outgoingEndRate: Double
        let incomingStartRate: Double
        /// Cap on the overlap length implied by the tempo gap;
        /// `.infinity` when the tempos beat-match exactly.
        let maximumDuration: TimeInterval
        /// True when both decks can hold a common tempo for the whole
        /// overlap (gap within the adjustment limit).
        let isExactMatch: Bool
    }

    static func makePlan(
        configuration: AutoMixConfiguration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMixPairAnalysis?,
        keyCompatibility: AutoMixKeyCompatibility? = nil
    ) -> AutoMixTransitionPlan? {
        let outgoingDuration = max(outgoingDuration, 0)
        let incomingDuration = max(incomingDuration, 0)
        guard outgoingDuration > 1, incomingDuration > 1 else {
            return nil
        }

        if configuration.mode == .fixed {
            return fixedPlan(
                kind: .fixed,
                duration: configuration.fixedDuration,
                outgoingDuration: outgoingDuration,
                incomingDuration: incomingDuration,
                fadeCurve: configuration.fadeCurve
            )
        }

        if let analysis,
           let smartPlan = smartPlan(
               configuration: configuration,
               outgoingDuration: outgoingDuration,
               incomingDuration: incomingDuration,
               analysis: analysis,
               keyCompatibility: keyCompatibility
           ) {
            return smartPlan
        }

        switch configuration.fallbackBehavior {
        case .crossfade:
            return fixedPlan(
                kind: .fallback,
                duration: configuration.fixedDuration,
                outgoingDuration: outgoingDuration,
                incomingDuration: incomingDuration,
                fadeCurve: configuration.fadeCurve,
                outgoingEndOffset: estimatedTailCutDuration(
                    bars: configuration.tailCutBars
                )
            )
        case .shortCrossfade:
            return fixedPlan(
                kind: .fallback,
                duration: Self.shortFadeDuration,
                outgoingDuration: outgoingDuration,
                incomingDuration: incomingDuration,
                fadeCurve: configuration.fadeCurve,
                outgoingEndOffset: estimatedTailCutDuration(
                    bars: configuration.tailCutBars
                )
            )
        case .normal:
            return nil
        }
    }

    private static func smartPlan(
        configuration: AutoMixConfiguration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMixPairAnalysis,
        keyCompatibility: AutoMixKeyCompatibility?
    ) -> AutoMixTransitionPlan? {
        let keyCompatibility = keyCompatibility ?? Self.keyCompatibility(
            outgoing: analysis.outgoing.musicalKey,
            incoming: analysis.incoming.musicalKey
        )
        let confidence = min(
            analysis.outgoing.confidence,
            analysis.incoming.confidence
        )
        guard confidence >= configuration.minimumAnalysisConfidence,
              analysis.outgoing.bpm.isFinite,
              analysis.incoming.bpm.isFinite,
              analysis.outgoing.bpm > 0,
              analysis.incoming.bpm > 0,
              !analysis.outgoing.beats.isEmpty,
              !analysis.incoming.beats.isEmpty else {
            return nil
        }

        let requestedDuration = Double(configuration.transitionBars * 4)
            * (60 / analysis.outgoing.bpm
               + 60 / alignedIncomingBPM(
                   outgoingBPM: analysis.outgoing.bpm,
                   incomingBPM: analysis.incoming.bpm
               )) / 2
        let tempo = tempoDecision(
            outgoingBPM: analysis.outgoing.bpm,
            incomingBPM: analysis.incoming.bpm,
            configuration: configuration,
            requestedDuration: requestedDuration
        )
        let outgoingSecondsPerBeat = 60 / analysis.outgoing.bpm
        let secondsPerBar = outgoingSecondsPerBeat * 4
        let desiredOutgoingEnd = min(
            max(
                outgoingDuration
                    - Double(configuration.tailCutBars) * secondsPerBar,
                1
            ),
            outgoingDuration
        )
        let averageOutgoingRate = (1 + tempo.outgoingEndRate) / 2
        let averageIncomingRate = (tempo.incomingStartRate + 1) / 2
        let maximumDuration = min(
            max((desiredOutgoingEnd - 0.5) / max(averageOutgoingRate, 0.01), 0),
            max((incomingDuration - 0.5) / max(averageIncomingRate, 0.01), 0),
            32
        )

        var desiredDuration = requestedDuration
        if keyCompatibility == .compatible, tempo.isExactMatch {
            desiredDuration = min(
                requestedDuration * Self.compatibleKeyDurationFactor,
                Self.compatibleKeyMaximumDuration
            )
        }
        desiredDuration = min(desiredDuration, tempo.maximumDuration)
        if keyCompatibility == .clashing {
            desiredDuration = min(
                desiredDuration,
                Self.clashingKeyMaximumDuration
            )
        }
        let transitionDuration = min(
            max(desiredDuration, Self.shortFadeDuration),
            maximumDuration
        )
        guard transitionDuration >= 1 else {
            return nil
        }

        guard let candidate = AutoMixTransitionScorer.bestCandidate(
            outgoing: analysis.outgoing,
            incoming: analysis.incoming,
            outgoingDuration: outgoingDuration,
            incomingDuration: incomingDuration,
            desiredOutgoingEnd: desiredOutgoingEnd,
            transitionDuration: transitionDuration,
            outgoingEndRate: tempo.outgoingEndRate,
            incomingStartRate: tempo.incomingStartRate,
            skipsQuietOpening: configuration.skipsQuietOpening
        ) else {
            return nil
        }

        let gains = gainCompensation(
            outgoing: analysis.outgoing,
            outgoingStart: candidate.outgoingStartTime,
            outgoingEndRate: tempo.outgoingEndRate,
            incoming: analysis.incoming,
            incomingStart: candidate.incomingStartTime,
            incomingStartRate: tempo.incomingStartRate,
            transitionDuration: transitionDuration
        )
        return AutoMixTransitionPlan(
            kind: .smart,
            outgoingStartTime: candidate.outgoingStartTime,
            duration: transitionDuration,
            incomingStartTime: candidate.incomingStartTime,
            outgoingEndPlaybackRate: tempo.outgoingEndRate,
            incomingStartPlaybackRate: tempo.incomingStartRate,
            fadeCurve: configuration.fadeCurve,
            confidence: confidence,
            outgoingGainDecibels: gains.outgoing,
            incomingGainDecibels: gains.incoming
        )
    }

    /// Camelot-wheel relationship between two detected keys. Same code,
    /// ±1 on the wheel, or the relative major/minor (same number, other
    /// letter) blend safely; three or more steps away (or two steps with a
    /// mode change) clash. The in-between cases stay `.unknown` so they
    /// neither stretch nor shorten the overlap. Stretching on a wrong key
    /// is worse than shortening on one, so `.compatible` additionally
    /// requires both detections to be at least 0.5 confident.
    static func keyCompatibility(
        outgoing: AutoMixMusicalKey,
        incoming: AutoMixMusicalKey
    ) -> AutoMixKeyCompatibility {
        guard let outgoingCode = camelot(outgoing),
              let incomingCode = camelot(incoming) else {
            return .unknown
        }
        let step = abs(outgoingCode.number - incomingCode.number)
        let distance = min(step, 12 - step)
        let sameMode = outgoingCode.isMinor == incomingCode.isMinor
        if (sameMode && distance <= 1) || (!sameMode && distance == 0) {
            return min(outgoing.confidence, incoming.confidence) >= 0.5
                ? .compatible
                : .unknown
        }
        if distance >= 3 || (!sameMode && distance >= 2) {
            return .clashing
        }
        return .unknown
    }

    private static func camelot(
        _ key: AutoMixMusicalKey
    ) -> (number: Int, isMinor: Bool)? {
        guard key.isKnown, let code = key.camelotCode,
              let number = Int(code.dropLast()) else {
            return nil
        }
        return (number, key.isMinor)
    }

    /// Picks playback rates for the tempo gap, in three regimes measured in
    /// log-percent (`|ln(aligned / outgoing)| * 100`, symmetric for faster
    /// and slower incoming tracks) against the user's adjustment limit:
    ///
    /// - Within the limit: exact match. The outgoing deck ramps
    ///   1 → ratio and the incoming 1/ratio → 1, so both decks share one
    ///   effective tempo at every point of the overlap.
    /// - Up to twice the limit: split the adjustment — each deck moves
    ///   half the log gap (outgoing ends at √ratio, incoming starts at
    ///   1/√ratio), so neither deck exceeds the limit while together they
    ///   cover twice it. The decks no longer share a tempo throughout, so
    ///   the overlap is shortened in proportion to the excess.
    /// - Beyond twice the limit: no tempo adjustment at all and a short
    ///   ~3 s crossfade; bending both decks to their limits would still
    ///   leave the beats drifting audibly for the whole overlap.
    ///
    /// With tempo matching disabled the rates stay at 1 and the requested
    /// length is kept, as before.
    private static func tempoDecision(
        outgoingBPM: Double,
        incomingBPM: Double,
        configuration: AutoMixConfiguration,
        requestedDuration: TimeInterval
    ) -> TempoDecision {
        let aligned = alignedIncomingBPM(
            outgoingBPM: outgoingBPM,
            incomingBPM: incomingBPM
        )
        let ratio = aligned / outgoingBPM
        let gapPercent = abs(log(ratio)) * 100
        let limitPercent = log(
            1 + max(configuration.maximumTempoAdjustmentPercent, 0) / 100
        ) * 100
        let clampBound = 1 + max(
            configuration.maximumTempoAdjustmentPercent, 0
        ) / 100

        guard configuration.tempoMatchingEnabled, limitPercent > 0 else {
            return TempoDecision(
                alignedIncomingBPM: aligned,
                outgoingEndRate: 1,
                incomingStartRate: 1,
                maximumDuration: .infinity,
                isExactMatch: gapPercent <= limitPercent
            )
        }
        if gapPercent <= limitPercent {
            return TempoDecision(
                alignedIncomingBPM: aligned,
                outgoingEndRate: clamped(ratio, bound: clampBound),
                incomingStartRate: clamped(1 / ratio, bound: clampBound),
                maximumDuration: .infinity,
                isExactMatch: true
            )
        }
        if gapPercent <= 2 * limitPercent {
            let halfRatio = sqrt(ratio)
            return TempoDecision(
                alignedIncomingBPM: aligned,
                outgoingEndRate: clamped(halfRatio, bound: clampBound),
                incomingStartRate: clamped(1 / halfRatio, bound: clampBound),
                maximumDuration: max(
                    Self.shortFadeDuration,
                    requestedDuration * limitPercent / gapPercent
                ),
                isExactMatch: false
            )
        }
        return TempoDecision(
            alignedIncomingBPM: aligned,
            outgoingEndRate: 1,
            incomingStartRate: 1,
            maximumDuration: Self.shortFadeDuration,
            isExactMatch: false
        )
    }

    private static func alignedIncomingBPM(
        outgoingBPM: Double,
        incomingBPM: Double
    ) -> Double {
        [incomingBPM / 2, incomingBPM, incomingBPM * 2].min {
            abs($0 - outgoingBPM) < abs($1 - outgoingBPM)
        } ?? incomingBPM
    }

    private static func clamped(_ rate: Double, bound: Double) -> Double {
        min(max(rate, 1 / bound), bound)
    }

    /// Level offset that brings the incoming overlap window to the
    /// outgoing window's loudness, split half/half so neither deck moves
    /// more than ±6 dB. Loudness is the energy-average of the analyzer's
    /// per-frame dB values over each deck's overlap window; frames at the
    /// silence floor are ignored, and a side with no usable frames (or a
    /// difference under 1 dB) yields no compensation.
    private static func gainCompensation(
        outgoing: AutoMixTrackAnalysis,
        outgoingStart: TimeInterval,
        outgoingEndRate: Double,
        incoming: AutoMixTrackAnalysis,
        incomingStart: TimeInterval,
        incomingStartRate: Double,
        transitionDuration: TimeInterval
    ) -> (outgoing: Double, incoming: Double) {
        let outgoingContent = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: transitionDuration,
            startRate: 1,
            endRate: outgoingEndRate
        )
        let incomingContent = AutoMixTempoEnvelope.contentDuration(
            wallClockDuration: transitionDuration,
            startRate: incomingStartRate,
            endRate: 1
        )
        guard let outgoingDecibels = meanLoudnessDecibels(
                  of: outgoing,
                  from: outgoingStart,
                  duration: outgoingContent
              ),
              let incomingDecibels = meanLoudnessDecibels(
                  of: incoming,
                  from: incomingStart,
                  duration: incomingContent
              ) else {
            return (0, 0)
        }
        let difference = outgoingDecibels - incomingDecibels
        guard abs(difference) >= 1 else {
            return (0, 0)
        }
        let correction = min(
            max(difference, -2 * Self.maximumGainCompensationDecibels),
            2 * Self.maximumGainCompensationDecibels
        )
        return (-correction / 2, correction / 2)
    }

    private static func meanLoudnessDecibels(
        of analysis: AutoMixTrackAnalysis,
        from start: TimeInterval,
        duration: TimeInterval
    ) -> Double? {
        let sampleCount = max(Int((duration / 0.25).rounded()), 1)
        var powerSum = 0.0
        var usableCount = 0
        for sampleIndex in 0...sampleCount {
            let time = start
                + duration * Double(sampleIndex) / Double(sampleCount)
            let decibels = Double(analysis.loudness(at: time))
            guard decibels.isFinite, decibels > -60 else { continue }
            powerSum += pow(10, decibels / 10)
            usableCount += 1
        }
        guard usableCount > 0 else { return nil }
        return 10 * log10(powerSum / Double(usableCount))
    }

    private static func fixedPlan(
        kind: AutoMixTransitionKind,
        duration requestedDuration: TimeInterval,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        fadeCurve: AutoMixFadeCurve,
        outgoingEndOffset: TimeInterval = 0
    ) -> AutoMixTransitionPlan? {
        let outgoingEndTime = min(
            max(outgoingDuration - max(outgoingEndOffset, 0), 1),
            outgoingDuration
        )
        let duration = min(
            max(requestedDuration, 1),
            outgoingEndTime,
            max(incomingDuration - 1, 1)
        )
        guard duration >= 1 else {
            return nil
        }
        return AutoMixTransitionPlan(
            kind: kind,
            outgoingStartTime: max(outgoingEndTime - duration, 0),
            duration: duration,
            incomingStartTime: 0,
            outgoingEndPlaybackRate: 1,
            incomingStartPlaybackRate: 1,
            fadeCurve: fadeCurve,
            confidence: nil,
            outgoingGainDecibels: 0,
            incomingGainDecibels: 0
        )
    }

    private static func estimatedTailCutDuration(bars: Int) -> TimeInterval {
        Double(max(bars, 0)) * 4 * 0.5
    }
}
