// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Foundation

/// How the three EQ bands change hands during a blend. DJ practice:
/// every band has one owner at a time, and the low end swaps on a phrase
/// boundary. The planner picks per pair (key/energy), the envelope here
/// only shapes the curves.
nonisolated enum AutoMixEQProfile: String, Sendable, Equatable {
    /// Highs hand over first, mids next, lows swap around the middle.
    /// The default for compatible, tempo-matched blends.
    case staggered
    /// Lows swap early (center), highs/mids trail: incoming energy is
    /// clearly higher, so its bass should own the room sooner.
    case centerBassSwap
    /// Lows stay with the outgoing deck until late, then swap quickly:
    /// clashing keys / echo-out, where sustained low overlap muddies.
    case endBassSwap
}

nonisolated enum AutoMixEqualizerEnvelope {
    static func adjustments(
        at rawProgress: Double,
        profile: AutoMixEQProfile = .staggered
    ) -> (
        outgoing: (low: Float, mid: Float, high: Float),
        incoming: (low: Float, mid: Float, high: Float)
    ) {
        let progress = min(max(rawProgress, 0), 1)
        // (start, width) of each band's hand-over window per profile.
        let windows: (low: (Double, Double), mid: (Double, Double),
                      high: (Double, Double))
        switch profile {
        case .staggered:
            windows = (low: (0.38, 0.3), mid: (0.25, 0.45), high: (0.05, 0.4))
        case .centerBassSwap:
            windows = (low: (0.3, 0.28), mid: (0.4, 0.45), high: (0.45, 0.45))
        case .endBassSwap:
            windows = (low: (0.62, 0.26), mid: (0.3, 0.45), high: (0.15, 0.4))
        }
        func swap(_ window: (Double, Double)) -> Double {
            smoothstep((progress - window.0) / window.1)
        }
        let lowSwap = swap(windows.low)
        let midSwap = swap(windows.mid)
        let highSwap = swap(windows.high)
        // Full -12 dB on the low band (two basslines at once is mud),
        // gentler on mid/high so vocals and air crossfade rather than cut.
        return (
            outgoing: (
                low: Float(-12 * lowSwap),
                mid: Float(-7 * midSwap),
                high: Float(-5 * highSwap)
            ),
            incoming: (
                low: Float(-12 * (1 - lowSwap)),
                mid: Float(-7 * (1 - midSwap)),
                high: Float(-5 * (1 - highSwap))
            )
        )
    }

    private static func smoothstep(_ rawValue: Double) -> Double {
        let value = min(max(rawValue, 0), 1)
        return value * value * (3 - 2 * value)
    }
}
