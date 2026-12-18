// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation
import Foundation

/// The next song, resolved for a hand-over, with everything the player takes
/// over when it adopts it. Built and released by `PlayerService`.
@MainActor
final class AutoMixIncomingSource {
    let source: PlaybackSource
    /// A downloaded or cached file rather than a stream.
    let isLocal: Bool
    let servedQuality: String?
    let durationMS: Int?
    let externalSourceID: AudioSourceID?
    let externalSourceName: String?
    let externalQualityTitle: String?
    let externalBitrate: Int?
    var cacheLease: UUID?
    var offlineLease: OfflinePlaybackLease?
    var streamCache: StreamingAudioCacheWriter?
    var spectrumChannel: AudioSpectrum.Channel?

    init(source: PlaybackSource, isLocal: Bool, servedQuality: String?, durationMS: Int?,
         externalSourceID: AudioSourceID? = nil, externalSourceName: String? = nil,
         externalQualityTitle: String? = nil, externalBitrate: Int? = nil,
         cacheLease: UUID? = nil, offlineLease: OfflinePlaybackLease? = nil,
         streamCache: StreamingAudioCacheWriter? = nil) {
        self.source = source
        self.isLocal = isLocal
        self.servedQuality = servedQuality
        self.durationMS = durationMS
        self.externalSourceID = externalSourceID
        self.externalSourceName = externalSourceName
        self.externalQualityTitle = externalQualityTitle
        self.externalBitrate = externalBitrate
        self.cacheLease = cacheLease
        self.offlineLease = offlineLease
        self.streamCache = streamCache
    }
}

struct PreparedAutoMixContext {
    let outgoingTrackID: Int
    let incoming: Track
    let source: AutoMixIncomingSource
}

/// MeloX's AutoMix preparation: when the current song nears its end, resolve
/// the next one, analyze both (smart mode), plan the seam and load the next
/// song on the standby deck. The engine then runs the hand-over on its own.
///
/// Optimization A (coordination/execution layer):
/// - Analysis only ever covers the outgoing tail (60 s) and the incoming
///   head (60 s), through the analysis layer's region parameter
///   (`AutoMixAnalysisRegion.tail60` / `.head60`).
/// - Analysis never downloads: it runs only on a file that is already on
///   disk (the playing/downloaded file, or a completed audio-cache /
///   queue-prefetch copy found through `AudioCache`), or on a persisted
///   analysis. A remote track with no local copy falls back instead of
///   re-downloading the whole song for analysis.
/// - Analysis results persist on disk keyed by track + quality tier +
///   region, bounded and LRU-evicted, so a restart reuses them.
/// - Analysis yields to playback: while the player reports buffering (or
///   the playing stream's cache lead is under the fix18 prefetch gate),
///   preparation waits; there is no public low-water signal on
///   `PlayerService`, so `isBuffering` / `currentTrackCacheProgress` are
///   the read-only signals used.
/// - Album-sequential playback and spatial (全景声/Atmos) tiers never get
///   a transition; encrypted sources that cannot be analyzed fall back to
///   a short crossfade once, with a cooldown instead of a retry storm.
/// - The planner's loudness compensation (split between the decks, ±6 dB
///   each) is applied by the deck controller through the fade envelope,
///   so the incoming track lands at native level when the seam ends.
@MainActor
final class AutoMixPlaybackCoordinator {
    var onTransitionBegan: ((PreparedAutoMixContext, AutoMixTransitionPlan) -> Void)?
    var onTransitionProgress: ((Double) -> Void)?
    var onPlaybackHandoff: ((PreparedAutoMixContext) -> Void)?
    var onTransitionCompleted: ((PreparedAutoMixContext) -> Void)?

    private struct Attempt: Equatable, Hashable {
        let outgoingTrackID: Int
        let incomingTrackID: Int
    }

    private struct PlannedTransition {
        let attempt: Attempt
        let context: PreparedAutoMixContext
        let plan: AutoMixTransitionPlan
        let outgoingDuration: TimeInterval
    }

    /// What one analysis round produced, and why it fell back when it did.
    private struct AnalysisOutcome {
        var analysis: AutoMixPairAnalysis?
        var fallbackReason: String?
        /// Encrypted sources degrade to a short crossfade, whatever the
        /// configured fallback behavior says.
        var forcesShortFade = false
    }

    private struct AnalysisFailure {
        let at: Date
        let reason: String
        let forcesShortFade: Bool
    }

    /// Read-only public player state, sampled only while it still describes
    /// the outgoing track. `PlayerService` exposes no public prefetch
    /// low-water flag, so buffering and the stream-cache lead stand in.
    private struct PlayerSnapshot {
        let isBuffering: Bool
        let servedQuality: String?
        let externalQualityTitle: String?
        let source: PlaySource
        let shuffleEnabled: Bool
        let cacheProgress: Double?
    }

    private enum Tuning {
        /// Outgoing tail / incoming head covered by analysis.
        static let regionDuration: TimeInterval = 60
        /// A failed pair is not re-analyzed for this long, even if the
        /// preparation is cancelled and rebuilt (seek, queue edit, …).
        static let failureCooldown: TimeInterval = 600
        /// Below this much remaining time, buffering no longer defers
        /// preparation: the fallback plan is made instead.
        static let yieldDeadlineRemaining: TimeInterval = 30
    }

    private let engine: AudioPlaybackEngine
    private let analyzer: AutoMixAudioAnalyzer
    private let resolve: @MainActor (Track) async throws -> AutoMixIncomingSource
    private let discard: @MainActor (AutoMixIncomingSource) -> Void
    /// Timed-lyric sung intervals for a track, when already available
    /// locally (current song's loaded lyrics, stored offline lyrics).
    /// Never fetches over the network for a transition.
    private let vocalIntervals: @MainActor (Track) async -> [AutoMixVocalInterval]

