import Foundation

/// The one owner of "is the playing song fed enough for background work
/// to use the network". Queue prefetch (fix18) and AutoMix analysis both
/// yield to the playing song; they used to each carry their own copy of
/// the 80% / 45 s thresholds. The thresholds and the starvation judgment
/// live here now; callers keep only their own state (low-water latch,
/// fallback stretch, waiting loop).
enum PlaybackBandwidthGate {
    /// Cache progress that opens prefetch address resolution.
    static let resolveProgress = 0.5
    /// Cache progress that opens prefetch download — and the level below
    /// which AutoMix analysis waits.
    static let downloadProgress = 0.8
    /// Seconds of buffered lead over the playhead that open both stages.
    static let leadSeconds = 45.0
    /// Continuous stable playback that opens the gate for a stream with
    /// no cache progress to read (encrypted or trial sources).
    static let fallbackStableSeconds = 20.0
    static let fallbackWakeMarginSeconds = 0.5
    /// Low-water reports arriving this soon after a seek are treated as
    /// stale (queued before it); a genuine one re-reports within 250 ms.
    static let staleLowWaterGraceSeconds = 0.5

    /// Buffered seconds ahead of the playhead, or -1 when the stream
    /// reports no cache progress to measure from.
    static func leadSeconds(progress: Double?, duration: TimeInterval,
                            playhead: TimeInterval) -> Double {
        guard let progress, duration > 0 else { return -1 }
        return (progress - min(max(playhead / duration, 0), 1)) * duration
    }

    /// The two prefetch stages. The lead opens both: download opening at
    /// 45 s of lead must not be emptied by a resolve gate still waiting
    /// for 50% cached.
    static func prefetchHeld(isLocal: Bool, fallbackOpen: Bool,
                             progress: Double?, leadSeconds: Double,
                             isBuffering: Bool, lowWaterHeld: Bool)
        -> (downloadHeld: Bool, resolveHeld: Bool) {
        let resolveOpen = isLocal || fallbackOpen
            || (progress ?? 0) >= resolveProgress
            || leadSeconds >= Self.leadSeconds
        let downloadOpen = isLocal || fallbackOpen
            || (progress ?? 0) >= downloadProgress
            || leadSeconds >= Self.leadSeconds
        return (downloadHeld: isBuffering || lowWaterHeld || !downloadOpen,
                resolveHeld: isBuffering || lowWaterHeld || !resolveOpen)
    }

    /// Whether the playing song is starving and background analysis must
    /// wait: buffering, or a stream cache under 80% with less than 45 s
    /// of lead over the playhead. A cache reporting no progress (0 or
    /// nil — local, encrypted, not started) is not starvation evidence.
    static func isStarved(isBuffering: Bool, cacheProgress: Double?,
                          duration: TimeInterval, playhead: TimeInterval) -> Bool {
        if isBuffering { return true }
        guard let progress = cacheProgress, progress > 0, progress < downloadProgress else {
            return false
        }
        return progress * duration - playhead < leadSeconds
    }
}
