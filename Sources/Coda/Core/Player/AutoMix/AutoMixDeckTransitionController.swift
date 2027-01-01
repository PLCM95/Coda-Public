// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation
import Foundation

enum AutoMixPreparationError: LocalizedError {
    case itemFailed(Error?)

    var errorDescription: String? {
        switch self {
        case .itemFailed(let error):
            error?.localizedDescription
                ?? String(localized: "下一首歌曲预载失败。")
        }
    }
}

@MainActor
final class AutoMixDeckTransitionController {
    var onTransitionBegan:
        ((Int, AutoMixTransitionPlan) -> Void)?
    var onTransitionProgress: ((Double) -> Void)?
    var onPlaybackHandoff: ((Int) -> Void)?
    var onTransitionCompleted: ((Int) -> Void)?
    var onPreparationFailed:
        ((Int, Error) -> Void)?
    var onActiveDeckChanged: (() -> Void)?

    let decks: [AudioPlaybackDeck]
    private(set) var activeDeckIndex = 0

    private struct PreparedTransition {
        let identifier: Int
        let deckIndex: Int
        let itemID: UUID
        let plan: AutoMixTransitionPlan
    }

    /// The same song's replacement source, loaded muted and paused on the
    /// standby deck at a future position of the playing deck. Unlike a
    /// `PreparedTransition` it carries no AutoMix plan: the player polls
    /// for alignment with the live deck and commits explicitly, so a
    /// quality/source switch can hand over without stopping the old deck.
    /// The token ties every later call to this one preparation; a stale
    /// token (seek, track change, a newer preparation) matches nothing.
    struct PreparedReplacement {
        let token: UUID
        let identifier: Int
        let deckIndex: Int
        let itemID: UUID
        let targetTime: TimeInterval
    }

    /// Why a replacement preparation produced nothing. The reason is a
    /// log-ready token string (standby occupancy, supersession, or the
    /// standby deck's load snapshot), never a URL: a bare nil here used
    /// to be indistinguishable between "standby was busy", "the load
    /// timed out at its seek" and "the stream errored", and the deck
    /// was cleared before anyone could read its error.
    enum ReplacementPreparation {
        case prepared(PreparedReplacement)
        case failed(reason: String)
    }

    /// A committed replacement's short crossfade, still running. The
    /// incoming deck already owns playback (`activeDeckIndex` flipped at
    /// commit); the outgoing deck only lives until the fade ends.
    private final class ActiveReplacementFade {
        let token: UUID
        let outgoingDeckIndex: Int
        let incomingDeckIndex: Int
        let onCompleted: (@MainActor () -> Void)?

        init(token: UUID, outgoingDeckIndex: Int, incomingDeckIndex: Int,
             onCompleted: (@MainActor () -> Void)?) {
            self.token = token
            self.outgoingDeckIndex = outgoingDeckIndex
            self.incomingDeckIndex = incomingDeckIndex
            self.onCompleted = onCompleted
        }
    }

    private final class ActiveTransition {
        let identifier: Int
        let outgoingDeckIndex: Int
        let incomingDeckIndex: Int
        let plan: AutoMixTransitionPlan
        let outgoingStartPosition:
            TimeInterval
        let incomingStartPosition:
            TimeInterval
        var hasHandedOff = false
        var lastProgress = 0.0
        var lastPublishedProgress = 0.0

        init(
            identifier: Int,
            outgoingDeckIndex: Int,
            incomingDeckIndex: Int,
            plan: AutoMixTransitionPlan,
            outgoingStartPosition:
                TimeInterval,
            incomingStartPosition:
                TimeInterval
        ) {
            self.identifier = identifier
            self.outgoingDeckIndex =
                outgoingDeckIndex
            self.incomingDeckIndex =
                incomingDeckIndex
            self.plan = plan
            self.outgoingStartPosition =
                outgoingStartPosition
            self.incomingStartPosition =
                incomingStartPosition
        }
    }

    private var preparationGeneration = 0
    private var baseVolume: Float = 1
    private var volumeRampTask: Task<Void, Never>?
    private var deckGains: [Float] = [1, 0]
    private var preparedTransition:
        PreparedTransition?
    private var activeTransition:
        ActiveTransition?
    private var preparedReplacement:
        PreparedReplacement?
    /// A replacement load is in flight on the standby deck.
    /// `preparedReplacement` is only set once that load succeeds, so
    /// without this flag an AutoMix `prepare` landing during the load
    /// would see a free standby deck, clear it, and the replacement
    /// would come back superseded for no visible reason.
    private var replacementPreparing = false
    /// The standby replacement item failed after loading; the player
    /// polls this through `replacementIsReady` and abandons the switch,
    /// leaving the playing deck untouched.
    private var replacementFailed = false
    /// The latest buffer-health signal from the prepared replacement
    /// deck, stamped with a sequence number so the player can tell a
    /// fresh report from the one it already acted on. The render
    /// processor only reports while a deck is actually rendering, so
    /// these arrive during the muted buffer proof (see
    /// `beginReplacementBufferProof`), never while the standby deck
    /// sits paused: a paused deck's item being ready says nothing
    /// about how much audio is buffered ahead of its position.
    private var latestReplacementBufferSignal:
        (sequence: Int, signal: ReplacementBufferSignal)?
    private var replacementBufferSignalSequence = 0