    private var planningTask: Task<Void, Never>?
    private var deckPreparationTask: Task<Void, Never>?
    private var preparationGeneration = 0
    private var attempt: Attempt?
    private var plannedTransition: PlannedTransition?
    private var preparedContext: PreparedAutoMixContext?
    private var transitionHasBegun = false
    private var hasHandedOff = false
    private var latestRemainingTime = TimeInterval.infinity
    private var latestPreloadLeadTime: TimeInterval = 0
    private var analysisFailures: [Attempt: AnalysisFailure] = [:]
    private var lastSkipLogKey: String?
    private var lastYieldLogKey: String?

    init(engine: AudioPlaybackEngine, analyzer: AutoMixAudioAnalyzer,
         resolve: @escaping @MainActor (Track) async throws -> AutoMixIncomingSource,
         discard: @escaping @MainActor (AutoMixIncomingSource) -> Void,
         vocalIntervals: @escaping @MainActor (Track) async -> [AutoMixVocalInterval] = { _ in [] }) {
        self.engine = engine
        self.analyzer = analyzer
        self.resolve = resolve
        self.discard = discard
        self.vocalIntervals = vocalIntervals
        bindEngine()
    }

    /// Attaches lyric vocal intervals to a pair analysis; sides without
    /// lyrics keep the heuristic vocal-activity series.
    private func withVocalIntervals(
        _ pair: AutoMixPairAnalysis, outgoing: Track, incoming: Track
    ) async -> AutoMixPairAnalysis {
        var outgoingAnalysis = pair.outgoing
        var incomingAnalysis = pair.incoming
        outgoingAnalysis.vocalIntervals = await vocalIntervals(outgoing)
        incomingAnalysis.vocalIntervals = await vocalIntervals(incoming)
        return AutoMixPairAnalysis(
            outgoing: outgoingAnalysis, incoming: incomingAnalysis)
    }

    /// A hand-over is under way or ready; the player must not advance alone.
    var isEngaged: Bool { transitionHasBegun || preparedContext != nil }

