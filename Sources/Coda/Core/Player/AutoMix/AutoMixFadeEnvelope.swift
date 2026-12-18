// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Foundation

enum AutoMixFadeEnvelope {
    static func gains(
        at rawProgress: Double,
        curve: AutoMixFadeCurve
    ) -> (outgoing: Float, incoming: Float) {
        let progress = min(max(rawProgress, 0), 1)
        switch curve {
        case .equalPower:
            let smoothed =
                progress * progress * (3 - 2 * progress)
            return (
                Float(cos(smoothed * .pi / 2)),
                Float(sin(smoothed * .pi / 2))
            )
        case .smooth:
            let smoothed =
                progress * progress * (3 - 2 * progress)
            return (
                Float(1 - smoothed),
                Float(smoothed)
            )
        case .linear:
            return (
                Float(1 - progress),
                Float(progress)
            )
        }
    }

    /// Fade gains with the plan's loudness compensation applied. The
    /// outgoing offset ramps in over the first half (it is the only deck
    /// audible at the start, so a constant offset would step its level)
    /// and the incoming offset releases over the second half, landing the
    /// incoming track at native level when the transition ends; both
    /// offsets are fully applied at the midpoint, where the decks are
    /// equally loud. Zero offsets reproduce `gains(at:curve:)` exactly.
    static func gains(
        at rawProgress: Double,
        curve: AutoMixFadeCurve,
        outgoingGainDecibels: Double,
        incomingGainDecibels: Double
    ) -> (outgoing: Float, incoming: Float) {
        let progress = min(max(rawProgress, 0), 1)
        let base = gains(at: progress, curve: curve)
        let outgoingDecibels = outgoingGainDecibels
            * smoothstep(progress / 0.5)
        let incomingDecibels = incomingGainDecibels
            * (1 - smoothstep((progress - 0.5) / 0.5))
        return (
            base.outgoing
                * Float(pow(10, outgoingDecibels / 20)),
            base.incoming
                * Float(pow(10, incomingDecibels / 20))
        )
    }

    /// Overlap limiter: both decks are pulled down by up to
    /// `limiterDecibels` (<= 0) with a raised-cosine bump peaking at the
    /// midpoint, where coherent kick alignment can add ~3 dB over the
    /// equal-power sum. Zero at both ends, so neither deck steps.
    static func limiterGain(at rawProgress: Double, limiterDecibels: Double) -> Float {
        guard limiterDecibels < 0 else { return 1 }
        let progress = min(max(rawProgress, 0), 1)
        let bump = sin(progress * .pi)
        return Float(pow(10, limiterDecibels * bump * bump / 20))
    }

    /// Echo-out gains: the outgoing dry signal is pulled down fast
    /// (gone by ~45% of the window) while its delay/reverb tail carries
    /// the exit; the incoming deck rises into the space and is at full
    /// level by ~70%, landing on the phrase. Loudness compensation and
    /// the limiter ride on top as in `gains(at:curve:...)`.
    static func echoOutGains(
        at rawProgress: Double,
        outgoingGainDecibels: Double,
        incomingGainDecibels: Double,
        limiterDecibels: Double
    ) -> (outgoing: Float, incoming: Float) {
        let progress = min(max(rawProgress, 0), 1)
        let outgoingDry = cos(smoothstep(progress / 0.45) * .pi / 2)
        let incomingRise = sin(smoothstep((progress - 0.1) / 0.6) * .pi / 2)
        let limiter = Double(limiterGain(
            at: progress, limiterDecibels: limiterDecibels))
        return (
            Float(outgoingDry
                * pow(10, outgoingGainDecibels / 20) * limiter),
            Float(incomingRise
                * pow(10, incomingGainDecibels
                    * (1 - smoothstep((progress - 0.5) / 0.5)) / 20)
                * limiter)
        )
    }

    /// Wet level for the outgoing echo tail: opens over the first
    /// quarter (the last phrase feeds the delay), holds, then decays to
    /// zero by the end so the deck can be cleared without a cut tail.
    static func echoWetMix(at rawProgress: Double) -> Float {
        let progress = min(max(rawProgress, 0), 1)
        let open = smoothstep(progress / 0.25)
        let close = 1 - smoothstep((progress - 0.55) / 0.45)
        return Float(0.38 * open * close)
    }

    private static func smoothstep(
        _ rawValue: Double
    ) -> Double {
        let value = min(max(rawValue, 0), 1)
        return value * value * (3 - 2 * value)
    }
}
