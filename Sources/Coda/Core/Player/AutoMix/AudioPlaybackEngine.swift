// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation

/// An address a deck can open, as AutoMix hands it around.
struct PlaybackSource: Equatable, Sendable {
    let url: URL
    /// File extension or container name, for the analyzer's staged copy.
    let format: String?
    var bufferDuration: TimeInterval = 8
}

/// MeloX's playback engine on both platforms: two `AudioPlaybackDeck`s behind
/// an `AutoMixDeckTransitionController`. Everything the player does to "the
/// deck" goes to whichever deck is active; AutoMix loads the other one and
/// hands playback over to it.
///
/// The active deck's callbacks and sinks are the player's. The standby deck
/// reports only to the transition controller, so a song being prepared can
/// neither end nor fail the song that is playing.
@MainActor
final class AudioPlaybackEngine {
    // MARK: Active-deck callbacks (the player's)

    var onStateChanged: (() -> Void)?
    /// The generation of the seek that settled on the active deck; nil
    /// for a seek the deck started itself (see `AudioPlaybackDeck`).
    var onSeekCompleted: ((UInt?) -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    var onBufferEvent: ((AudioBufferEvent) -> Void)?

    // MARK: AutoMix callbacks

    var onAutoMixTransitionBegan: ((Int, AutoMixTransitionPlan) -> Void)?
    var onAutoMixTransitionProgress: ((Double) -> Void)?
    /// The incoming deck now carries playback (transition midpoint).
    var onAutoMixPlaybackHandoff: ((Int) -> Void)?
    var onAutoMixTransitionCompleted: ((Int) -> Void)?
    var onAutoMixPreparationFailed: ((Int, Error) -> Void)?

    private let controller = AutoMixDeckTransitionController()
    private var wantsPlayback = false
    private var clockTask: Task<Void, Never>?
    private var outputVolume: Float = 1

    private var decks: [AudioPlaybackDeck] { controller.decks }
    private var activeDeck: AudioPlaybackDeck { controller.activeDeck }

    init() {
        bindDecks()
        bindController()
    }

    deinit { clockTask?.cancel() }

    // MARK: Active deck

    var state: AudioPlaybackState { activeDeck.state }
    var itemID: UUID? { activeDeck.itemID }
    var itemIdentifier: Int? { activeDeck.itemIdentifier }
    var error: Error? { activeDeck.error }
    var hasCurrentItem: Bool { activeDeck.hasCurrentItem }
    var isReady: Bool { activeDeck.isReady }
    var sourceURL: URL? { activeDeck.sourceURL }
    var channelCount: AVAudioChannelCount { activeDeck.channelCount }
    var currentPlaybackTime: TimeInterval? { activeDeck.currentPlaybackTime }
    var expectsPlaybackToContinue: Bool { wantsPlayback }

    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        activeDeck.playbackDuration(referenceDuration: referenceDuration)
    }

    /// Sinks for the next `load` on the active deck.
    var httpDataSink: ((HTTPAudioDataChunk) -> Void)? {
        get { activeDeck.httpDataSink }
        set { activeDeck.httpDataSink = newValue }
    }
    var cachedChunkReader: ((Int64, Int) -> CachedAudioSlice?)? {
        get { activeDeck.cachedChunkReader }
        set { activeDeck.cachedChunkReader = newValue }
    }
    var sampleSink: ((AVAudioPCMBuffer) -> Void)? {
        get { activeDeck.sampleSink }
        set { activeDeck.sampleSink = newValue }
    }

    var rate: Float {
        get { activeDeck.rate }
        set {
            if newValue == 0 {
                pause()
            } else {
                wantsPlayback = true
                activeDeck.rate = newValue
                if controller.hasPreparedTransition { startClock() }
            }
        }
    }

    var volume: Float {
        get { outputVolume }
        set { setVolume(newValue) }
    }

    /// `rampDuration` glides the shared deck level instead of stepping
    /// it (loudness-normalization gain changes); the plain `volume`
    /// setter, for the user's own volume, steps immediately.
    func setVolume(_ volume: Float, rampDuration: TimeInterval = 0) {
        outputVolume = volume
        controller.setVolume(Double(volume), rampDuration: rampDuration)
    }

