// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 and 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation

enum AudioPlaybackState: Equatable { case idle, loading, paused, playing }

@MainActor
final class AudioPlaybackDeck: NSObject, @preconcurrency AudioPlayerDelegate {
    var onStateChanged: (() -> Void)?
    var onSeekCompleted: (() -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    var onBufferEvent: ((AudioBufferEvent) -> Void)?

    private(set) var state: AudioPlaybackState = .idle
    private(set) var itemIdentifier: Int?
    private(set) var itemID: UUID?
    private(set) var error: Error?
    private(set) var channelCount: AVAudioChannelCount = 2
    private var player: AudioPlayer?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    /// The item still waiting for its first audio, while a start deadline runs.
    private var startingID: UUID?
    private var source: URL?
    private var finishedPosition: TimeInterval?
    private var currentEntryID: AudioEntryId?
    private var initialSeek: TimeInterval?
    private var isSeeking = false
    private var seekLoadingTask: Task<Void, Never>?
    private var wantsPlayback = false
    private var playbackRate: Float = 1
    private var outputVolume: Float = 1
    private var spectrumTapEnabled = true
    var httpDataSink: ((HTTPAudioDataChunk) -> Void)?
    var cachedChunkReader: ((Int64, Int) -> CachedAudioSlice?)?
    var sampleSink: ((AVAudioPCMBuffer) -> Void)?
    /// The three-band EQ AutoMix moves during a hand-over; flat otherwise.
    private let autoMixEqualizer = AutoMixEqualizerProcessor()
    private let autoMixEcho = AutoMixEchoProcessor()

    var hasCurrentItem: Bool { itemID != nil }
    var sourceURL: URL? { source }
    var isReady: Bool { state == .playing || state == .paused }
    var currentPlaybackTime: TimeInterval? {
        guard let player, !isSeeking, initialSeek == nil, loadContinuation == nil else { return nil }
        return finishedPosition ?? max(player.progress, 0)
    }
    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        Self.validatedDuration(player?.exactDuration, referenceDuration: referenceDuration)
    }