    /// What the prepared replacement's render processor last reported
    /// about its decoded ring buffer. `lowWater`/`recovered` carry the
    /// buffered seconds ahead of the playhead at report time.
    enum ReplacementBufferSignal: Equatable {
        case lowWater(bufferedSeconds: Double)
        case recovered(bufferedSeconds: Double)
        case rebufferBegan
        case rebufferEnded
    }
    private var activeReplacementFade:
        ActiveReplacementFade?
    private var replacementFadeTask:
        Task<Void, Never>?
    private var envelopeTask:
        Task<Void, Never>?
    private var wantsPlayback = false

    var activeDeck: AudioPlaybackDeck {
        decks[activeDeckIndex]
    }

    var hasPreparedTransition: Bool {
        preparedTransition != nil
            || activeTransition != nil
    }

    /// A same-song replacement is loading or prepared on the standby
    /// deck, or its commit crossfade is still running. Deliberately
    /// separate from `hasPreparedTransition`: the AutoMix clock must
    /// not start for it.
    var hasPreparedReplacement: Bool {
        replacementPreparing
            || preparedReplacement != nil
            || activeReplacementFade != nil
    }

    private var standbyDeckIndex: Int {
        activeDeckIndex == 0 ? 1 : 0
    }

    init() {
        decks = [AudioPlaybackDeck(), AudioPlaybackDeck()]
        applyOutputVolumes()
    }

    deinit {
        envelopeTask?.cancel()
        volumeRampTask?.cancel()
        replacementFadeTask?.cancel()
    }

    func prepare(
        _ source: PlaybackSource,
        identifier: Int,
        plan: AutoMixTransitionPlan,
        httpDataSink: ((HTTPAudioDataChunk) -> Void)?,
        cachedChunkReader: ((Int64, Int) -> CachedAudioSlice?)? = nil,
        sampleSink: ((AVAudioPCMBuffer) -> Void)?
    ) async {
        guard plan.duration > 0 else { return }
        // A same-song replacement owns the standby deck until it commits
        // or is cancelled — including while its load is still in
        // flight, before `preparedReplacement` exists; an AutoMix
        // preparation must not clear it from under the switch. The
        // coordinator discards its incoming source when no transition
        // ends up prepared.
        guard !replacementPreparing, preparedReplacement == nil,
              activeReplacementFade == nil else { return }
        preparationGeneration += 1
        let generation = preparationGeneration
        clearStandbyDeck()
        let deckIndex = standbyDeckIndex
        let deck = decks[deckIndex]
        deckGains[deckIndex] = 0
        applyOutputVolumes()
        deck.httpDataSink = httpDataSink
        deck.cachedChunkReader = cachedChunkReader
        deck.sampleSink = sampleSink
        let ready = await deck.load(
            source.url, identifier: identifier, startAt: plan.incomingStartTime,
            bufferDuration: source.bufferDuration,
            startTimeout: source.url.isFileURL ? nil : StreamAttempts.noDataTimeout
        )
        guard generation == preparationGeneration,
              !Task.isCancelled, activeTransition == nil else { return }
        guard ready, let itemID = deck.itemID else {
            onPreparationFailed?(identifier, AutoMixPreparationError.itemFailed(deck.error))
            return
        }
        preparedTransition = PreparedTransition(
            identifier: identifier, deckIndex: deckIndex, itemID: itemID, plan: plan
        )
        startIfNeeded(wantsPlayback: wantsPlayback)
    }

    func cancel(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        preparationGeneration += 1
        envelopeTask?.cancel()
        envelopeTask = nil

        // A replacement that already committed keeps its deck, exactly
        // like a handed-off AutoMix transition: only the fading outgoing
        // deck is dropped, and the fade's completion still fires (once)
        // so the player can release the outgoing resources. A merely
        // prepared replacement loses only its standby deck.
        var replacementCompletion: (@MainActor () -> Void)?
        replacementFadeTask?.cancel()
        replacementFadeTask = nil
        if let fade = activeReplacementFade {
            activeReplacementFade = nil
            decks[fade.outgoingDeckIndex].clear()
            replacementCompletion = fade.onCompleted
        } else if let preparedReplacement {
            decks[preparedReplacement.deckIndex].clear()
        }
        preparedReplacement = nil
        replacementPreparing = false
        replacementFailed = false
        latestReplacementBufferSignal = nil

        if let activeTransition {
            // Once the incoming deck owns playback, cancelling a fade must
            // retain it rather than returning to the previous song.
            let retainedIndex = activeTransition.hasHandedOff
                ? activeTransition.incomingDeckIndex
                : activeTransition.outgoingDeckIndex
            let discardedIndex = activeTransition.hasHandedOff
                ? activeTransition.outgoingDeckIndex
                : activeTransition.incomingDeckIndex
            activeDeckIndex = retainedIndex
            decks[discardedIndex].clear()
        } else if let preparedTransition {
            decks[
                preparedTransition.deckIndex
            ].clear()
        } else {
            clearStandbyDeck()
        }

        preparedTransition = nil
        activeTransition = nil
        resetAutoMixEqualizers()
        deckGains = activeDeckIndex == 0
            ? [1, 0]
            : [0, 1]
        activeDeck.rate =
            wantsPlayback ? 1 : 0
        applyOutputVolumes()
        onTransitionProgress?(0)
        replacementCompletion?()
    }