    func load(_ source: URL, identifier: Int? = nil,
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8,
              startTimeout: TimeInterval? = nil) async -> Bool {
        controller.cancel(wantsPlayback: false)
        stopClock()
        wantsPlayback = autoplay
        return await activeDeck.load(source, identifier: identifier, startAt: startAt, autoplay: autoplay,
                                     bufferDuration: bufferDuration, startTimeout: startTimeout)
    }

    func play() {
        wantsPlayback = true
        activeDeck.play()
        controller.resumeIncomingIfNeeded()
        if controller.hasPreparedTransition { startClock() }
    }

    func pause() {
        wantsPlayback = false
        controller.pauseAll()
        stopClock()
    }

    func setSpectrumTapEnabled(_ enabled: Bool) {
        for deck in decks { deck.setSpectrumTapEnabled(enabled) }
    }

    func seek(to seconds: TimeInterval, generation: UInt? = nil) {
        cancelAutoMix()
        activeDeck.seek(to: seconds, generation: generation)
    }

    /// Drops both decks; the next load starts on a clean engine.
    func clear() {
        wantsPlayback = false
        controller.reset()
        clockTask?.cancel()
        clockTask = nil
    }

    // MARK: AutoMix

    var hasPreparedAutoMix: Bool { controller.hasPreparedTransition }

    func prepareAutoMix(_ source: PlaybackSource, identifier: Int, plan: AutoMixTransitionPlan,
                        httpDataSink: ((HTTPAudioDataChunk) -> Void)?,
                        cachedChunkReader: ((Int64, Int) -> CachedAudioSlice?)? = nil,
                        sampleSink: ((AVAudioPCMBuffer) -> Void)?) async {
        await controller.prepare(source, identifier: identifier, plan: plan,
                                 httpDataSink: httpDataSink,
                                 cachedChunkReader: cachedChunkReader,
                                 sampleSink: sampleSink)
        controller.startIfNeeded(wantsPlayback: wantsPlayback)
        if controller.hasPreparedTransition { startClock() }
    }

    func cancelAutoMix() {
        controller.cancel(wantsPlayback: wantsPlayback)
        stopClock()
    }

    // MARK: Same-song replacement (seamless source switch)

    /// A replacement source is prepared on the standby deck, or its
    /// commit crossfade is running. The standby deck's events stay
    /// filtered out by `bindDecks` until the commit flips it active,
    /// exactly as for an AutoMix preparation.
    var hasPreparedReplacement: Bool { controller.hasPreparedReplacement }

    func prepareReplacement(_ source: PlaybackSource, identifier: Int,
                            startAt: TimeInterval,
                            httpDataSink: ((HTTPAudioDataChunk) -> Void)?,
                            cachedChunkReader: ((Int64, Int) -> CachedAudioSlice?)? = nil,
                            sampleSink: ((AVAudioPCMBuffer) -> Void)?)
        async -> AutoMixDeckTransitionController.ReplacementPreparation {
        await controller.prepareReplacement(
            source, identifier: identifier, startAt: startAt,
            httpDataSink: httpDataSink,
            cachedChunkReader: cachedChunkReader,
            sampleSink: sampleSink)
    }

    @discardableResult
    func commitReplacement(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement,
        crossfade: TimeInterval = 0.06,
        wantsPlayback: Bool,
        onCompleted: (@MainActor () -> Void)? = nil
    ) -> Bool {
        let committed = controller.commitReplacement(
            prepared, crossfade: crossfade,
            wantsPlayback: wantsPlayback, onCompleted: onCompleted)
        if committed { self.wantsPlayback = wantsPlayback }
        return committed
    }

    @discardableResult
    func rollbackReplacementFade() -> Bool {
        controller.rollbackReplacementFade()
    }

    func cancelReplacement(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement? = nil
    ) {
        controller.cancelReplacement(prepared)
    }

    @discardableResult
    func seekStandby(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement,
        to seconds: TimeInterval
    ) -> Bool {
        controller.seekStandby(prepared, to: seconds)
    }

    func standbyPlaybackTime(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement
    ) -> TimeInterval? {
        controller.standbyPlaybackTime(prepared)
    }

    func replacementIsReady(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement
    ) -> Bool {
        controller.replacementIsReady(prepared)
    }