    /// Some external streams contain bogus packet/frame counts. Even a parser's
    /// "exact" duration must agree with the catalog before replacing its clock.
    /// Shorter media remains valid (for example a 30-second preview).
    static func validatedDuration(_ duration: TimeInterval?, referenceDuration: TimeInterval) -> TimeInterval? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        if referenceDuration.isFinite, referenceDuration > 0,
           duration > referenceDuration + max(30, referenceDuration * 0.2) {
            return nil
        }
        return duration
    }
    var rate: Float {
        get { state == .playing ? playbackRate : 0 }
        set {
            if newValue == 0 { pause() }
            else {
                playbackRate = newValue
                player?.rate = newValue
                play()
            }
        }
    }
    var volume: Float {
        get { outputVolume }
        set {
            outputVolume = newValue
            player?.volume = newValue
        }
    }

    /// - Parameter startTimeout: fails the item, as a player error would, when
    ///   no audio has started this long after loading began.
    func load(_ source: URL, identifier: Int? = nil,
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8,
              startTimeout: TimeInterval? = nil) async -> Bool {
        clear()
        let id = UUID()
        itemID = id
        if let startTimeout {
            startingID = id
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(startTimeout * 1_000_000_000))
                guard let self, self.startingID == id, self.itemID == id else { return }
                self.failStart(URLError(.timedOut), stopsPlayer: true)
            }
        }
        itemIdentifier = identifier
        self.source = source
        wantsPlayback = autoplay
        // Starting from 0 does not need an initial seek; forcing seek(to: 0)
        // tears down the freshly opened AudioFileStream and triggers a second
        // HTTP GET from byte 0 right after the first audio arrives.
        initialSeek = startAt > 0 ? startAt : nil
        isSeeking = startAt > 0
        transition(to: .loading)
        let format = await AudioPlaybackFormat.load(from: source)
        // The start deadline may have passed while the format was read.
        guard itemID == id, error == nil, !Task.isCancelled else { return false }
        let player = AudioPlayer(
            configuration: AudioPlayerConfiguration(
                bufferSizeInSeconds: max(bufferDuration, 8),
                secondsRequiredToStartPlaying: 0.3, gracePeriodAfterSeekInSeconds: 0.1,
                secondsRequiredToStartPlayingAfterBufferUnderrun:
                    AudioPlayerConfiguration.defaultSecondsRequiredAfterBufferUnderrun),
            outputFormat: format, httpDataSink: httpDataSink, cachedChunkReader: cachedChunkReader)
        self.player = player
        channelCount = format?.channelCount ?? 2
        player.volume = outputVolume
        // Stamp each event with this load (and track) at emission time, on
        // the render thread, from captured values only: by the time it lands
        // on the main queue the deck may already carry the next song, and
        // the stamp is what lets the receiver drop the stale event.
        player.onBufferEvent = { [weak self] kind in
            let event = AudioBufferEvent(kind: kind, loadID: id, trackID: identifier)
            DispatchQueue.main.async { self?.onBufferEvent?(event) }
        }
        player.setRenderGain(0, rampDuration: 0)
        player.delegate = self
        autoMixEqualizer.attach(to: player)
        autoMixEcho.attach(to: player)
        if spectrumTapEnabled, let sampleSink {
            player.frameFiltering.add(entry: "coda.spectrum") { buffer, _ in sampleSink(buffer) }
        }
        return await withCheckedContinuation { continuation in
            loadContinuation = continuation
            player.play(url: source)
        }
    }

    func play() {
        wantsPlayback = true
        #if os(iOS)
        zzTrace("deck.play playerState=\(String(describing: player?.state)) progress=\(String(describing: player?.progress))")
        #endif
        if player?.state == .stopped { seek(to: 0) }
        player?.resume()
        // resume() can fail while the system audio session is unavailable.
        // Only report playing once the underlying player accepted the resume.
        if isReady, let player, player.state != .paused { transition(to: .playing) }
    }

    /// Resumes without the restart `play()` gives a finished item.
    func resumeInPlace() {
        wantsPlayback = true
        player?.resume()
        if isReady, let player, player.state != .paused { transition(to: .playing) }
    }

    func play(atRate rate: Float) { self.rate = rate }

    /// Removes or re-installs the mainMixerNode audio tap so background playback
    /// does not allocate and copy PCM buffers on every audio render slice.
    func setSpectrumTapEnabled(_ enabled: Bool) {
        guard spectrumTapEnabled != enabled else { return }
        spectrumTapEnabled = enabled
        guard let player else { return }
        if enabled {
            if let sampleSink, !player.frameFiltering.hasEntries {
                player.frameFiltering.add(entry: "coda.spectrum") { buffer, _ in sampleSink(buffer) }
            }
        } else {
            player.frameFiltering.remove(entry: "coda.spectrum")
        }
    }

    func setAutoMixEqualizer(lowGain: Float, midGain: Float, highGain: Float) {
        autoMixEqualizer.setGains(low: lowGain, mid: midGain, high: highGain)
    }

    func resetAutoMixEqualizer() { setAutoMixEqualizer(lowGain: 0, midGain: 0, highGain: 0) }

    /// Arms the echo-out tail: tempo-synced delay plus a short reverb,
    /// both bypassed until `setAutoMixEchoWetMix` opens them.
    func prepareAutoMixEcho(delaySeconds: TimeInterval) {
        autoMixEcho.prepare(delaySeconds: delaySeconds)
    }

    func setAutoMixEchoWetMix(_ wetMix: Float) {
        autoMixEcho.setWetMix(wetMix)
    }

    func resetAutoMixEcho() { autoMixEcho.reset() }

    func pause() {
        wantsPlayback = false
        // A muted initial load or seek keeps decoding until it can settle at the requested sample.
        if !isSeeking, loadContinuation == nil {
            player?.pause()
            if hasCurrentItem { transition(to: .paused) }
        }
    }

    func seek(to seconds: TimeInterval) {
        guard let player else { initialSeek = max(seconds, 0); return }
        seekLoadingTask?.cancel()
        seekLoadingTask = nil
        isSeeking = true
        finishedPosition = nil
        player.setRenderGain(0, rampDuration: 0.010)
        if player.state == .stopped, let source {
            transition(to: .loading)
            initialSeek = max(seconds, 0)
            currentEntryID = nil
            player.play(url: source)
            return
        }
        player.seek(to: max(seconds, 0))
        player.resume()
    }

    func clear() {
        seekLoadingTask?.cancel()
        seekLoadingTask = nil
        itemID = nil
        itemIdentifier = nil
        source = nil
        finishedPosition = nil
        currentEntryID = nil
        player?.delegate = nil
        player?.onBufferEvent = nil
        player?.fadeOutAndStop()
        player = nil
        initialSeek = nil
        isSeeking = false
        wantsPlayback = false
        playbackRate = 1
        error = nil
        startingID = nil
        resetAutoMixEqualizer()
        resetAutoMixEcho()
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .idle)
    }

    private func transition(to newState: AudioPlaybackState) {
        guard state != newState else { return }
        state = newState
        onStateChanged?()
    }

    func audioPlayerDidStartPlaying(player: AudioPlayer, with entryId: AudioEntryId) {
        guard player === self.player else { return }
        currentEntryID = entryId
        guard let target = initialSeek else { return }
        initialSeek = nil
        player.seek(to: target)
    }

    func audioPlayerStateChanged(player: AudioPlayer,
                                 with newState: AudioPlayerState, previous: AudioPlayerState) {
        guard player === self.player else { return }
        switch newState {
        case .playing:
            guard initialSeek == nil, !player.isSeeking, player.state == .playing else { return }
            seekLoadingTask?.cancel()
            seekLoadingTask = nil
            let completedSeek = isSeeking
            isSeeking = false
            player.volume = outputVolume
            if wantsPlayback {
                player.setRenderGain(1, rampDuration: 0.025)
            } else {
                player.pause()
            }
            transition(to: wantsPlayback ? .playing : .paused)
            startingID = nil
            loadContinuation?.resume(returning: true)
            loadContinuation = nil
            if completedSeek { onSeekCompleted?() }
        case .bufferring, .running:
            if isSeeking, initialSeek == nil {
                seekLoadingTask?.cancel()
                seekLoadingTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, !Task.isCancelled, self.isSeeking, self.player === player else { return }
                    self.transition(to: .loading)
                }
            } else {
                transition(to: .loading)
            }
        case .paused:
            if !isSeeking {
                seekLoadingTask?.cancel()
                seekLoadingTask = nil
                transition(to: .paused)
            }
        case .ready, .stopped, .error, .disposed:
            break
        }
    }

    func audioPlayerDidFinishPlaying(player: AudioPlayer, entryId: AudioEntryId,
                                     stopReason: AudioPlayerStopReason, progress: Double, duration: Double) {
        #if os(iOS)
        zzTrace("deck.didFinish reason=\(stopReason) progress=\(progress) duration=\(duration) same=\(player === self.player) entryMatch=\(currentEntryID == entryId)")
        #endif
        guard player === self.player, currentEntryID == entryId, stopReason == .eof else { return }
        seekLoadingTask?.cancel()
        seekLoadingTask = nil
        finishedPosition = progress
        isSeeking = false
        wantsPlayback = false
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .paused)
        onEnded?()
    }
    func audioPlayerUnexpectedError(player: AudioPlayer, error: AudioPlayerError) {
        guard player === self.player else { return }
        seekLoadingTask?.cancel()
        seekLoadingTask = nil
        failStart(error, stopsPlayer: false)
    }

    /// The item cannot play: a player error, or no audio before the start deadline.
    private func failStart(_ error: Error, stopsPlayer: Bool) {
        startingID = nil
        if stopsPlayer {
            player?.delegate = nil
            player?.stop()
        }
        self.error = error
        isSeeking = false
        wantsPlayback = false
        transition(to: .paused)
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        onFailure?(error)
    }
    func audioPlayerDidFinishBuffering(player: AudioPlayer, with entryId: AudioEntryId) {}
    func audioPlayerDidCancel(player: AudioPlayer, queuedItems: [AudioEntryId]) {}
    func audioPlayerDidReadMetadata(player: AudioPlayer, metadata: [String: String]) {}
}