    func reset() {
        cancel(wantsPlayback: false)
        for deck in decks {
            deck.clear()
        }
        activeDeckIndex = 0
        deckGains = [1, 0]
        applyOutputVolumes()
    }

    // MARK: Same-song replacement (seamless source switch)

    /// Loads `source` muted and paused on the standby deck at `startAt`,
    /// a position the playing deck has not reached yet, so the player can
    /// wait for the live deck to arrive there and then commit. The
    /// playing deck is not touched. `failed` when an AutoMix transition
    /// or another replacement owns the standby deck, when the load is
    /// superseded (`cancel` during it), or when the item fails to open —
    /// in every case the playing deck keeps playing, and the reason
    /// says which of those it was.
    func prepareReplacement(
        _ source: PlaybackSource,
        identifier: Int,
        startAt: TimeInterval,
        httpDataSink: ((HTTPAudioDataChunk) -> Void)?,
        cachedChunkReader: ((Int64, Int) -> CachedAudioSlice?)? = nil,
        sampleSink: ((AVAudioPCMBuffer) -> Void)?
    ) async -> ReplacementPreparation {
        func standbyOccupants(includePreparing: Bool) -> [String] {
            var occupants: [String] = []
            if activeTransition != nil { occupants.append("activeTransition") }
            if preparedTransition != nil { occupants.append("preparedTransition") }
            if preparedReplacement != nil { occupants.append("preparedReplacement") }
            if includePreparing, replacementPreparing {
                occupants.append("replacementPreparing")
            }
            if activeReplacementFade != nil { occupants.append("activeReplacementFade") }
            return occupants
        }
        let occupantsAtEntry = standbyOccupants(includePreparing: true)
        guard occupantsAtEntry.isEmpty else {
            return .failed(reason: "standby-occupied[\(occupantsAtEntry.joined(separator: ","))]")
        }
        preparationGeneration += 1
        let generation = preparationGeneration
        replacementPreparing = true
        // Only this preparation may clear its own flag: a cancel (or a
        // newer preparation) bumps the generation and owns the flag
        // from there.
        defer {
            if generation == preparationGeneration {
                replacementPreparing = false
            }
        }
        clearStandbyDeck()
        let deckIndex = standbyDeckIndex
        let deck = decks[deckIndex]
        deckGains[deckIndex] = 0
        applyOutputVolumes()
        deck.httpDataSink = httpDataSink
        deck.cachedChunkReader = cachedChunkReader
        deck.sampleSink = sampleSink
        let ready = await deck.load(
            source.url, identifier: identifier, startAt: startAt,
            bufferDuration: source.bufferDuration,
            startTimeout: source.url.isFileURL ? nil : StreamAttempts.noDataTimeout
        )
        // Superseded while loading: whoever cancelled (seek, track
        // change, a newer preparation) already owns or cleared the
        // standby deck, so nothing here may clear it again.
        let occupantsAfterLoad = standbyOccupants(includePreparing: false)
        guard generation == preparationGeneration,
              !Task.isCancelled, occupantsAfterLoad.isEmpty else {
            var causes: [String] = []
            if generation != preparationGeneration { causes.append("generation") }
            if Task.isCancelled { causes.append("task-cancelled") }
            if !occupantsAfterLoad.isEmpty {
                causes.append("standby-occupied[\(occupantsAfterLoad.joined(separator: ","))]")
            }
            return .failed(reason: "superseded[\(causes.joined(separator: ","))] ready=\(ready)")
        }
        guard ready, deck.isReady, deck.error == nil,
              let itemID = deck.itemID else {
            // Snapshot before `clear()` wipes the deck's error/state:
            // this snapshot is the only record of why the standby load
            // produced nothing (timeout at its initial seek, a stream
            // error, EOF before settling, a rejected container…).
            let errorText = deck.error.map { error in
                let value = error as NSError
                return "\(value.domain):\(value.code) \(PlaybackFailure.describe(error))"
            } ?? "none"
            let probeText = deck.lastFormatProbeSucceeded
                .map { $0 ? "ok" : "failed" } ?? "not-run"
            let reason = "standby-load ready=\(ready) isReady=\(deck.isReady) "
                + "state=\(deck.state) itemID=\(deck.itemID == nil ? "nil" : "set") "
                + "formatProbe=\(probeText) error=\(errorText)"
            deck.clear()
            deckGains[deckIndex] = 0
            applyOutputVolumes()
            return .failed(reason: reason)
        }
        let prepared = PreparedReplacement(
            token: UUID(), identifier: identifier, deckIndex: deckIndex,
            itemID: itemID, targetTime: startAt)
        preparedReplacement = prepared
        replacementFailed = false
        latestReplacementBufferSignal = nil
        return .prepared(prepared)
    }

