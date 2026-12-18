// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Foundation

nonisolated struct AutoMixTransitionCandidate:
    Sendable
{
    let outgoingStartTime: TimeInterval
    let incomingStartTime: TimeInterval
    let score: Double
}

nonisolated enum AutoMixTransitionScorer {
    /// Latest point the incoming track may start from, however long its
    /// intro is; skipping deeper than this throws away too much of the song.
    static let maximumIncomingStartTime: TimeInterval = 16
    /// The outgoing transition may not start before this fraction of the
    /// track, nor more than `maximumOutgoingLeadTime` before the desired
    /// end, whichever binds later (short tracks / long tails aside).
    static let earliestOutgoingStartFraction = 0.75
    static let maximumOutgoingLeadTime: TimeInterval = 60

    static func bestCandidate(
        outgoing: AutoMixTrackAnalysis,
        incoming: AutoMixTrackAnalysis,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        desiredOutgoingEnd: TimeInterval,
        transitionDuration: TimeInterval,
        outgoingEndRate: Double,
        incomingStartRate: Double,
        skipsQuietOpening: Bool
    ) -> AutoMixTransitionCandidate? {
        let outgoingContentDuration =
            AutoMixTempoEnvelope.contentDuration(
                wallClockDuration:
                    transitionDuration,
                startRate: 1,
                endRate: outgoingEndRate
            )
        let incomingContentDuration =
            AutoMixTempoEnvelope.contentDuration(
                wallClockDuration:
                    transitionDuration,
                startRate: incomingStartRate,
                endRate: 1
            )
        let latestOutgoingStart =
            desiredOutgoingEnd
                - outgoingContentDuration
        let latestIncomingStart =
            min(
                incomingDuration * 0.25,
                Self.maximumIncomingStartTime,
                incomingDuration
                    - incomingContentDuration
                    - 0.25
            )
        guard latestOutgoingStart > 0,
              latestIncomingStart >= 0 else {
            return nil
        }

        let outgoingBeats =
            AutoMixTransitionSignalMetrics
                .beatCandidates(in: outgoing)
        let incomingBeats =
            AutoMixTransitionSignalMetrics
                .beatCandidates(in: incoming)
        guard !outgoingBeats.isEmpty,
              !incomingBeats.isEmpty else {
            return nil
        }

        let targetOutgoingStart =
            latestOutgoingStart
        // Keep the search near the end of the track: starting the blend
        // from the middle of the song (the old 52% floor) cut far too much
        // of it. The lookback before the target start still leaves room
        // for a phrase boundary or a vocal-free gap to win on score.
        let earliestOutgoingStart = min(
            max(
                outgoingDuration
                    * Self.earliestOutgoingStartFraction,
                desiredOutgoingEnd
                    - Self.maximumOutgoingLeadTime,
                targetOutgoingStart
                    - max(
                        transitionDuration * 1.5,
                        16
                    ),
                outgoing.regionStart
            ),
            latestOutgoingStart
        )
        var outgoingCandidates =
            outgoingBeats.filter {
                $0.time >= earliestOutgoingStart
                    && $0.time
                        <= latestOutgoingStart + 0.08
            }
        if outgoingCandidates.isEmpty {
            // Sparse beat grid: fall back to the last few beats before the
            // target rather than reopening the whole track.
            outgoingCandidates =
                outgoingBeats.filter {
                    $0.time
                        <= latestOutgoingStart + 0.08
                }.suffix(16)
        }

        // Silence trim: never start the incoming deck inside its
        // leading silence when the listener asked to skip quiet
        // openings; the first audible moment is the floor.
        let incomingFloor = skipsQuietOpening
            ? min(incoming.leadingSilenceEnd ?? 0, latestIncomingStart)
            : 0
        var incomingCandidates =
            incomingBeats.filter {
                $0.time >= incomingFloor - 0.08
                    && $0.time
                        <= latestIncomingStart + 0.08
            }
        if incomingCandidates.isEmpty,
           latestIncomingStart >= 0 {
            incomingCandidates = [
                AutoMixBeatCandidate(
                    time: incomingFloor,
                    index: 0
                )
            ]
        }
        guard !outgoingCandidates.isEmpty,
              !incomingCandidates.isEmpty else {
            return nil
        }

        var bestCandidate:
            AutoMixTransitionCandidate?
        for outgoingCandidate in outgoingCandidates {
            for incomingCandidate in incomingCandidates {
                let score = score(
                    outgoingCandidate:
                        outgoingCandidate,
                    incomingCandidate:
                        incomingCandidate,
                    targetOutgoingStart:
                        targetOutgoingStart,
                    transitionDuration:
                        transitionDuration,
                    outgoingEndRate:
                        outgoingEndRate,
                    incomingStartRate:
                        incomingStartRate,
                    outgoing: outgoing,
                    incoming: incoming,
                    skipsQuietOpening:
                        skipsQuietOpening
                )
                if let bestCandidate,
                   score >= bestCandidate.score {
                    continue
                }
                bestCandidate =
                    AutoMixTransitionCandidate(
                        outgoingStartTime:
                            outgoingCandidate.time,
                        incomingStartTime:
                            incomingCandidate.time,
                        score: score
                    )
            }
        }
        return bestCandidate
    }

    private static func score(
        outgoingCandidate: AutoMixBeatCandidate,
        incomingCandidate: AutoMixBeatCandidate,
        targetOutgoingStart: TimeInterval,
        transitionDuration: TimeInterval,
        outgoingEndRate: Double,
        incomingStartRate: Double,
        outgoing: AutoMixTrackAnalysis,
        incoming: AutoMixTrackAnalysis,
        skipsQuietOpening: Bool
    ) -> Double {
        let timingPenalty = min(
            abs(
                outgoingCandidate.time
                    - targetOutgoingStart
            ) / max(transitionDuration * 1.25, 10),
            1
        )
        let phrasePenalty =
            (
                AutoMixTransitionSignalMetrics
                    .phrasePenalty(
                        beatIndex:
                            outgoingCandidate.index
                    )
                    + AutoMixTransitionSignalMetrics
                        .phrasePenalty(
                            beatIndex:
                                incomingCandidate.index
                        )
            ) / 2
        let boundaryPenalty =
            1
                - (
                    AutoMixTransitionSignalMetrics
                        .boundaryStrength(
                            at:
                                outgoingCandidate.time,
                            analysis: outgoing
                        )
                        + AutoMixTransitionSignalMetrics
                            .boundaryStrength(
                                at:
                                    incomingCandidate
                                        .time,
                                analysis: incoming
                            )
                ) / 2
        let contourPenalty =
            (
                AutoMixTransitionSignalMetrics
                    .outgoingContourPenalty(
                        at: outgoingCandidate.time,
                        analysis: outgoing
                    )
                    + AutoMixTransitionSignalMetrics
                        .incomingContourPenalty(
                            at: incomingCandidate.time,
                            analysis: incoming
                        )
            ) / 2
        let quietIncomingPenalty: Double
        if skipsQuietOpening {
            quietIncomingPenalty = max(
                0.2
                    - Double(
                        AutoMixTransitionSignalMetrics
                            .meanEnergy(
                                from:
                                    incomingCandidate
                                        .time,
                                duration: 1.5,
                                analysis: incoming
                            )
                    ),
                0
            ) / 0.2
        } else {
            quietIncomingPenalty = 0
        }
        let quietOutgoingPenalty = max(
            0.12
                - Double(
                    AutoMixTransitionSignalMetrics
                        .meanEnergy(
                            from:
                                outgoingCandidate.time,
                            duration: 1.5,
                            analysis: outgoing
                        )
                ),
            0
        ) / 0.12
        let overlapPenalty =
            AutoMixTransitionOverlapScorer
                .penalty(
                    outgoingStart:
                        outgoingCandidate.time,
                    incomingStart:
                        incomingCandidate.time,
                    transitionDuration:
                        transitionDuration,
                    outgoingEndRate:
                        outgoingEndRate,
                    incomingStartRate:
                        incomingStartRate,
                    outgoing: outgoing,
                    incoming: incoming
                )
        let tempoPenalty = min(
            abs(incomingStartRate - 1)
                / 0.08,
            1
        )

        // Timing dominates: starting near the intended end matters more
        // than a marginally prettier boundary half a minute earlier.
        // Overlap keeps its weight because it now also carries the
        // dual-vocal penalty; the increase is funded by phrase, boundary,
        // contour and the quiet-opening terms.
        return timingPenalty * 0.38
            + phrasePenalty * 0.06
            + boundaryPenalty * 0.14
            + contourPenalty * 0.10
            + quietIncomingPenalty * 0.07
            + quietOutgoingPenalty * 0.04
            + overlapPenalty * 0.17
            + tempoPenalty * 0.04
    }
}