/// The deck's three-band hand-over EQ (MeloX `AudioEqualizerProcessor`,
/// without the user equalizer Coda does not offer).
@MainActor
final class AutoMixEqualizerProcessor {
    private var equalizer: AVAudioUnitEQ?

    func attach(to player: AudioPlayer) {
        let equalizer = AVAudioUnitEQ(numberOfBands: 3)
        for (band, frequency) in zip(equalizer.bands, [120.0, 1_500, 7_000]) {
            band.filterType = .parametric
            band.frequency = Float(frequency)
            band.bandwidth = 1.4
            band.gain = 0
            band.bypass = true
        }
        equalizer.bypass = true
        self.equalizer = equalizer
        player.attach(nodes: [equalizer])
    }

    func setGains(low: Float, mid: Float, high: Float) {
        guard let equalizer else { return }
        let gains = [low, mid, high]
        let isFlat = gains.allSatisfy { abs($0) < 0.01 }
        equalizer.bypass = isFlat
        for (band, gain) in zip(equalizer.bands, gains) {
            band.gain = gain
            band.bypass = abs(gain) < 0.01
        }
    }
}


/// Echo-out tail for AutoMix hand-overs: a tempo-synced feedback delay
/// into a short reverb, serial after the EQ in the deck's node chain.
/// Bypassed (zero wet) outside echo-out transitions, so normal playback
/// pays nothing. The wet mix is driven by the transition envelope; the
/// dry signal is pulled down by the deck gain, leaving the tail to
/// decay on the beat while the incoming track enters.
@MainActor
final class AutoMixEchoProcessor {
    private var delay: AVAudioUnitDelay?
    private var reverb: AVAudioUnitReverb?

    func attach(to player: AudioPlayer) {
        let delay = AVAudioUnitDelay()
        delay.wetDryMix = 0
        delay.feedback = 38
        delay.lowPassCutoff = 6_000
        delay.bypass = true
        let reverb = AVAudioUnitReverb()
        reverb.loadFactoryPreset(.mediumHall)
        reverb.wetDryMix = 0
        reverb.bypass = true
        self.delay = delay
        self.reverb = reverb
        player.attach(nodes: [delay, reverb])
    }

    func prepare(delaySeconds: TimeInterval) {
        guard let delay else { return }
        delay.delayTime = min(max(delaySeconds, 0.05), 2)
        delay.feedback = 38
        delay.lowPassCutoff = 6_000
    }

    func setWetMix(_ wetMix: Float) {
        let clamped = min(max(wetMix, 0), 1)
        let isOff = clamped < 0.001
        delay?.bypass = isOff
        reverb?.bypass = isOff
        // AVAudioUnitDelay/Reverb wetDryMix is 0...100 percent.
        delay?.wetDryMix = clamped * 100
        reverb?.wetDryMix = clamped * 45
    }

    func reset() { setWetMix(0) }
}