    /// Hands playback to the prepared standby deck. `activeDeckIndex`
    /// flips in this same turn, so the engine clock and deck callbacks
    /// read the new deck from here on; the old deck then fades out over
    /// `crossfade` seconds (linear gains: both decks carry the same
    /// recording, so a constant-sum fade keeps the level) and is
    /// cleared, firing `onCompleted` exactly once — also when a later
    /// `cancel` cuts the fade short. With no crossfade, or while
    /// paused, the old deck is cleared at once and the new deck keeps
    /// the paused state. False when the preparation is stale or no
    /// longer ready; nothing changes then.
    @discardableResult
    func commitReplacement(
        _ prepared: PreparedReplacement,
        crossfade: TimeInterval = 0.06,
        wantsPlayback: Bool,
        onCompleted: (@MainActor () -> Void)? = nil
    ) -> Bool {
        guard preparedReplacement?.token == prepared.token,
              prepared.deckIndex == standbyDeckIndex,
              activeTransition == nil, preparedTransition == nil,
              activeReplacementFade == nil, !replacementFailed,
              decks[prepared.deckIndex].itemID == prepared.itemID,
              decks[prepared.deckIndex].isReady,
              decks[prepared.deckIndex].error == nil,
              decks[prepared.deckIndex].currentPlaybackTime != nil
        else { return false }
        let outgoingIndex = activeDeckIndex
        let incomingIndex = prepared.deckIndex
        preparedReplacement = nil
        replacementFailed = false
        latestReplacementBufferSignal = nil
        self.wantsPlayback = wantsPlayback
        activeDeckIndex = incomingIndex
        if wantsPlayback {
            decks[incomingIndex].play()
        } else {
            decks[incomingIndex].pause()
        }
        onActiveDeckChanged?()
        guard wantsPlayback, crossfade > 0 else {
            deckGains[outgoingIndex] = 0
            deckGains[incomingIndex] = 1
            applyOutputVolumes()
            decks[outgoingIndex].clear()
            onCompleted?()
            return true
        }
        deckGains[outgoingIndex] = 1
        deckGains[incomingIndex] = 0
        applyOutputVolumes()
        activeReplacementFade = ActiveReplacementFade(
            token: prepared.token, outgoingDeckIndex: outgoingIndex,
            incomingDeckIndex: incomingIndex, onCompleted: onCompleted)
        let steps = max(Int((crossfade / 0.01).rounded()), 1)
        let stepMilliseconds = max(
            Int((crossfade * 1000 / Double(steps)).rounded()), 1)
        replacementFadeTask = Task { @MainActor [weak self] in
            for step in 1...steps {
                try? await Task.sleep(
                    for: .milliseconds(stepMilliseconds))
                guard let self, !Task.isCancelled,
                      self.activeReplacementFade?.token
                        == prepared.token else { return }
                let progress = Float(step) / Float(steps)
                self.deckGains[outgoingIndex] = 1 - progress
                self.deckGains[incomingIndex] = progress
                self.applyOutputVolumes()
            }
            self?.finishReplacementFade(token: prepared.token)
        }
        return true
    }

    /// Rolls a running commit fade back to the outgoing deck when the
    /// incoming deck fails inside the fade: the old deck becomes active
    /// again at full gain (user volume is `baseVolume`, untouched by
    /// the fade gains), the failed incoming deck is cleared and muted
    /// before release so no fade tail of it can sound, and the fade
    /// completion still fires exactly once. False when no fade is
    /// running (already finished — the old deck is gone).
    @discardableResult
    func rollbackReplacementFade() -> Bool {
        guard let fade = activeReplacementFade else { return false }
        replacementFadeTask?.cancel()
        replacementFadeTask = nil
        activeReplacementFade = nil
        deckGains[fade.incomingDeckIndex] = 0
        deckGains[fade.outgoingDeckIndex] = 1
        applyOutputVolumes()
        decks[fade.incomingDeckIndex].pause()
        decks[fade.incomingDeckIndex].clear()
        activeDeckIndex = fade.outgoingDeckIndex
        if wantsPlayback { decks[fade.outgoingDeckIndex].play() }
        onActiveDeckChanged?()
        fade.onCompleted?()
        return true
    }

    private func finishReplacementFade(token: UUID) {
        guard let fade = activeReplacementFade,
              fade.token == token else { return }
        activeReplacementFade = nil
        replacementFadeTask = nil
        decks[fade.outgoingDeckIndex].clear()
        deckGains[fade.outgoingDeckIndex] = 0
        deckGains[fade.incomingDeckIndex] = 1
        applyOutputVolumes()
        fade.onCompleted?()
    }

    /// Drops a prepared replacement, clearing only its standby deck; the
    /// playing deck is untouched. With no argument, also invalidates a
    /// preparation still loading. A committed replacement (fade running)
    /// is not cancellable here — `cancel` owns that path and retains the
    /// new deck.
    func cancelReplacement(_ prepared: PreparedReplacement? = nil) {
        if let prepared {
            guard preparedReplacement?.token == prepared.token else {
                return
            }
        } else {
            guard activeTransition == nil, preparedTransition == nil,
                  activeReplacementFade == nil else { return }
        }
        preparationGeneration += 1
        if let current = preparedReplacement {
            // Mute and pause before clearing: the deck's fade-out tail
            // must not sound after release, and gains are only restored
            // for the deck that remains active.
            deckGains[current.deckIndex] = 0
            applyOutputVolumes()
            decks[current.deckIndex].pause()
            decks[current.deckIndex].clear()
        } else if prepared == nil {
            clearStandbyDeck()
        }
        preparedReplacement = nil
        replacementPreparing = false
        replacementFailed = false
        latestReplacementBufferSignal = nil
        applyOutputVolumes()
    }