    func prepareIfNeeded(
        isEnabled: Bool,
        isPlaying: Bool,
        repeatsCurrentSong: Bool,
        outgoing: Track?,
        outgoingSource: PlaybackSource?,
        outgoingSourceIsLocal: Bool,
        outgoingDuration: TimeInterval,
        outgoingProgress: TimeInterval,
        incoming: Track?,
        configuration: AutoMixConfiguration
    ) {
        guard isEnabled, isPlaying, !repeatsCurrentSong, !transitionHasBegun,
              let outgoing, let outgoingSource, let incoming, incoming.id != outgoing.id else {
            return
        }
        let nextAttempt = Attempt(outgoingTrackID: outgoing.id, incomingTrackID: incoming.id)
        let outgoingDuration = max(outgoingDuration, outgoing.duration)
        let remaining = max(outgoingDuration - outgoingProgress, 0)

        if let attempt, attempt != nextAttempt { cancel() }
        latestRemainingTime = remaining
        latestPreloadLeadTime = configuration.preloadLeadTime

        let snapshot = Self.playerSnapshot(forOutgoingID: outgoing.id)
        if let reason = Self.skipReason(outgoing: outgoing, incoming: incoming, snapshot: snapshot) {
            logSkipOnce(reason: reason, attempt: nextAttempt)
            if plannedTransition != nil || preparedContext != nil { cancel() }
            return
        }

        if plannedTransition?.attempt == nextAttempt {
            prepareDeckIfNeeded()
            return
        }

        guard planningTask == nil, deckPreparationTask == nil, preparedContext == nil,
              !engine.hasPreparedAutoMix, attempt != nextAttempt else { return }

        let leadTime = configuration.mode == .smart
            ? max(configuration.preloadLeadTime, 60)
            : configuration.preloadLeadTime
        if remaining > leadTime { return }

        // Yield to playback first: while the playing song is buffering and
        // there is still time, do not even resolve the next song. The next
        // tick retries; `attempt` stays unset so nothing is latched.
        if let snapshot, snapshot.isBuffering, remaining > Tuning.yieldDeadlineRemaining {
            logYieldOnce(attempt: nextAttempt, remaining: remaining)
            return
        }

        attempt = nextAttempt
        preparationGeneration += 1
        let generation = preparationGeneration
        planningTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            defer { if generation == self.preparationGeneration { self.planningTask = nil } }
            var resolved: AutoMixIncomingSource?
            do {
                let incomingSource = try await self.resolve(incoming)
                resolved = incomingSource
                try Task.checkCancellation()
                guard generation == self.preparationGeneration else {
                    self.discard(incomingSource)
                    return
                }
                if Self.isSpatial(quality: incomingSource.servedQuality,
                                  title: incomingSource.externalQualityTitle) {
                    PlaybackDiagnostics.note("automix skip \(outgoing.id)->\(incoming.id) reason=atmos-incoming "
                        + "quality=\(incomingSource.servedQuality ?? "?")")
                    self.discard(incomingSource)
                    return
                }

                let outcome = await self.analysis(
                    configuration: configuration, attempt: nextAttempt,
                    outgoing: outgoing, outgoingSource: outgoingSource,
                    outgoingSourceIsLocal: outgoingSourceIsLocal, outgoingDuration: outgoingDuration,
                    outgoingProgress: outgoingProgress,
                    incoming: incoming, incomingSource: incomingSource)
                try Task.checkCancellation()

                let plannerConfiguration = outcome.forcesShortFade
                    ? Self.configuration(configuration, fallbackBehavior: .shortCrossfade)
                    : configuration
                guard generation == self.preparationGeneration,
                      let plan = AutoMixTransitionPlanner.makePlan(
                          configuration: plannerConfiguration,
                          outgoingDuration: outgoingDuration,
                          incomingDuration: Self.duration(of: incoming, source: incomingSource),
                          analysis: outcome.analysis) else {
                    PlaybackDiagnostics.note("automix no-plan \(outgoing.id)->\(incoming.id) "
                        + "reason=\(outcome.fallbackReason ?? "planner-nil")")
                    self.discard(incomingSource)
                    return
                }
                PlaybackDiagnostics.note(Self.planLog(
                    outgoing: outgoing, incoming: incoming, plan: plan,
                    analysis: outcome.analysis, fallbackReason: outcome.fallbackReason))
                self.plannedTransition = PlannedTransition(
                    attempt: nextAttempt,
                    context: PreparedAutoMixContext(outgoingTrackID: outgoing.id, incoming: incoming,
                                                    source: incomingSource),
                    plan: plan,
                    outgoingDuration: outgoingDuration)
                self.prepareDeckIfNeeded()
            } catch {
                if let resolved { self.discard(resolved) }
                if !(error is CancellationError), generation == self.preparationGeneration {
                    PlaybackDiagnostics.note("automix prepare \(incoming.id) failed: \(PlaybackFailure.describe(error))")
                    // Leave `attempt` set: the same pair is not retried every tick.
                }
            }
        }
    }

    private func prepareDeckIfNeeded() {
        guard deckPreparationTask == nil, preparedContext == nil, !engine.hasPreparedAutoMix,
              !transitionHasBegun, let plannedTransition, plannedTransition.attempt == attempt else { return }
        let transitionLeadTime = max(
            plannedTransition.outgoingDuration - plannedTransition.plan.outgoingStartTime + 12,
            latestPreloadLeadTime)
        guard latestRemainingTime <= transitionLeadTime else { return }

        self.plannedTransition = nil
        preparedContext = plannedTransition.context
        let generation = preparationGeneration
        let incoming = plannedTransition.context.source
        deckPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if generation == self.preparationGeneration { self.deckPreparationTask = nil } }
            let writer = incoming.streamCache
            await self.engine.prepareAutoMix(
                incoming.source,
                identifier: plannedTransition.context.incoming.id,
                plan: plannedTransition.plan,
                httpDataSink: writer.map { writer in { chunk in writer.receive(chunk) } },
                cachedChunkReader: writer.map { writer in
                    { offset, maxLength in writer.readCached(from: offset, maxLength: maxLength) }
                },
                sampleSink: incoming.spectrumChannel?.sink)
            if Task.isCancelled { return }
            guard generation == self.preparationGeneration else { return }
            if !self.engine.hasPreparedAutoMix, !self.transitionHasBegun {
                self.preparedContext = nil
                self.discard(incoming)
            }
        }
    }

    /// Drops a preparation that has not started its hand-over.
    func cancelPreparation() {
        guard !transitionHasBegun, attempt != nil || preparedContext != nil || plannedTransition != nil else { return }
        cancel()
    }

    /// Drops any preparation. A hand-over that already gave playback to the
    /// incoming song keeps it (the engine retains that deck); the player has
    /// adopted the song's resources by then, so nothing is released here.
    func cancel() {
        preparationGeneration += 1
        planningTask?.cancel()
        planningTask = nil
        deckPreparationTask?.cancel()
        deckPreparationTask = nil
        if let context = preparedContext ?? plannedTransition?.context, !hasHandedOff {
            discard(context.source)
        }
        attempt = nil
        plannedTransition = nil
        preparedContext = nil
        transitionHasBegun = false
        hasHandedOff = false
        latestRemainingTime = .infinity
        latestPreloadLeadTime = 0
        engine.cancelAutoMix()
    }

    // MARK: - Skip rules (album-sequential / spatial)

    private static func playerSnapshot(forOutgoingID outgoingID: Int) -> PlayerSnapshot? {
        let player = PlayerService.shared
        guard player.currentTrack?.id == outgoingID else { return nil }
        return PlayerSnapshot(
            isBuffering: player.isBuffering,
            servedQuality: player.servedQuality,
            externalQualityTitle: player.externalQualityTitle,
            source: player.source,
            shuffleEnabled: player.shuffleEnabled,
            cacheProgress: player.currentTrackCacheProgress)
    }

    /// The 全景声 tier is this app's Atmos-equivalent marker; third-party
    /// sources may only name it in their quality title.
    private static func isSpatial(quality: String?, title: String?) -> Bool {
        if quality == AudioQuality.sky.rawValue { return true }
        guard let title else { return false }
        let lowered = title.lowercased()
        return title.contains("全景声") || lowered.contains("atmos") || lowered.contains("dolby")
    }

    private static func skipReason(outgoing: Track, incoming: Track,
                                   snapshot: PlayerSnapshot?) -> String? {
        guard let snapshot else { return nil }
        if isSpatial(quality: snapshot.servedQuality, title: snapshot.externalQualityTitle) {
            return "atmos-outgoing"
        }
        guard !snapshot.shuffleEnabled else { return nil }
        if case .album = snapshot.source { return "album-sequential" }
        // The same album's next track in order, whatever list it was queued
        // from: that seam is the album's own (often gapless), not AutoMix's.
        if outgoing.album.id != 0, outgoing.album.id == incoming.album.id,
           outgoing.trackNo > 0, incoming.trackNo == outgoing.trackNo + 1,
           outgoing.disc == incoming.disc {
            return "album-sequential"
        }
        return nil
    }

    private func logSkipOnce(reason: String, attempt: Attempt) {
        let key = "\(attempt.outgoingTrackID)->\(attempt.incomingTrackID):\(reason)"
        guard lastSkipLogKey != key else { return }
        lastSkipLogKey = key
        PlaybackDiagnostics.note("automix skip \(attempt.outgoingTrackID)->\(attempt.incomingTrackID) reason=\(reason)")
    }

    private func logYieldOnce(attempt: Attempt, remaining: TimeInterval) {
        let key = "\(attempt.outgoingTrackID)->\(attempt.incomingTrackID)"
        guard lastYieldLogKey != key else { return }
        lastYieldLogKey = key
        PlaybackDiagnostics.note("automix yield \(attempt.outgoingTrackID)->\(attempt.incomingTrackID) "
            + "reason=buffering remaining=\(Int(remaining))")
    }

    // MARK: - Analysis (tail 60 s + head 60 s, local files only)

    private func analysis(configuration: AutoMixConfiguration, attempt: Attempt,
                          outgoing: Track, outgoingSource: PlaybackSource,
                          outgoingSourceIsLocal: Bool, outgoingDuration: TimeInterval,
                          outgoingProgress: TimeInterval,
                          incoming: Track, incomingSource: AutoMixIncomingSource) async -> AnalysisOutcome {
        guard configuration.mode == .smart else {
            return AnalysisOutcome(fallbackReason: "fixed-mode")
        }
        // `analyzesStreamingTracks` no longer gates analysis outright:
        // analysis only ever reads files already on disk, so an online
        // song with a cache/prefetch copy (or a persisted analysis) is
        // analyzable either way. The setting now controls effort: on
        // waits briefly for a copy still landing, off uses only what
        // is already here. See the acquisition loop below.
        if let failure = analysisFailures[attempt],
           Date().timeIntervalSince(failure.at) < Tuning.failureCooldown {
            PlaybackDiagnostics.note("automix analysis \(attempt.outgoingTrackID)->\(attempt.incomingTrackID) "
                + "skipped reason=cooldown previous=\(failure.reason)")
            return AnalysisOutcome(fallbackReason: "cooldown:\(failure.reason)",
                                   forcesShortFade: failure.forcesShortFade)
        }

        let incomingDuration = Self.duration(of: incoming, source: incomingSource)
        let snapshot = Self.playerSnapshot(forOutgoingID: outgoing.id)
        let outgoingQuality = snapshot?.servedQuality
        let incomingQuality = incomingSource.servedQuality

        // A persisted pair needs no file at all, so it also survives the
        // song having been evicted from the audio cache since.
        if let pair = AutoMixAnalysisDiskCache.pair(
            outgoingID: outgoing.id, outgoingQuality: outgoingQuality, outgoingDuration: outgoingDuration,
            incomingID: incoming.id, incomingQuality: incomingQuality, incomingDuration: incomingDuration) {
            PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) source=disk-cache")
            return AnalysisOutcome(
                analysis: await withVocalIntervals(
                    pair, outgoing: outgoing, incoming: incoming))
        }

        // Yield while playback is starved: analysis is CPU work, and the
        // standby deck's stream is still to come. Bounded by the time the
        // seam can still be planned in; past that, fall back unanalyzed.
        if await waitForPlaybackHeadroom(outgoingID: outgoing.id,
                                         outgoingDuration: outgoingDuration,
                                         outgoingProgress: outgoingProgress) == false {
            PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) "
                + "skipped reason=buffering-yield")
            return AnalysisOutcome(fallbackReason: "buffering-yield")
        }

        // Acquire an on-disk copy of each side. With streaming analysis
        // on, a copy that is still landing (queue prefetch, or the
        // playing song's own stream cache completing) is waited for,
        // bounded by the same seam deadline as the buffering yield;
        // with it off, only copies already on disk count. Either way
        // nothing is downloaded for analysis.
        var leases: [UUID] = []
        defer { for lease in leases { Task { try? await AudioCache.shared.release(lease) } } }
        let acquisitionStartedAt = Date()
        var acquired: (outgoing: LocalAnalysisFile, incoming: LocalAnalysisFile)?
        while acquired == nil {
            var attemptLeases: [UUID] = []
            let outgoingFile = await Self.localAnalysisFile(
                trackID: outgoing.id, source: outgoingSource,
                nominalQuality: outgoingQuality, leases: &attemptLeases)
            let incomingFile = outgoingFile == nil ? nil
                : await Self.localAnalysisFile(
                    trackID: incoming.id, source: incomingSource.source,
                    nominalQuality: incomingQuality, leases: &attemptLeases)
            if let outgoingFile, let incomingFile {
                leases = attemptLeases
                acquired = (outgoingFile, incomingFile)
                break
            }
            for lease in attemptLeases {
                Task { try? await AudioCache.shared.release(lease) }
            }
            // An encrypted stream has no analyzable copy by construction;
            // that degrades to the short fade, once, under the cooldown,
            // and waiting would not change it.
            if ContentDecryption.isEncrypted(outgoingSource.url)
                || ContentDecryption.isEncrypted(incomingSource.source.url) {
                PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) "
                    + "skipped reason=encrypted-source")
                return recordFailure(attempt: attempt, reason: "encrypted-source",
                                     forcesShortFade: true)
            }
            let remaining = outgoingDuration - outgoingProgress
                - Date().timeIntervalSince(acquisitionStartedAt)
            guard configuration.analyzesStreamingTracks,
                  remaining > Tuning.yieldDeadlineRemaining + 5,
                  !Task.isCancelled else {
                PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) "
                    + "skipped reason=no-local-file outLocal=\(outgoingSourceIsLocal) "
                    + "inLocal=\(incomingSource.isLocal) "
                    + "streamingAnalysis=\(configuration.analyzesStreamingTracks ? "on" : "cache-only")")
                return AnalysisOutcome(fallbackReason: "no-local-file")
            }
            if Date().timeIntervalSince(acquisitionStartedAt) < 2 {
                PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) "
                    + "waiting reason=copy-landing remaining=\(Int(remaining))")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard let (outgoingFile, incomingFile) = acquired else {
            return AnalysisOutcome(fallbackReason: "no-local-file")
        }

        // The file actually analyzed may be a different tier than the one
        // being served (a prefetched copy), so the persisted key follows it.
        if let pair = AutoMixAnalysisDiskCache.pair(
            outgoingID: outgoing.id, outgoingQuality: outgoingFile.quality, outgoingDuration: outgoingDuration,
            incomingID: incoming.id, incomingQuality: incomingFile.quality, incomingDuration: incomingDuration) {
            PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) source=disk-cache "
                + "out=\(outgoingFile.origin) in=\(incomingFile.origin)")
            return AnalysisOutcome(
                analysis: await withVocalIntervals(
                    pair, outgoing: outgoing, incoming: incoming))
        }

        do {
            let outgoingAnalysis: AutoMixTrackAnalysis
            if let cached = AutoMixAnalysisDiskCache.load(
                trackID: outgoing.id, quality: outgoingFile.quality,
                region: .tail, duration: outgoingDuration) {
                outgoingAnalysis = cached
            } else {
                outgoingAnalysis = try await analyzeTail(
                    file: outgoingFile, trackID: outgoing.id, duration: outgoingDuration)
                AutoMixAnalysisDiskCache.store(
                    outgoingAnalysis, trackID: outgoing.id, quality: outgoingFile.quality,
                    region: .tail, duration: outgoingDuration)
            }
            try Task.checkCancellation()
            let incomingAnalysis: AutoMixTrackAnalysis
            if let cached = AutoMixAnalysisDiskCache.load(
                trackID: incoming.id, quality: incomingFile.quality,
                region: .head, duration: incomingDuration) {
                incomingAnalysis = cached
            } else {
                incomingAnalysis = try await analyzeHead(
                    file: incomingFile, trackID: incoming.id, duration: incomingDuration)
                AutoMixAnalysisDiskCache.store(
                    incomingAnalysis, trackID: incoming.id, quality: incomingFile.quality,
                    region: .head, duration: incomingDuration)
            }
            PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) "
                + "regions=tail\(Int(Tuning.regionDuration))+head\(Int(Tuning.regionDuration)) "
                + "out=\(outgoingFile.origin)/\(outgoingFile.quality ?? "?") "
                + "in=\(incomingFile.origin)/\(incomingFile.quality ?? "?")")
            return AnalysisOutcome(
                analysis: await withVocalIntervals(
                    AutoMixPairAnalysis(
                        outgoing: outgoingAnalysis,
                        incoming: incomingAnalysis),
                    outgoing: outgoing, incoming: incoming))
        } catch {
            if error is CancellationError {
                return AnalysisOutcome(fallbackReason: "cancelled")
            }
            // A local file that will not decode is treated like an encrypted
            // source: one short fade, then the cooldown above. No retries.
            PlaybackDiagnostics.note("automix analysis \(outgoing.id)->\(incoming.id) "
                + "failed: \(PlaybackFailure.describe(error))")
            return recordFailure(attempt: attempt, reason: "analysis-failed", forcesShortFade: true)
        }
    }

    private func recordFailure(attempt: Attempt, reason: String,
                               forcesShortFade: Bool) -> AnalysisOutcome {
        analysisFailures[attempt] = AnalysisFailure(at: Date(), reason: reason,
                                                    forcesShortFade: forcesShortFade)
        if analysisFailures.count > 32 {
            let cutoff = Date().addingTimeInterval(-Tuning.failureCooldown)
            analysisFailures = analysisFailures.filter { $0.value.at > cutoff }
        }
        PlaybackDiagnostics.note("automix analysis \(attempt.outgoingTrackID)->\(attempt.incomingTrackID) "
            + "fallback=short-fade reason=\(reason)")
        return AnalysisOutcome(fallbackReason: reason, forcesShortFade: forcesShortFade)
    }

    /// Waits, briefly, for the playing song to stop starving. Mirrors the
    /// fix18 prefetch gate from public state only: buffering, or a stream
    /// cache under 80% with less than 45 s of lead over the playhead.
    /// Returns false when the seam is too close to keep waiting.
    private func waitForPlaybackHeadroom(outgoingID: Int, outgoingDuration: TimeInterval,
                                         outgoingProgress: TimeInterval) async -> Bool {
        let startedAt = Date()
        while true {
            if Task.isCancelled { return false }
            guard let snapshot = Self.playerSnapshot(forOutgoingID: outgoingID) else { return true }
            let starved: Bool
            if snapshot.isBuffering {
                starved = true
            } else if let progress = snapshot.cacheProgress, progress > 0, progress < 0.8 {
                starved = progress * outgoingDuration - outgoingProgress < 45
            } else {
                starved = false
            }
            if !starved { return true }
            let remaining = outgoingDuration - outgoingProgress
                - Date().timeIntervalSince(startedAt)
            if remaining <= Tuning.yieldDeadlineRemaining { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// A file analysis may read without any download: the source itself when
    /// local, else a completed audio-cache copy (which is where the queue
    /// prefetcher stores its downloads), leased for the duration.
    private struct LocalAnalysisFile {
        let url: URL
        let quality: String?
        let origin: String
    }

    private static func localAnalysisFile(trackID: Int, source: PlaybackSource,
                                          nominalQuality: String?,
                                          leases: inout [UUID]) async -> LocalAnalysisFile? {
        if source.url.isFileURL, FileManager.default.fileExists(atPath: source.url.path) {
            return LocalAnalysisFile(url: source.url, quality: nominalQuality, origin: "local")
        }
        guard let entry = try? await AudioCache.shared.bestEntry(for: trackID),
              FileManager.default.fileExists(atPath: entry.fileURL.path) else {
            return nil
        }
        leases.append(await AudioCache.shared.retain(entry))
        return LocalAnalysisFile(
            url: entry.fileURL,
            quality: entry.metadata.servedQuality ?? entry.metadata.requestedQuality,
            origin: "cache/prefetch")
    }

    /// Head/tail 60 s through the analysis layer's region parameter. The
    /// file is local, so the analyzer's staged-source download path (which
    /// fetches a whole remote track) never runs.
    private func analyzeHead(file: LocalAnalysisFile, trackID: Int,
                             duration: TimeInterval) async throws -> AutoMixTrackAnalysis {
        try await analyzer.analyze(
            AutoMixAnalysisRequest(
                songID: trackID,
                source: PlaybackSource(url: file.url, format: file.url.pathExtension),
                duration: duration,
                isDownloaded: true),
            region: .head60)
    }

    private func analyzeTail(file: LocalAnalysisFile, trackID: Int,
                             duration: TimeInterval) async throws -> AutoMixTrackAnalysis {
        try await analyzer.analyze(
            AutoMixAnalysisRequest(
                songID: trackID,
                source: PlaybackSource(url: file.url, format: file.url.pathExtension),
                duration: duration,
                isDownloaded: true),
            region: .tail60)
    }

    // MARK: - Logging

    private static func planLog(outgoing: Track, incoming: Track, plan: AutoMixTransitionPlan,
                                analysis: AutoMixPairAnalysis?, fallbackReason: String?) -> String {
        let bpm = analysis.map {
            String(format: "%.1f->%.1f", $0.outgoing.bpm, $0.incoming.bpm)
        } ?? "n/a"
        let key = analysis.map {
            "\($0.outgoing.musicalKey.camelotCode ?? "?")->\($0.incoming.musicalKey.camelotCode ?? "?")"
        } ?? "n/a"
        let confidence = plan.confidence.map { String(format: "%.2f", $0) } ?? "n/a"
        return "automix plan \(outgoing.id)->\(incoming.id) \(plan.kind.rawValue) "
            + "style=\(plan.style.rawValue)/\(plan.styleReason) eq=\(plan.eqProfile.rawValue) "
            + "out=\(Int(plan.outgoingStartTime)) in=\(Int(plan.incomingStartTime)) "
            + "len=\(String(format: "%.1f", plan.duration)) bpm=\(bpm) key=\(key) "
            + "conf=\(confidence) "
            + "gainDB=\(String(format: "%+.1f/%+.1f", plan.outgoingGainDecibels, plan.incomingGainDecibels)) "
            + "limiterDB=\(String(format: "%+.1f", plan.limiterDecibels)) "
            + "fallback=\(fallbackReason ?? "none")"
    }

    private static func configuration(_ configuration: AutoMixConfiguration,
                                      fallbackBehavior: AutoMixFallbackBehavior) -> AutoMixConfiguration {
        AutoMixConfiguration(
            mode: configuration.mode,
            transitionBars: configuration.transitionBars,
            tailCutBars: configuration.tailCutBars,
            fixedDuration: configuration.fixedDuration,
            preloadLeadTime: configuration.preloadLeadTime,
            fadeCurve: configuration.fadeCurve,
            tempoMatchingEnabled: configuration.tempoMatchingEnabled,
            maximumTempoAdjustmentPercent: configuration.maximumTempoAdjustmentPercent,
            skipsQuietOpening: configuration.skipsQuietOpening,
            minimumAnalysisConfidence: configuration.minimumAnalysisConfidence,
            analyzesStreamingTracks: configuration.analyzesStreamingTracks,
            fallbackBehavior: fallbackBehavior)
    }

    private func bindEngine() {
        engine.onAutoMixTransitionBegan = { [weak self] identifier, plan in
            guard let self, let context = self.preparedContext, context.incoming.id == identifier else { return }
            self.transitionHasBegun = true
            PlaybackDiagnostics.note("automix begin \(context.outgoingTrackID)->\(identifier) "
                + "\(plan.kind.rawValue) len=\(String(format: "%.1f", plan.duration))")
            self.onTransitionBegan?(context, plan)
        }
        engine.onAutoMixTransitionProgress = { [weak self] progress in
            guard let self, self.transitionHasBegun else { return }
            self.onTransitionProgress?(min(max(progress, 0), 1))
        }
        engine.onAutoMixPlaybackHandoff = { [weak self] identifier in
            guard let self, let context = self.preparedContext, self.transitionHasBegun,
                  context.incoming.id == identifier else { return }
            // The player adopts the song and its resources here; preparation
            // stays blocked until the outgoing fade has finished.
            self.hasHandedOff = true
            self.onPlaybackHandoff?(context)
        }
        engine.onAutoMixTransitionCompleted = { [weak self] identifier in
            guard let self, let context = self.preparedContext, context.incoming.id == identifier else { return }
            self.planningTask = nil
            self.deckPreparationTask = nil
            self.attempt = nil
            self.plannedTransition = nil
            self.preparedContext = nil
            self.transitionHasBegun = false
            self.hasHandedOff = false
            self.latestRemainingTime = .infinity
            self.latestPreloadLeadTime = 0
            self.onTransitionCompleted?(context)
        }
        engine.onAutoMixPreparationFailed = { [weak self] identifier, error in
            guard let self, let context = self.preparedContext, context.incoming.id == identifier else { return }
            PlaybackDiagnostics.note("automix preload \(identifier) failed: \(PlaybackFailure.describe(error))")
            self.preparedContext = nil
            self.transitionHasBegun = false
            self.discard(context.source)
            // `attempt` stays: the song plays normally when this one ends.
        }
    }

    private static func duration(of track: Track, source: AutoMixIncomingSource) -> TimeInterval {
        if let ms = source.durationMS, ms > 0 { return TimeInterval(ms) / 1000 }
        return track.duration
    }
}

// MARK: - Persisted analysis cache

/// Region analyses on disk, keyed by track + quality tier + region +
/// duration, so a restart reuses them instead of re-running BeatNet.
/// Bounded by entry count and total bytes; least-recently-used entries are
/// evicted on store. Frame arrays ride as raw little-endian `Data` inside a
/// binary plist, keeping an entry near 90 KB.
private enum AutoMixAnalysisDiskCache {
    enum Region: String {
        case tail
        case head
    }

    private static let version = 3
    private static let maximumEntries = 200
    private static let maximumBytes: Int64 = 32 * 1_000_000

    private struct Snapshot: Codable {
        let version: Int
        let trackID: Int
        let quality: String
        let region: String
        let durationSeconds: Int
        let bpm: Double
        let confidence: Double
        let beats: Data
        let downbeats: Data
        let regionStart: Double
        let normalizedEnergy: Data
        let loudnessDecibels: Data
        let lowFrequencyRatios: Data
        let midFrequencyRatios: Data
        let highFrequencyRatios: Data
        let spectralNovelty: Data
        let modelBeatActivations: Data
        let modelDownbeatActivations: Data
        let featureMaximum: Float
        let featureMean: Float
        let featureNonzeroCount: Int
        let featureFiniteCount: Int
        let featureValueCount: Int
        let finalAllZeroSegmentCount: Int
        let analyzedSegmentCount: Int
        let keyPitchClass: Int
        let keyIsMinor: Bool
        let keyConfidence: Double
        let chromaProfile: Data
        let vocalActivity: Data
        let phraseAnchorBeatIndex: Int
        let analyzedRegion: String
        let analyzedDuration: Double
        let kWeightedMeanSquare: Data
        let truePeakDecibels: Double
    }

    private static var directory: URL {
        CodaPaths.networkCache.appendingPathComponent("automix-analysis", isDirectory: true)
    }

    static func pair(outgoingID: Int, outgoingQuality: String?, outgoingDuration: TimeInterval,
                     incomingID: Int, incomingQuality: String?,
                     incomingDuration: TimeInterval) -> AutoMixPairAnalysis? {
        guard let outgoing = load(trackID: outgoingID, quality: outgoingQuality,
                                  region: .tail, duration: outgoingDuration),
              let incoming = load(trackID: incomingID, quality: incomingQuality,
                                  region: .head, duration: incomingDuration) else {
            return nil
        }
        return AutoMixPairAnalysis(outgoing: outgoing, incoming: incoming)
    }

    static func load(trackID: Int, quality: String?, region: Region,
                     duration: TimeInterval) -> AutoMixTrackAnalysis? {
        let url = fileURL(trackID: trackID, quality: quality, region: region, duration: duration)
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data),
              snapshot.version == version,
              snapshot.trackID == trackID,
              snapshot.region == region.rawValue,
              snapshot.durationSeconds == Int(duration.rounded()),
              snapshot.bpm.isFinite, snapshot.bpm > 0,
              !snapshot.normalizedEnergy.isEmpty,
              snapshot.normalizedEnergy.count == snapshot.loudnessDecibels.count else {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            return nil
        }
        // Touch for LRU.
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path)
        var analysis = AutoMixTrackAnalysis(
            bpm: snapshot.bpm,
            confidence: snapshot.confidence,
            beats: doubles(from: snapshot.beats),
            downbeats: doubles(from: snapshot.downbeats),
            regionStart: snapshot.regionStart,
            normalizedEnergy: floats(from: snapshot.normalizedEnergy),
            loudnessDecibels: floats(from: snapshot.loudnessDecibels),
            lowFrequencyRatios: floats(from: snapshot.lowFrequencyRatios),
            midFrequencyRatios: floats(from: snapshot.midFrequencyRatios),
            highFrequencyRatios: floats(from: snapshot.highFrequencyRatios),
            spectralNovelty: floats(from: snapshot.spectralNovelty),
            modelBeatActivations: floats(from: snapshot.modelBeatActivations),
            modelDownbeatActivations: floats(from: snapshot.modelDownbeatActivations),
            featureStatistics: BeatNetFeatureStatistics(
                maximum: snapshot.featureMaximum,
                mean: snapshot.featureMean,
                nonzeroValueCount: snapshot.featureNonzeroCount,
                finiteValueCount: snapshot.featureFiniteCount,
                valueCount: snapshot.featureValueCount),
            finalAllZeroSegmentCount: snapshot.finalAllZeroSegmentCount,
            analyzedSegmentCount: snapshot.analyzedSegmentCount)
        analysis.musicalKey = AutoMixMusicalKey(
            pitchClass: snapshot.keyPitchClass, isMinor: snapshot.keyIsMinor,
            confidence: snapshot.keyConfidence)
        analysis.chromaProfile = floats(from: snapshot.chromaProfile)
        analysis.vocalActivity = floats(from: snapshot.vocalActivity)
        analysis.phraseAnchorBeatIndex = snapshot.phraseAnchorBeatIndex
        switch snapshot.analyzedRegion {
        case "fullTrack": analysis.analyzedRegion = .fullTrack
        case "head60": analysis.analyzedRegion = .head60
        case "tail60": analysis.analyzedRegion = .tail60
        default: analysis.analyzedRegion = region == .tail ? .tail60 : .head60
        }
        analysis.analyzedDuration = snapshot.analyzedDuration
        analysis.kWeightedMeanSquare = floats(from: snapshot.kWeightedMeanSquare)
        analysis.truePeakDecibels = snapshot.truePeakDecibels
        return analysis
    }

    static func store(_ analysis: AutoMixTrackAnalysis, trackID: Int, quality: String?,
                      region: Region, duration: TimeInterval) {
        let snapshot = Snapshot(
            version: version,
            trackID: trackID,
            quality: normalizedQuality(quality),
            region: region.rawValue,
            durationSeconds: Int(duration.rounded()),
            bpm: analysis.bpm,
            confidence: analysis.confidence,
            beats: data(from: analysis.beats),
            downbeats: data(from: analysis.downbeats),
            regionStart: analysis.regionStart,
            normalizedEnergy: data(from: analysis.normalizedEnergy),
            loudnessDecibels: data(from: analysis.loudnessDecibels),
            lowFrequencyRatios: data(from: analysis.lowFrequencyRatios),
            midFrequencyRatios: data(from: analysis.midFrequencyRatios),
            highFrequencyRatios: data(from: analysis.highFrequencyRatios),
            spectralNovelty: data(from: analysis.spectralNovelty),
            modelBeatActivations: data(from: analysis.modelBeatActivations),
            modelDownbeatActivations: data(from: analysis.modelDownbeatActivations),
            featureMaximum: analysis.featureStatistics.maximum,
            featureMean: analysis.featureStatistics.mean,
            featureNonzeroCount: analysis.featureStatistics.nonzeroValueCount,
            featureFiniteCount: analysis.featureStatistics.finiteValueCount,
            featureValueCount: analysis.featureStatistics.valueCount,
            finalAllZeroSegmentCount: analysis.finalAllZeroSegmentCount,
            analyzedSegmentCount: analysis.analyzedSegmentCount,
            keyPitchClass: analysis.musicalKey.pitchClass,
            keyIsMinor: analysis.musicalKey.isMinor,
            keyConfidence: analysis.musicalKey.confidence,
            chromaProfile: data(from: analysis.chromaProfile),
            vocalActivity: data(from: analysis.vocalActivity),
            phraseAnchorBeatIndex: analysis.phraseAnchorBeatIndex,
            analyzedRegion: Self.regionName(analysis.analyzedRegion),
            analyzedDuration: analysis.analyzedDuration,
            kWeightedMeanSquare: data(from: analysis.kWeightedMeanSquare),
            truePeakDecibels: analysis.truePeakDecibels)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(snapshot) else { return }
        let url = fileURL(trackID: trackID, quality: quality, region: region, duration: duration)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            PlaybackDiagnostics.note("automix analysis cache store \(trackID) failed: \(error.localizedDescription)")
            return
        }
        prune()
    }

    private static func prune() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys) else { return }
        var entries: [(url: URL, bytes: Int64, modified: Date)] = files.compactMap { url in
            guard url.pathExtension == "plist",
                  let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, Int64(values.fileSize ?? 0),
                    values.contentModificationDate ?? .distantPast)
        }
        var totalBytes = entries.reduce(Int64(0)) { $0 + $1.bytes }
        entries.sort { $0.modified < $1.modified }
        while entries.count > maximumEntries || totalBytes > maximumBytes,
              let oldest = entries.first {
            entries.removeFirst()
            totalBytes -= oldest.bytes
            try? FileManager.default.removeItem(at: oldest.url)
        }
    }

    private static func normalizedQuality(_ quality: String?) -> String {
        let cleaned = (quality ?? "").lowercased().filter {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
        }
        return cleaned.isEmpty ? "unknown" : cleaned
    }

    private static func fileURL(trackID: Int, quality: String?, region: Region,
                                duration: TimeInterval) -> URL {
        directory.appendingPathComponent(
            "\(trackID)-\(region.rawValue)-\(normalizedQuality(quality))-\(Int(duration.rounded())).plist")
    }

    private static func data(from values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for value in values {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func data(from values: [Double]) -> Data {
        var data = Data(capacity: values.count * 8)
        for value in values {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func regionName(_ region: AutoMixAnalysisRegion) -> String {
        switch region {
        case .fullTrack: return "fullTrack"
        case .head60: return "head60"
        case .tail60: return "tail60"
        }
    }

    private static func floats(from data: Data) -> [Float] {
        let count = data.count / 4
        var values: [Float] = []
        values.reserveCapacity(count)
        data.withUnsafeBytes { buffer in
            for index in 0..<count {
                let b0 = UInt32(buffer[index * 4])
                let b1 = UInt32(buffer[index * 4 + 1]) << 8
                let b2 = UInt32(buffer[index * 4 + 2]) << 16
                let b3 = UInt32(buffer[index * 4 + 3]) << 24
                let bits: UInt32 = b0 | b1 | b2 | b3
                values.append(Float(bitPattern: bits))
            }
        }
        return values
    }

    private static func doubles(from data: Data) -> [Double] {
        let count = data.count / 8
        var values: [Double] = []
        values.reserveCapacity(count)
        data.withUnsafeBytes { buffer in
            for index in 0..<count {
                var bits: UInt64 = 0
                for byte in 0..<8 {
                    bits |= UInt64(buffer[index * 8 + byte]) << (8 * byte)
                }
                values.append(Double(bitPattern: bits))
            }
        }
        return values
    }
}
