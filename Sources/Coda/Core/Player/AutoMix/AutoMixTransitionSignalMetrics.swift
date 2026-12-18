// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Foundation

nonisolated struct AutoMixBeatCandidate:
    Sendable
{
    let time: TimeInterval
    let index: Int
}

nonisolated enum AutoMixTransitionSignalMetrics {
    static func boundaryStrength(
        at time: TimeInterval,
        analysis: AutoMixTrackAnalysis
    ) -> Double {
        let offsets = stride(
            from: -0.8,
            through: 0.8,
            by: 0.1
        )
        let novelty = offsets.map {
            Double(
                analysis.novelty(
                    at: max(time + $0, 0)
                )
            )
        }.max() ?? 0
        let before = Double(
            meanEnergy(
                from: max(time - 1.5, 0),
                duration: 1.5,
                analysis: analysis
            )
        )
        let after = Double(
            meanEnergy(
                from: time,
                duration: 1.5,
                analysis: analysis
            )
        )
        return min(
            novelty * 0.75
                + abs(after - before) * 0.25,
            1
        )
    }

    static func outgoingContourPenalty(
        at time: TimeInterval,
        analysis: AutoMixTrackAnalysis
    ) -> Double {
        let before = Double(
            meanEnergy(
                from: max(time - 2, 0),
                duration: 2,
                analysis: analysis
            )
        )
        let after = Double(
            meanEnergy(
                from: time,
                duration: 2,
                analysis: analysis
            )
        )
        return min(max(after - before, 0), 1)
    }

    static func incomingContourPenalty(
        at time: TimeInterval,
        analysis: AutoMixTrackAnalysis
    ) -> Double {
        let opening = Double(
            meanEnergy(
                from: time,
                duration: 1.5,
                analysis: analysis
            )
        )
        let following = Double(
            meanEnergy(
                from: time + 2,
                duration: 1.5,
                analysis: analysis
            )
        )
        return min(max(opening - following, 0), 1)
    }

    /// Distance from a 16-beat (4-bar) phrase boundary, 0 at the boundary
    /// and 1 mid-phrase. `beatIndex` is anchored to the first downbeat
    /// (see `beatCandidates`), so index 0 is bar 1 beat 1; indices before
    /// the first downbeat are negative and wrap correctly.
    static func phrasePenalty(
        beatIndex: Int
    ) -> Double {
        let remainder = ((beatIndex % 16) + 16) % 16
        return Double(
            min(remainder, 16 - remainder)
        ) / 8
    }

    /// Mean vocal-activity proxy over a window, for penalizing transitions
    /// that cut through singing. 0 when the analysis carries no vocal
    /// series.
    static func meanVocalActivity(
        from startTime: TimeInterval,
        duration: TimeInterval,
        analysis: AutoMixTrackAnalysis
    ) -> Float {
        guard !analysis.vocalActivity.isEmpty else { return 0 }
        let sampleCount = max(
            Int((duration / 0.1).rounded()),
            1
        )
        let values = (0...sampleCount).map {
            analysis.vocalActivity(
                at:
                    startTime
                    + Double($0)
                        * duration
                        / Double(sampleCount)
            )
        }
        return values.reduce(0, +)
            / Float(max(values.count, 1))
    }

    /// Harmonic-compatibility penalty in 0...1 from the Camelot wheel:
    /// same code 0, relative major/minor (same number, other letter) 0.15,
    /// one step (±1 number, same letter) 0.2, then rising with circular
    /// wheel distance. Unknown key on either side is neutral 0.5 — missing
    /// data should neither reward nor punish a candidate.
    static func keyCompatibilityPenalty(
        outgoing: AutoMixMusicalKey,
        incoming: AutoMixMusicalKey
    ) -> Double {
        guard outgoing.isKnown, incoming.isKnown,
              let outgoingCode = outgoing.camelotCode,
              let incomingCode = incoming.camelotCode,
              let outgoingNumber = Int(outgoingCode.dropLast()),
              let incomingNumber = Int(incomingCode.dropLast()) else {
            return 0.5
        }
        if outgoingCode == incomingCode {
            return 0
        }
        let numberDistance = abs(outgoingNumber - incomingNumber)
        let circularDistance = min(numberDistance, 12 - numberDistance)
        if circularDistance == 0 {
            return 0.15
        }
        let letterPenalty = outgoing.isMinor == incoming.isMinor ? 0.0 : 0.1
        return min(
            0.2
                + Double(circularDistance - 1) * 0.18
                + letterPenalty,
            1
        )
    }

    static func meanEnergy(
        from startTime: TimeInterval,
        duration: TimeInterval,
        analysis: AutoMixTrackAnalysis
    ) -> Float {
        let sampleCount = max(
            Int((duration / 0.1).rounded()),
            1
        )
        let values = (0...sampleCount).map {
            analysis.energy(
                at:
                    startTime
                        + Double($0)
                            * duration
                            / Double(sampleCount)
            )
        }
        return values.reduce(0, +)
            / Float(max(values.count, 1))
    }

    static func beatCandidates(
        in analysis: AutoMixTrackAnalysis
    ) -> [AutoMixBeatCandidate] {
        let sorted = (
            analysis.beats
                + analysis.downbeats
        ).filter(\.isFinite).sorted()
        let boundaries = sorted.reduce(
            into: [TimeInterval]()
        ) { result, time in
            guard let previous = result.last,
                  abs(time - previous) < 0.08 else {
                result.append(time)
                return
            }
        }
        // Anchor indices to the first downbeat so phrase phase is measured
        // from bar 1 beat 1, not from wherever the beat grid happened to
        // start. Candidates before it get negative indices.
        let anchorOffset =
            analysis.downbeats.first.flatMap { firstDownbeat in
                boundaries.indices.min {
                    abs(boundaries[$0] - firstDownbeat)
                        < abs(boundaries[$1] - firstDownbeat)
                }.flatMap { index in
                    abs(boundaries[index] - firstDownbeat) < 0.08
                        ? index
                        : nil
                }
            } ?? 0
        return boundaries.enumerated().map {
            AutoMixBeatCandidate(
                time: $0.element,
                index: $0.offset - anchorOffset
            )
        }
    }
}