    /// Repositions the standby deck to a later alignment target. It
    /// settles muted and paused there (its load never wanted playback);
    /// `standbyPlaybackTime` stays nil while the seek settles.
    @discardableResult
    func seekStandby(
        _ prepared: PreparedReplacement, to seconds: TimeInterval
    ) -> Bool {
        guard preparedReplacement?.token == prepared.token,
              !replacementFailed,
              decks[prepared.deckIndex].itemID == prepared.itemID,
              decks[prepared.deckIndex].isReady else { return false }
        deckGains[prepared.deckIndex] = 0
        applyOutputVolumes()
        // A seek flushes the decoded ring, so any buffer signal from
        // the old position no longer describes this one.
        latestReplacementBufferSignal = nil
        decks[prepared.deckIndex].seek(to: max(seconds, 0))
        return true
    }

    /// Where the standby deck actually settled; nil while its load/seek
    /// is still settling, or when the preparation is stale.
    func standbyPlaybackTime(
        _ prepared: PreparedReplacement
    ) -> TimeInterval? {
        guard preparedReplacement?.token == prepared.token,
              decks[prepared.deckIndex].itemID == prepared.itemID
        else { return nil }
        return decks[prepared.deckIndex].currentPlaybackTime
    }

    /// The prepared standby item is open and has not failed since.
    /// This is item readiness only: a standby deck settles paused
    /// after decoding as little as the post-seek grace frames, with
    /// its source suspended, so readiness alone does not prove any
    /// particular amount of audio is buffered ahead of its position.
    /// Buffer readiness is proven separately, by rendering muted
    /// (`beginReplacementBufferProof`) and watching the signals.
    func replacementIsReady(_ prepared: PreparedReplacement) -> Bool {
        preparedReplacement?.token == prepared.token
            && !replacementFailed
            && decks[prepared.deckIndex].itemID == prepared.itemID
            && decks[prepared.deckIndex].isReady
            && decks[prepared.deckIndex].error == nil
    }

    /// Starts the prepared standby deck rendering muted (its gain is
    /// already 0) at the aligned position, so the player can verify
    /// real buffered audio before committing: while it renders, its
    /// source resumes downloading/decoding and its render processor
    /// reports low water / rebuffering with the actual buffered
    /// seconds. The active deck is untouched and keeps playing at
    /// full gain throughout; both decks advance at rate 1 from the
    /// aligned position, so alignment is preserved for the commit.
    /// False when the preparation is stale or no longer ready.
    @discardableResult
    func beginReplacementBufferProof(
        _ prepared: PreparedReplacement
    ) -> Bool {
        guard preparedReplacement?.token == prepared.token,
              prepared.deckIndex == standbyDeckIndex,
              activeTransition == nil, preparedTransition == nil,
              activeReplacementFade == nil, !replacementFailed,
              decks[prepared.deckIndex].itemID == prepared.itemID,
              decks[prepared.deckIndex].isReady,
              decks[prepared.deckIndex].error == nil,
              decks[prepared.deckIndex].currentPlaybackTime != nil
        else { return false }
        deckGains[prepared.deckIndex] = 0
        applyOutputVolumes()
        latestReplacementBufferSignal = nil
        decks[prepared.deckIndex].play()
        return true
    }

    /// The prepared standby deck's playback state; `.loading` while it
    /// is waiting for data (initial fill or a rebuffer), which is how
    /// a muted proof deck that cannot sustain playback shows up.
    /// Nil when the preparation is stale.
    func replacementStandbyState(
        _ prepared: PreparedReplacement
    ) -> AudioPlaybackState? {
        guard preparedReplacement?.token == prepared.token,
              decks[prepared.deckIndex].itemID == prepared.itemID
        else { return nil }
        return decks[prepared.deckIndex].state
    }

    /// The latest buffer signal from the prepared standby deck, with
    /// its sequence number; nil when none has arrived since the proof
    /// began (or the preparation is stale). No low-water report over
    /// a sustained rendering window is itself the signal that the
    /// ring stayed at or above the render processor's low-water
    /// level for that whole window.
    func replacementBufferSignal(
        _ prepared: PreparedReplacement
    ) -> (sequence: Int, signal: ReplacementBufferSignal)? {
        guard preparedReplacement?.token == prepared.token,
              decks[prepared.deckIndex].itemID == prepared.itemID
        else { return nil }
        return latestReplacementBufferSignal
    }

