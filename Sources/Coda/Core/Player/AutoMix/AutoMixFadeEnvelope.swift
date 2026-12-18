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

    private static func smoothstep(
        _ rawValue: Double
    ) -> Double {
        let value = min(max(rawValue, 0), 1)
        return value * value * (3 - 2 * value)
    }
}