    /// Starts the prepared standby deck rendering muted at the aligned
    /// position for the pre-commit buffer proof; the active deck keeps
    /// playing untouched. See the controller for the full contract.
    @discardableResult
    func beginReplacementBufferProof(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement
    ) -> Bool {
        controller.beginReplacementBufferProof(prepared)
    }

    func replacementStandbyState(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement
    ) -> AudioPlaybackState? {
        controller.replacementStandbyState(prepared)
    }

    func replacementBufferSignal(
        _ prepared: AutoMixDeckTransitionController.PreparedReplacement
    ) -> (sequence: Int,
          signal: AutoMixDeckTransitionController.ReplacementBufferSignal)? {
        controller.replacementBufferSignal(prepared)
    }

    // MARK: Wiring

    /// Polls the hand-over start only while a dual-deck prepared transition is
    /// actually waiting to begin; completely idle during normal playback
    /// (saving 10Hz main-thread wakeups in the background).
    private func startClock() {
        guard clockTask == nil, wantsPlayback, controller.hasPreparedTransition else { return }
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.controller.hasPreparedTransition else {
                    self?.clockTask = nil
                    return
                }
                let intervalNs: UInt64 = self.controller.isNearPreparedStart
                    ? 20_000_000
                    : 100_000_000
                do { try await Task.sleep(nanoseconds: intervalNs) } catch { return }
                guard self.controller.hasPreparedTransition else {
                    self.clockTask = nil
                    return
                }
                guard self.activeDeck.state == .playing else { continue }
                self.controller.startIfNeeded(wantsPlayback: self.wantsPlayback)
            }
        }
    }

    private func stopClock() {
        clockTask?.cancel()
        clockTask = nil
    }

    private func isActive(_ deck: AudioPlaybackDeck) -> Bool { deck === activeDeck }

    private func bindDecks() {
        for (index, deck) in decks.enumerated() {
            deck.onStateChanged = { [weak self, weak deck] in
                guard let self, let deck, self.isActive(deck) else { return }
                self.onStateChanged?()
            }
            deck.onBufferEvent = { [weak self, weak deck] event in
                guard let self, let deck else { return }
                if self.isActive(deck) {
                    self.onBufferEvent?(event)
                } else {
                    // A standby deck's buffer health never reaches the
                    // player (it must not close the playing song's
                    // prefetch gate), but the controller records the
                    // prepared replacement's own signals for the
                    // seamless switch's pre-commit buffer proof.
                    self.controller.noteBufferEvent(event, fromDeck: index)
                }
            }
            deck.onSeekCompleted = { [weak self, weak deck] generation in
                // Only the active deck may finish the player's seek: the
                // AutoMix standby/outgoing deck settling its own load or
                // restart must not clear a pending seek on this song.
                guard let self, let deck, self.isActive(deck) else { return }
                self.onSeekCompleted?(generation)
            }
            deck.onEnded = { [weak self, weak deck] in
                guard let self, let deck else { return }
                if self.controller.finishIfOutgoingEnded(at: index, wantsPlayback: self.wantsPlayback) { return }
                guard self.isActive(deck) else { return }
                self.wantsPlayback = false
                self.onEnded?()
            }
            deck.onFailure = { [weak self, weak deck] error in
                guard let self, let deck else { return }
                if self.isActive(deck) {
                    self.wantsPlayback = false
                    self.controller.pauseAll()
                    self.onFailure?(error)
                } else {
                    self.controller.failPrepared(on: index, error: error)
                }
            }
        }
    }

    private func bindController() {
        controller.onTransitionBegan = { [weak self] identifier, plan in
            self?.onAutoMixTransitionBegan?(identifier, plan)
        }
        controller.onTransitionProgress = { [weak self] in self?.onAutoMixTransitionProgress?($0) }
        controller.onPlaybackHandoff = { [weak self] identifier in
            guard let self else { return }
            self.onAutoMixPlaybackHandoff?(identifier)
            self.onStateChanged?()
        }
        controller.onTransitionCompleted = { [weak self] identifier in
            guard let self else { return }
            self.onAutoMixTransitionCompleted?(identifier)
            self.onStateChanged?()
        }
        controller.onPreparationFailed = { [weak self] identifier, error in
            self?.onAutoMixPreparationFailed?(identifier, error)
        }
    }
}