    /// Records a buffer-health event from a non-active deck. Only the
    /// prepared replacement's own load counts: events are stamped with
    /// the load that produced them, so a late report from a previous
    /// preparation (or an AutoMix standby) is dropped here.
    func noteBufferEvent(_ event: AudioBufferEvent, fromDeck deckIndex: Int) {
        guard let preparedReplacement,
              preparedReplacement.deckIndex == deckIndex,
              event.loadID == preparedReplacement.itemID else { return }
        let signal: ReplacementBufferSignal
        switch event.kind {
        case let .lowWater(bufferedSeconds):
            signal = .lowWater(bufferedSeconds: bufferedSeconds)
        case let .waterRecovered(bufferedSeconds):
            signal = .recovered(bufferedSeconds: bufferedSeconds)
        case .rebufferBegan(_, _, _, _):
            signal = .rebufferBegan
        case .rebufferEnded(_, _):
            signal = .rebufferEnded
        }
        replacementBufferSignalSequence += 1
        latestReplacementBufferSignal = (replacementBufferSignalSequence, signal)
    }

    /// - Parameter rampDuration: glides `baseVolume` to the new level
    ///   instead of stepping it. Loudness-normalization gain changes use
    ///   this: they land on both decks at once (an AutoMix hand-over
    ///   retargets the gain mid-crossfade), and a step is audible on the
    ///   outgoing tail and the incoming track alike. The fade envelope
    ///   keeps multiplying the ramped base, so its shape is unchanged.
    ///   User volume changes pass 0, apply immediately, and cancel any
    ///   glide in flight.
    func setVolume(_ volume: Double, rampDuration: TimeInterval = 0) {
        let target = Float(min(max(volume, 0), 1))
        volumeRampTask?.cancel()
        volumeRampTask = nil
        guard rampDuration > 0, abs(target - baseVolume) > 0.001 else {
            baseVolume = target
            applyOutputVolumes()
            return
        }
        let start = baseVolume
        let steps = max(Int((rampDuration / 0.02).rounded()), 1)
        volumeRampTask = Task { @MainActor [weak self] in
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(20))
                guard let self, !Task.isCancelled else { return }
                let progress = Double(step) / Double(steps)
                if progress >= 1 {
                    self.baseVolume = target
                } else if start > 0, target > 0 {
                    // Geometric glide: even in decibels, so the level
                    // moves at a constant perceived rate.
                    self.baseVolume = start * Float(pow(Double(target / start), progress))
                } else {
                    // A glide to or from silence cannot be geometric.
                    self.baseVolume = start + (target - start) * Float(progress)
                }
                self.applyOutputVolumes()
            }
            self?.volumeRampTask = nil
        }
    }

    func pauseAll() {
        wantsPlayback = false
        for deck in decks {
            deck.pause()
        }
    }

    func resumeIncomingIfNeeded() {
        wantsPlayback = true
        guard let activeTransition else {
            return
        }
        let progress = currentProgress(
            for: activeTransition
        )
        decks[
            activeTransition.outgoingDeckIndex
        ].rate = outgoingRate(
            for: activeTransition,
            progress: progress
        )
        decks[
            activeTransition.incomingDeckIndex
        ].play(
            atRate:
                incomingRate(
                    for: activeTransition,
                    progress: progress
                )
        )
    }

    /// True during the final 1.5s before a prepared transition so the engine clock
    /// can tighten its polling interval for an accurate hand-over start.
    var isNearPreparedStart: Bool {
        guard activeTransition == nil, let preparedTransition,
              let current = activeDeck.currentPlaybackTime else { return false }
        return preparedTransition.plan.outgoingStartTime - current <= 1.5
    }

    func startIfNeeded(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        guard activeTransition == nil, let preparedTransition, wantsPlayback,
              decks[preparedTransition.deckIndex].isReady,
              decks[preparedTransition.deckIndex].itemID == preparedTransition.itemID,
              let seconds = activeDeck.currentPlaybackTime,
              seconds >= preparedTransition.plan.outgoingStartTime else { return }
        start(preparedTransition)
    }

    func finishIfOutgoingEnded(at deckIndex: Int, wantsPlayback: Bool) -> Bool {
        self.wantsPlayback = wantsPlayback
        guard let activeTransition, activeTransition.outgoingDeckIndex == deckIndex else { return false }
        finish(activeTransition, wantsPlayback: wantsPlayback)
        return true
    }

    private func start(
        _ prepared: PreparedTransition
    ) {
        guard prepared.deckIndex
                == standbyDeckIndex,
              decks[prepared.deckIndex]
                .itemID
                == prepared.itemID else {
            return
        }
        let outgoingPosition =
            activeDeck.currentPlaybackTime
        let incomingPosition =
            decks[prepared.deckIndex]
                .currentPlaybackTime
        let transition = ActiveTransition(
            identifier: prepared.identifier,
            outgoingDeckIndex:
                activeDeckIndex,
            incomingDeckIndex:
                prepared.deckIndex,
            plan: prepared.plan,
            outgoingStartPosition:
                outgoingPosition
                    ?? prepared.plan
                        .outgoingStartTime,
            incomingStartPosition:
                incomingPosition
                    ?? prepared.plan
                        .incomingStartTime
        )
        preparedTransition = nil
        activeTransition = transition
        PlaybackDiagnostics.note(
            "automix deck begin \(transition.identifier) "
                + "style=\(transition.plan.style.rawValue)/\(transition.plan.styleReason) "
                + "eq=\(transition.plan.eqProfile.rawValue) gainDB="
                + String(format: "%+.1f/%+.1f",
                         transition.plan.outgoingGainDecibels,
                         transition.plan.incomingGainDecibels)
                + " limiterDB="
                + String(format: "%+.1f", transition.plan.limiterDecibels))
        if transition.plan.style == .echoOut {
            decks[transition.outgoingDeckIndex]
                .prepareAutoMixEcho(
                    delaySeconds: transition.plan.echoDelaySeconds)
        }
        deckGains[
            transition.outgoingDeckIndex
        ] = 1
        deckGains[
            transition.incomingDeckIndex
        ] = 0
        applyAutoMixEqualizer(
            progress: 0,
            transition: transition
        )
        applyOutputVolumes()
        decks[transition.incomingDeckIndex].play(
                atRate:
                    incomingRate(
                        for: transition,
                        progress: 0
                    )
            )
        onTransitionBegan?(
            transition.identifier,
            transition.plan
        )
        runEnvelope(transition)
    }

    private func runEnvelope(
        _ transition: ActiveTransition
    ) {
        envelopeTask?.cancel()
        envelopeTask = Task {
            @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled,
                  let current =
                    self.activeTransition,
                  current.identifier
                    == transition.identifier {
                let progress =
                    self.currentProgress(
                        for: current
                    )
                // The planner's loudness compensation rides the fade
                // envelope: the outgoing offset ramps in, the incoming
                // offset releases by the end, so the incoming track lands
                // at native level. Clamped again here at ±6 dB per deck.
                let outgoingGainDB = min(
                    max(current.plan.outgoingGainDecibels, -6), 6)
                let incomingGainDB = min(
                    max(current.plan.incomingGainDecibels, -6), 6)
                let gains: (outgoing: Float, incoming: Float)
                if current.plan.style == .echoOut {
                    gains = AutoMixFadeEnvelope.echoOutGains(
                        at: progress,
                        outgoingGainDecibels: outgoingGainDB,
                        incomingGainDecibels: incomingGainDB,
                        limiterDecibels: current.plan.limiterDecibels)
                    self.decks[current.outgoingDeckIndex]
                        .setAutoMixEchoWetMix(
                            AutoMixFadeEnvelope.echoWetMix(at: progress))
                } else {
                    let base = AutoMixFadeEnvelope.gains(
                        at: progress,
                        curve: current.plan.fadeCurve,
                        outgoingGainDecibels: outgoingGainDB,
                        incomingGainDecibels: incomingGainDB)
                    let limiter = AutoMixFadeEnvelope.limiterGain(
                        at: progress,
                        limiterDecibels: current.plan.limiterDecibels)
                    gains = (base.outgoing * limiter,
                             base.incoming * limiter)
                }
                self.deckGains[
                    current.outgoingDeckIndex
                ] = gains.outgoing
                self.deckGains[
                    current.incomingDeckIndex
                ] = gains.incoming
                self.applyAutoMixEqualizer(
                    progress: progress,
                    transition: current
                )
                self.applyOutputVolumes()

                let outgoingPlayer =
                    self.decks[
                        current.outgoingDeckIndex
                    ]
                let incomingPlayer =
                    self.decks[
                        current.incomingDeckIndex
                    ]
                if self.wantsPlayback {
                    outgoingPlayer.rate =
                        self.outgoingRate(
                            for: current,
                            progress: progress
                        )
                    incomingPlayer.rate =
                        self.incomingRate(
                            for: current,
                            progress: progress
                        )
                } else {
                    if outgoingPlayer.rate != 0 {
                        outgoingPlayer.pause()
                    }
                    if incomingPlayer.rate != 0 {
                        incomingPlayer.pause()
                    }
                }
                self.publishProgressIfNeeded(
                    progress,
                    transition: current
                )
                self.handoffIfNeeded(current, progress: progress)
                guard self.activeTransition === current else { return }
                if progress >= 1 {
                    self.finish(
                        current,
                        wantsPlayback:
                            self.wantsPlayback
                    )
                    return
                }
                try? await Task.sleep(
                    for: .milliseconds(20)
                )
            }
        }
    }

    private func currentProgress(
        for transition: ActiveTransition
    ) -> Double {
        guard let outgoingPosition = decks[
                  transition.outgoingDeckIndex
              ].currentPlaybackTime,
              let incomingPosition = decks[
                  transition.incomingDeckIndex
              ].currentPlaybackTime else {
            return transition.lastProgress
        }

        let outgoingProgress =
            AutoMixTempoEnvelope.progress(
                forContentDuration:
                    max(
                        outgoingPosition
                            - transition
                                .outgoingStartPosition,
                        0
                    ),
                wallClockDuration:
                    transition.plan.duration,
                startRate: 1,
                endRate:
                    transition.plan
                        .outgoingEndPlaybackRate
            )
        let incomingProgress =
            AutoMixTempoEnvelope.progress(
                forContentDuration:
                    max(
                        incomingPosition
                            - transition
                                .incomingStartPosition,
                        0
                    ),
                wallClockDuration:
                    transition.plan.duration,
                startRate:
                    transition.plan
                        .incomingStartPlaybackRate,
                endRate: 1
            )
        transition.lastProgress = max(
            transition.lastProgress,
            min(
                max(
                    min(
                        outgoingProgress,
                        incomingProgress
                    ),
                    0
                ),
                1
            )
        )
        return transition.lastProgress
    }

    private func outgoingRate(
        for transition: ActiveTransition,
        progress: Double
    ) -> Float {
        AutoMixTempoEnvelope.playbackRate(
            at: progress,
            startRate: 1,
            endRate:
                transition.plan
                    .outgoingEndPlaybackRate
        )
    }

    private func incomingRate(
        for transition: ActiveTransition,
        progress: Double
    ) -> Float {
        AutoMixTempoEnvelope.playbackRate(
            at: progress,
            startRate:
                transition.plan
                    .incomingStartPlaybackRate,
            endRate: 1
        )
    }

    private func handoffIfNeeded(
        _ transition: ActiveTransition,
        progress: Double
    ) {
        guard activeTransition === transition,
              !transition.hasHandedOff,
              progress >= 0.5 else { return }
        transition.hasHandedOff = true
        activeDeckIndex = transition.incomingDeckIndex
        // Publish the new primary deck and its metadata in the same actor turn.
        onPlaybackHandoff?(transition.identifier)
    }

    private func finish(
        _ transition: ActiveTransition,
        wantsPlayback: Bool
    ) {
        guard activeTransition?.identifier
                == transition.identifier else {
            return
        }
        handoffIfNeeded(transition, progress: 1)
        guard activeTransition === transition else { return }
        envelopeTask?.cancel()
        envelopeTask = nil
        decks[
            transition.outgoingDeckIndex
        ].clear()
        activeDeckIndex =
            transition.incomingDeckIndex
        resetAutoMixEqualizers()
        activeDeck.rate =
            wantsPlayback ? 1 : 0
        deckGains = activeDeckIndex == 0
            ? [1, 0]
            : [0, 1]
        activeTransition = nil
        applyOutputVolumes()
        onActiveDeckChanged?()
        onTransitionProgress?(1)
        onTransitionCompleted?(
            transition.identifier
        )
    }

    func failPrepared(
        on deckIndex: Int,
        error: Error?
    ) {
        // The fading outgoing deck of a committed replacement failing
        // changes nothing: the new deck already owns playback.
        if activeReplacementFade?.outgoingDeckIndex == deckIndex {
            return
        }
        if let preparedReplacement,
           preparedReplacement.deckIndex == deckIndex {
            // Keep the deck for the player's poll to observe; it cancels
            // the replacement and clears the standby deck itself. The
            // playing deck must not hear about this failure.
            replacementFailed = true
            deckGains[deckIndex] = 0
            applyOutputVolumes()
            return
        }
        guard let preparedTransition,
              preparedTransition.deckIndex
                == deckIndex else {
            return
        }
        let identifier =
            preparedTransition.identifier
        decks[deckIndex].clear()
        self.preparedTransition = nil
        deckGains[deckIndex] = 0
        applyOutputVolumes()
        onPreparationFailed?(
            identifier,
            AutoMixPreparationError
                .itemFailed(error)
        )
    }

    private func clearStandbyDeck() {
        guard activeTransition == nil,
              activeReplacementFade == nil else {
            return
        }
        let index = standbyDeckIndex
        decks[index].clear()
        deckGains[index] = 0
        preparedTransition = nil
        if preparedReplacement?.deckIndex == index {
            preparedReplacement = nil
            replacementFailed = false
            latestReplacementBufferSignal = nil
        }
    }

    private func applyOutputVolumes() {
        for index in decks.indices {
            // The mixer's volume ceiling is 1, so a positive gain offset
            // only takes effect to the extent the base volume and the fade
            // leave headroom; attenuation always applies.
            decks[index].volume =
                min(baseVolume * deckGains[index], 1)
        }
    }

    private func applyAutoMixEqualizer(
        progress: Double,
        transition: ActiveTransition
    ) {
        let adjustments =
            AutoMixEqualizerEnvelope
                .adjustments(
                    at: progress,
                    profile: transition.plan.eqProfile)
        decks[
            transition.outgoingDeckIndex
        ].setAutoMixEqualizer(
            lowGain:
                adjustments.outgoing.low,
            midGain:
                adjustments.outgoing.mid,
            highGain:
                adjustments.outgoing.high
        )
        decks[
            transition.incomingDeckIndex
        ].setAutoMixEqualizer(
            lowGain:
                adjustments.incoming.low,
            midGain:
                adjustments.incoming.mid,
            highGain:
                adjustments.incoming.high
        )
    }

    private func resetAutoMixEqualizers() {
        for deck in decks {
            deck.resetAutoMixEqualizer()
            deck.resetAutoMixEcho()
        }
    }

    private func publishProgressIfNeeded(
        _ progress: Double,
        transition: ActiveTransition
    ) {
        let minimumStep = max(
            0.004,
            0.08
                / max(
                    transition.plan.duration,
                    0.1
                )
        )
        guard progress >= 1
                || progress
                    - transition
                        .lastPublishedProgress
                    >= minimumStep else {
            return
        }
        transition.lastPublishedProgress =
            progress
        onTransitionProgress?(progress)
    }

    private func normalizedRate(
        _ rate: Double
    ) -> Float {
        Float(min(max(rate, 0.5), 2))
    }

}
