// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Foundation

nonisolated enum AutoMixTransitionOverlapScorer {
    static func penalty(
        outgoingStart: TimeInterval,
        incomingStart: TimeInterval,
        transitionDuration: TimeInterval,
        outgoingEndRate: Double,
        incomingStartRate: Double,
        outgoing: AutoMixTrackAnalysis,
        incoming: AutoMixTrackAnalysis
    ) -> Double {
        let sampleCount = 16
        var continuityPenalty = 0.0
        var lowFrequencyCrowding = 0.0
        var midFrequencyCrowding = 0.0
        var vocalCrowding = 0.0
        var spectralMismatch = 0.0
        var loudnessMismatch = 0.0
        let outgoingReference = Double(
            AutoMixTransitionSignalMetrics
                .meanEnergy(
                    from: outgoingStart,
                    duration: 1,
                    analysis: outgoing
                )
        )
        let incomingEndTime =
            incomingStart
                + AutoMixTempoEnvelope
                    .contentDuration(
                        wallClockDuration:
                            transitionDuration,
                        startRate:
                            incomingStartRate,
                        endRate: 1
                    )
        let incomingReference = Double(
            AutoMixTransitionSignalMetrics
                .meanEnergy(
                    from:
                        max(
                            incomingEndTime - 1,
                            incomingStart
                        ),
                    duration: 1,
                    analysis: incoming
                )
        )

        for sampleIndex in 0...sampleCount {
            let progress =
                Double(sampleIndex)
                    / Double(sampleCount)
            let outgoingTime =
                outgoingStart
                    + AutoMixTempoEnvelope
                        .contentDuration(
                            wallClockDuration:
                                transitionDuration,
                            startRate: 1,
                            endRate:
                                outgoingEndRate,
                            through: progress
                        )
            let incomingTime =
                incomingStart
                    + AutoMixTempoEnvelope
                        .contentDuration(
                            wallClockDuration:
                                transitionDuration,
                            startRate:
                                incomingStartRate,
                            endRate: 1,
                            through: progress
                        )
            let gains = AutoMixFadeEnvelope.gains(
                at: progress,
                curve: .equalPower
            )
            let outgoingGain =
                Double(gains.outgoing)
            let incomingGain =
                Double(gains.incoming)
            let outgoingEnergy =
                Double(
                    outgoing.energy(
                        at: outgoingTime
                    )
                )
            let incomingEnergy =
                Double(
                    incoming.energy(
                        at: incomingTime
                    )
                )
            let combinedEnergy =
                outgoingEnergy * outgoingGain
                    + incomingEnergy
                        * incomingGain
            let expectedEnergy =
                outgoingReference
                    + (
                        incomingReference
                            - outgoingReference
                    ) * progress
            continuityPenalty += min(
                abs(
                    combinedEnergy
                        - expectedEnergy
                ),
                1
            )

            let outgoingProfile =
                outgoing.spectralProfile(
                    at: outgoingTime
                )
            let incomingProfile =
                incoming.spectralProfile(
                    at: incomingTime
                )
            let overlapGain =
                min(outgoingGain, incomingGain)
            lowFrequencyCrowding += min(
                Double(outgoingProfile.low)
                    * outgoingGain,
                Double(incomingProfile.low)
                    * incomingGain
            )
            let outgoingMidPresence =
                max(
                    Double(outgoingProfile.mid)
                        - 0.3,
                    0
                ) * outgoingEnergy
            let incomingMidPresence =
                max(
                    Double(incomingProfile.mid)
                        - 0.3,
                    0
                ) * incomingEnergy
            midFrequencyCrowding += min(
                outgoingMidPresence
                    * outgoingGain,
                incomingMidPresence
                    * incomingGain
            )
            // Two vocals at once is the most audible overlap failure, so
            // it is penalized on its own, beyond generic mid crowding.
            vocalCrowding += min(
                vocalPresence(
                    profile: outgoingProfile,
                    energy: outgoingEnergy,
                    analysis: outgoing,
                    at: outgoingTime
                ) * outgoingGain,
                vocalPresence(
                    profile: incomingProfile,
                    energy: incomingEnergy,
                    analysis: incoming,
                    at: incomingTime
                ) * incomingGain
            )
            spectralMismatch +=
                spectralDifference(
                    outgoingProfile,
                    incomingProfile
                ) * overlapGain
            loudnessMismatch +=
                loudnessDifference(
                    outgoing: outgoing,
                    outgoingTime: outgoingTime,
                    incoming: incoming,
                    incomingTime: incomingTime
                ) * overlapGain
        }

        let divisor =
            Double(sampleCount + 1)
        // Vocal crowding takes the largest share after continuity;
        // loudness mismatch is weighted down because the planner now
        // compensates level differences with per-deck gain.
        return min(
            continuityPenalty / divisor * 0.30
                + lowFrequencyCrowding
                    / divisor * 0.18
                + midFrequencyCrowding
                    / divisor * 0.10
                + vocalCrowding
                    / divisor * 0.22
                + spectralMismatch
                    / divisor * 0.08
                + loudnessMismatch
                    / divisor * 0.12,
            1
        )
    }

    /// How present a vocal is at one instant, 0...1. Prefers the
    /// analyzer's vocal-activity series when it has one; the mid-band
    /// proxy (mid dominance scaled by energy, lifted by spectral novelty
    /// so syllable onsets count) covers analyses without it and acts as a
    /// floor when the series under-reports.
    private static func vocalPresence(
        profile: AutoMixSpectralProfile,
        energy: Double,
        analysis: AutoMixTrackAnalysis,
        at time: TimeInterval
    ) -> Double {
        let midDominance = min(
            max((Double(profile.mid) - 0.3) / 0.2, 0),
            1
        )
        let novelty = min(
            max(Double(analysis.novelty(at: time)), 0),
            1
        )
        let proxy = midDominance
            * min(max(energy, 0), 1)
            * (0.6 + 0.4 * novelty)
        let analyzed = min(
            max(Double(analysis.vocalActivity(at: time)), 0),
            1
        )
        // Timed lyrics are ground truth: a sung line is a vocal, a gap
        // between lines is not, whatever the mid-band heuristic says.
        // The heuristic stays as a low floor for ad-libs the lyrics
        // sheet does not carry.
        if let lyric = analysis.lyricVocalPresence(at: time) {
            return max(lyric, proxy * 0.3)
        }
        return max(analyzed, proxy)
    }

    private static func spectralDifference(
        _ outgoing: AutoMixSpectralProfile,
        _ incoming: AutoMixSpectralProfile
    ) -> Double {
        abs(
            Double(outgoing.low)
                - Double(incoming.low)
        )
            + abs(
                Double(outgoing.mid)
                    - Double(incoming.mid)
            )
            + abs(
                Double(outgoing.high)
                    - Double(incoming.high)
            )
    }

    private static func loudnessDifference(
        outgoing: AutoMixTrackAnalysis,
        outgoingTime: TimeInterval,
        incoming: AutoMixTrackAnalysis,
        incomingTime: TimeInterval
    ) -> Double {
        let outgoingLoudness =
            Double(
                outgoing.loudness(
                    at: outgoingTime
                )
            )
        let incomingLoudness =
            Double(
                incoming.loudness(
                    at: incomingTime
                )
            )
        guard outgoingLoudness.isFinite,
              incomingLoudness.isFinite else {
            return 0
        }
        return min(
            abs(
                outgoingLoudness
                    - incomingLoudness
            ) / 18,
            1
        )
    }
}
