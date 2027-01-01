import Combine
import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for scrobbling purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable {
    enum Kind: String, Codable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The player on both platforms: queue, shuffle/repeat, personal FM, URL
/// resolution, lyrics and playback history, backed by MeloX's two-deck engine
/// (`AudioPlaybackEngine`), which also runs AutoMix hand-overs.
/// High-frequency playback position, isolated so per-tick updates only
/// re-render the scrubbers/lyrics that observe it — not every view holding
/// the PlayerService.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var progress: TimeInterval = 0
}

/// A running AutoMix hand-over, for the quality badge (MeloX's 混音中 pill).
/// Isolated like `PlaybackClock`: the engine reports progress about every
/// 80 ms, and only whole-percent changes are published, so the transition
/// re-renders that badge alone rather than every view holding the player.
@MainActor
final class AutoMixTransitionStatus: ObservableObject {
    /// Whole percent, 0...100; nil while no hand-over runs.
    @Published private(set) var percent: Int?
    /// The song being mixed in.
    @Published private(set) var incomingTitle: String?

    var isActive: Bool { percent != nil }

    fileprivate func begin(incomingTitle: String) {
        self.incomingTitle = incomingTitle
        percent = 0
    }

    fileprivate func update(progress: Double) {
        guard percent != nil, progress.isFinite else { return }
        let value = Int((min(max(progress, 0), 1) * 100).rounded(.down))
        if value != percent { percent = value }
    }

    fileprivate func end() {
        if percent != nil { percent = nil }
        if incomingTitle != nil { incomingTitle = nil }
    }
}

@MainActor
final class PlayerService: ObservableObject {
    static let shared = PlayerService()

    /// Seamless same-song source switch: preload the replacement on the
    /// standby deck and crossfade at an aligned position instead of
    /// stopping the playing deck to cold-open the new source. Set to
    /// false to send every switch back down the old `loadResolvedURL`
    /// path; nothing else changes.
    static let seamlessSwitchEnabled = true

    /// Buffered seconds the incoming deck must prove ahead of the
    /// commit position before a playing seamless switch may commit.
    /// There is no `loadedTimeRanges` here: playback runs on the
    /// custom streaming player, whose decoded ring buffer reports
    /// through buffer-health events instead. The threshold matches
    /// that player's low-water close level (2 s of ring, re-reported
    /// every 0.25 s of rendering while below it, recovering at 4 s),
    /// so "no low-water report while rendering muted" is exactly
    /// "at least this much continuous audio buffered ahead". Item
    /// readiness alone proves far less: a standby deck settles paused
    /// after the post-seek grace frames (~1024 frames) with its
    /// source suspended, however slow the network behind it is.
    static let seamlessBufferThresholdSeconds: TimeInterval = 2
    /// How long the incoming deck must render muted, in sync with
    /// the still-playing old deck, without a low-water / waiting /
    /// rebuffer signal before the buffer counts as proven. One
    /// second spans several low-water re-report intervals, so a
    /// ring below the threshold cannot stay silent through it, and
    /// a ring that merely starts above the threshold but is draining
    /// (arrival below realtime) crosses it and reports inside the
    /// window. The old source plays throughout, so the proof is
    /// inaudible; it only delays the switch confirmation.
    static let seamlessBufferProofSeconds: TimeInterval = 1
    /// Longest the proof may stretch while a low-water incoming deck
    /// refills toward the recovery level (4 s) before the switch is
    /// abandoned and the old source simply keeps playing. Bounded
    /// also by the transaction deadline and the song's remaining
    /// time, whichever comes first.
    static let seamlessBufferProofMaxSeconds: TimeInterval = 6

    // MARK: - Observable state

    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track? {
        didSet {
            guard currentTrack?.id != oldValue?.id else { return }
            lyricsTimingSteps = currentTrack.map {
                UserDefaults.standard.integer(forKey: "lyrics.timing.\($0.id)")
            } ?? 0
        }
    }
    /// Positive values display lyrics earlier; integer tenths avoid rounding drift.
    @Published private(set) var lyricsTimingSteps = 0 {
        didSet {
            updateLyricsCursor(at: livePlaybackTime)
            lyricsCursor.seekRevision &+= 1
        }
    }
    var lyricsTimeOffset: TimeInterval { Double(lyricsTimingSteps) / 10 }

    func adjustLyricsTiming(by steps: Int) {
        setLyricsTiming(steps: lyricsTimingSteps + steps)
    }

    func setLyricsTiming(steps: Int) {
        guard let track = currentTrack else { return }
        lyricsTimingSteps = steps
        scheduleLyricsResync()
        let key = "lyrics.timing.\(track.id)"
        if steps == 0 { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(steps, forKey: key) }
    }
    private var playbackAccountID: Int?
    @Published private(set) var source: PlaySource = .none
    /// The Qishui feed continuation state machine (prefetch / wait / scene,
    /// retries, fallback, cooldown). In-flight batches survive track
    /// changes and seeks; only a queue/scene replacement invalidates them.
    private let qishuiLoader = QishuiFeedLoader()
    /// Mirrors of the loader's blocking state for SwiftUI. A background
    /// prefetch while songs remain sets neither, so it shows no spinner and
    /// does not turn the play/pause button into a cancel.
    @Published private var isLoadingQishuiFeed = false
    @Published private(set) var pendingQishuiScene: QishuiListeningScene?
    @Published private var fmLoadID: UUID?

    var showsPlaybackLoading: Bool {
        isLoadingQishuiFeed || fmLoadID != nil
            || (isPlaying && (trackResolution?.generation == resolveGeneration || isBuffering))
    }
    @Published private var trackResolution: (generation: Int, task: Task<Void, Never>)?
    @Published private(set) var isPlaying = false {
        didSet {
            if oldValue != isPlaying {
                PlaybackDiagnostics.note("isPlaying \(isPlaying) engine=\(engine.state) at=\(Int(progress)) "
                    + "app=\(Self.appStateName)")
                // An idle clock ticks slowly; playing must not wait for its next tick.
                if isPlaying { startClockSampling() }
            }
            updateLyricsCursor(at: livePlaybackTime); samplePlaybackReporting()
        }
    }
    @Published private(set) var isBuffering = false {
        didSet { updateLyricsCursor(at: livePlaybackTime); samplePlaybackReporting() }
    }
    @Published private(set) var duration: TimeInterval = 0
    /// The file or address playing, for its bitrate (`PlaybackBitrate`).
    private(set) var currentAudioURL: URL?
    typealias AudioQualityBadgeState = PlaybackState.AudioQualityBadge
    /// Keep the last resolved badge while the next stream is being resolved.
    @Published private(set) var audioQualityBadgeState: AudioQualityBadgeState?
    @Published private(set) var servedQishuiQualityOption: AudioQualityOption?
    /// Non-nil when the active track is playing from a local download or audio cache file.
    @Published private(set) var localAudioPlaybackKind: LocalAudioPlaybackKind?
    /// Live streaming cache progress (0...1) for the current track while downloading to cache.
    @Published private(set) var currentTrackCacheProgress: Double?
    @Published private(set) var servedQuality: String? {
        didSet {
            // A third-party stream keeps its "external source" badge; the
            // badge reads the served tier alongside it.
            if let servedQuality, !servedQuality.isEmpty, externalSource == nil {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isSwitchingAudioQuality = false
    private var isReplacingQualityStream = false
    /// The quality title of the third-party stream, with its bitrate.
    @Published private(set) var externalQualityTitle: String?
    /// Bits per second the third-party source reported, kept with its cached copy.
    private var externalBitrate: Int?
    @Published private(set) var externalSource: String? {
        didSet {
            if externalSource == nil { externalQualityTitle = nil; externalBitrate = nil }
            if externalSource != nil {
                audioQualityBadgeState = .externalSource
            } else if oldValue != nil, let servedQuality, !servedQuality.isEmpty {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    /// One-line surfaces (lock screen, mini player, artwork-page line)
    /// lead the lyrics page by 0.05s; the page itself keeps the
    /// author's timing (line 0.2s, word 0s).
    let surfaceLyricsCursor = LyricsCursor()
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published private(set) var shuffleEnabled = false {
        didSet { queueOrder = shuffleEnabled ? .shuffled : .listed }
    }
    /// The Mac menus' name for the same switch.
    @Published private(set) var queueOrder: QueueOrder = .listed

    func cycleQueueOrder() { toggleShuffle() }

    func setQueueOrder(_ order: QueueOrder) {
        guard (order == .shuffled) != shuffleEnabled else { return }
        toggleShuffle()
    }
    @Published var volume: Float = 1 {
        didSet {
            applyEffectiveVolume()
            UserDefaults.standard.set(volume, forKey: "player.volume")
        }
    }

    /// User volume times the loudness-normalization gain, capped by the
    /// engine ceiling of 1. Gain changes pass a ramp duration so the
    /// level glides instead of stepping on both AutoMix decks at once;
    /// the user's own volume changes apply immediately.
    private func applyEffectiveVolume(rampDuration: TimeInterval = 0) {
        engine.setVolume(min(volume * LoudnessNormalizer.shared.currentGain, 1),
                         rampDuration: rampDuration)
    }

    @Published private(set) var isFMMode = false
    /// The QQ listening mode FM is playing; nil is the regular FM feed.
    @Published private(set) var qqFMSceneID: String?
    @Published private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    @Published private(set) var lyrics: ParsedLyrics? {
        didSet {
            lyricsRevision &+= 1
            lyricsHaveWordTiming = lyrics?.lines.contains(where: { $0.words?.isEmpty == false }) == true
            updateLyricsCursor(at: livePlaybackTime)
        }
    }
    /// The lyric line under the playhead, for one-line surfaces (lock
    /// screen, mini player). Nil when there is nothing to show: no lyrics,
    /// an instrumental track, or before the first line starts.
    var currentLyricLineText: String? {
        guard let lyrics, !lyrics.isEmpty, !lyrics.isInstrumental,
              let index = surfaceLyricsCursor.activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return LyricSimplifiedDisplay.text(
            text, enabled: SettingsManager.shared.lyricsToSimplified)
    }

    /// Lets the lyric clock, sampled many times a second, skip comparing the whole lyrics.
    private var lyricsRevision: UInt = 0
    private var lyricsHaveWordTiming = false
    private var lyricsSettingsObservation: AnyCancellable?
    @Published private(set) var lyricsLoadFailed = false
    @Published private(set) var lyricsSource: LyricsSource = .automatic
    @Published private(set) var resolvedLyricsSource: LyricsSource?
    /// Providers whose search for the current track came back without lyrics;
    /// the lyrics source menu greys them out.
    @Published private(set) var lyricsSourcesWithoutLyrics: Set<LyricsSource> = []
    @Published private(set) var lyricsSourceLoading = false
    private var lyricsRequestID = UUID()
    @Published var activePanel: RightPanel? {
        didSet {
            if activePanel == .lyrics, clockIsActive {
                updateLyricsCursor(at: livePlaybackTime)
                startClockSampling()
            }
        }
    }
    @Published var showNowPlaying = false {
        didSet {
            if showNowPlaying, clockIsActive {
                updateLyricsCursor(at: livePlaybackTime)
                startClockSampling()
            }
        }
    }

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    // MARK: - Engine

    private let engine = AudioPlaybackEngine()
    private var lastPlaybackCheckpoint = ContinuousClock.now
    #if os(iOS)
    private let backgroundKeepAlive = BackgroundPlaybackKeepAlive()
    #endif
    /// The current wait for sound while playback is wanted: when it began, how
    /// much of it the app was awake for, and for which resolve generation.
    private var playbackStall: (generation: Int, began: ContinuousClock.Instant,
                                awake: Duration, lastTick: ContinuousClock.Instant)?
    /// Automatic restarts spent on the current song by the stall watchdog.
    private var stallRecoveries: (trackID: Int, count: Int)?
    /// Backup-source switches spent on the current song after repeated
    /// rebuffering, and when the last one started (cooldown).
    private var rebufferSwitches: (trackID: Int, count: Int, lastAt: TimeInterval)?
    private var rebufferSwitchInFlight = false

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        if let pendingSeek, engine.itemID == pendingSeek.itemID { return pendingSeek.target }
        return engine.currentPlaybackTime ?? progress
    }
    /// The seek still settling, stamped with its generation: only the
    /// completion carrying the same generation may finish it, so a late
    /// completion from an earlier seek (or a deck's own restart) cannot
    /// clear a newer seek's pending state.
    private var pendingSeek: (target: TimeInterval, itemID: UUID, generation: UInt)?
    private var seekGeneration: UInt = 0
    private var seekCompletion: (@MainActor () -> Void)?
    private var clockSampling: Task<Void, Never>?
    private var lyricsResync: Task<Void, Never>?
    private var streamCache: StreamingAudioCacheWriter?
    private var audioCacheLease: UUID?
    /// The seamless source switch in flight, if any. A seek, a track
    /// change or an engine clear nils it; the switch transaction polls
    /// it after every suspension and abandons its standby deck instead
    /// of committing under the user's newer action.
    private var pendingReplacementToken: UUID?
    private var engineInstallationID = UUID()
    private var resolveGeneration = 0
    private var lyricsLoad: (trackID: Int, generation: Int, requestID: UUID, task: Task<Void, Never>)?
    private var consecutiveFailures = 0
    /// Sources used up for the current song; shared with the iOS player.
    private let attempts = StreamAttempts()
    /// Why the current track's sources failed so far, for the final message.
    private var playbackFailure: PlaybackFailure?
    /// The external loop owns failures of the stream it is opening.
    private var openingExternalGeneration: Int?
    @Published private(set) var currentExternalSourceID: AudioSourceID?
    /// The custom source the user picked for the current song, if any.
    @Published private(set) var pinnedSource: PinnedPlaybackSource?
    /// Highest playable official quality observed when a platform downgraded or refused higher tiers.
    @Published private(set) var officialQualityCaps: [String: AudioQuality] = [:]
    /// Where the stream being loaded came from, for the song cache to record.
    private var streamOrigin = AudioCacheOrigin()
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    private var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    private var advancingAfterFailure = false
    private var reportingBitrate: Int?
    /// Each platform's own playback reporter (NetEase's play history, KuGou's CSCC upload).
    private var reportersByProvider: [MusicProvider: any PlatformPlayReporter] = [:]
    /// Each served platform's reporter, made once per platform as plugins come.
    private var platformReporters: [any PlatformPlayReporter] {
        for provider in MusicProvider.allCases where reportersByProvider[provider] == nil {
            guard let reporter = (provider.platform as? any PlatformPlaybackReporting)?.makePlayReporter() else { continue }
            reportersByProvider[provider] = reporter
        }
        return MusicProvider.allCases.compactMap { reportersByProvider[$0] }
    }
    private let cloudHistoryReporter = CloudHistoryReporter()
    /// Durable outbox wrapping platform playback reports: events persist
    /// before hand-off and queue while offline instead of being dropped
    /// by the plugin reporter's fire-and-forget send. See
    /// `PlaybackReportOutbox`; its switch restores the direct path.
    private lazy var reportOutbox: PlaybackReportOutbox = {
        let outbox = PlaybackReportOutbox()
        outbox.makeFreshReporters = { [weak self] in self?.freshPlatformReporters() ?? [] }
        outbox.currentAccountID = { AccountStore.shared.profile?.userId }
        outbox.activate()
        return outbox
    }()
    /// The playback session currently being reported, if any. Repeated
    /// start announcements for the same track (resume, seamless switch)
    /// reuse it instead of reporting duplicate starts.
    private struct ReportSession {
        let id: UUID
        let report: PlaybackReport
        let accountID: Int?
        let wasLive: Bool
    }
    private var reportSession: ReportSession?

    /// Brand-new reporter instances for outbox replay, so replayed
    /// begin/finish pairs never disturb the live reporters' state.
    private func freshPlatformReporters() -> [any PlatformPlayReporter] {
        MusicProvider.allCases.compactMap {
            ($0.platform as? any PlatformPlaybackReporting)?.makePlayReporter()
        }
    }
    private let localHistory = LocalHistoryRecorder()

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    private var offlinePlaybackLease: OfflinePlaybackLease?
    /// Whether the current song plays from its downloaded copy.
    var playsDownloadedCopy: Bool { offlinePlaybackLease != nil }
    /// The downloaded copy playing, by its record id.
    var playingDownloadID: String? { offlinePlaybackLease?.descriptor.identity.id }
    /// Whether the current song plays from its copy in the playback cache.
    var playsCachedCopy: Bool { offlinePlaybackLease == nil && audioCacheLease != nil }
    private var offlineScan: Task<Void, Never>?
    private var offlineScanID = UUID()
    private var networkState = DownloadNetworkState.unknown
    private var networkObservation: AnyCancellable?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    private var pendingAutoAdvance = false
    private var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    private let queuePrefetcher = QueuePrefetcher()
    private var prefetchObservations: Set<AnyCancellable> = []
    private var prefetchUpdateScheduled = false
    // Prefetch gate state (fix18): prefetch must not steal bandwidth from
    // the playing song. Resolve opens at 50% cached, download at 80% cached
    // or 45 s of lead over the playhead; local/cached songs open both, and
    // the lead opens resolve too so an address is ready when download opens.
    private var prefetchLowWaterClosed = false
    private var prefetchGateTrackID: Int?
    private var prefetchSeekGeneration = 0
    private var lastPrefetchSeekAt: TimeInterval?
    /// One continuous stable-playback stretch for the fallback gate. The
    /// load identity is part of it: restarting the same track (or switching
    /// its stream) is a new load and starts the stretch over, as do pause,
    /// buffering and seek, which reset it where they happen.
    private struct PrefetchFallback {
        let trackID: Int
        let seekGeneration: Int
        let loadID: UUID
        let stableSince: TimeInterval
    }
    private var prefetchFallback: PrefetchFallback?
    private var prefetchFallbackTask: Task<Void, Never>?
    private var prefetchGateLogState: String?

    private enum ResolvedURLLoadResult {
        case loaded
        /// The stream was still wanted but could not be opened.
        case failed
        case superseded
    }

    /// How a seamless source-switch attempt ended. Only `fallback`
    /// (decided before the standby deck is touched) continues into the
    /// old cold-open path; a failure after preparation keeps the old
    /// source playing rather than cold-opening anything.
    private enum SeamlessSwitchOutcome {
        case committed
        case fallback
        case failedKeepCurrent
        case superseded
    }

    /// The UI/source state a switch applies only when its replacement
    /// actually commits, so a failed preload never relabels the song
    /// that is still playing from the old source.
    private struct SeamlessSwitchState {
        let servedQuality: String?
        let qishuiQualityOption: AudioQualityOption?
        let reportingBitrate: Int?
        let externalSourceName: String?
        let externalQualityTitle: String?
        let externalBitrate: Int?
        let externalSourceID: AudioSourceID?
        let streamOrigin: AudioCacheOrigin
        let pinnedSource: PinnedPlaybackSource?
    }

    /// Shared with the replacement cache writer's callbacks, which can
    /// fire before the commit (the writer may finish caching while the
    /// standby deck is still aligning): until `committed`, they must
    /// not touch the playing deck's sink or cache-progress UI.
    @MainActor
    private final class SeamlessCommitFlag {
        var committed = false
        var writerCompletedBeforeCommit = false
        var fadeCompleted = false
        var fadeContinuation: CheckedContinuation<Void, Never>?
        var coldSwitchFinished = false
    }

    private init() {
        sleepTimer.onDeadlineReached = { [weak self] in
            PlaybackDiagnostics.note("sleep timer pause")
            self?.pause()
        }
        // Stopping after this song means no hand-over into the next one.
        sleepTimer.onStateChange = { [weak self] state in
            if state == .endOfCurrentTrack { self?.cancelAutoMixPreparation() }
        }
        // The iPad uses the system volume control; avoid a second persisted
        // gain underneath it. Other layouts retain their in-app volume control.
        #if os(iOS)
        volume = UIDevice.current.userInterfaceIdiom == .pad
            ? 1 : (UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8)
        #else
        volume = UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8
        #endif
        applyEffectiveVolume()
        LoudnessNormalizer.shared.onGainChanged = { [weak self] in
            self?.applyEffectiveVolume(rampDuration: 0.5)
        }
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off

        #if os(iOS)
        do {
            try setSessionCategory(mixing: sessionMixesWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session: \(error)")
        }
        // @Published delivers before the setting is stored; apply afterwards.
        mixSettingObservation = SettingsManager.shared.$mixWithOtherApps
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                Task { @MainActor in self?.applyMixSetting() }
            }

        loudnessSettingObservation = SettingsManager.shared.$loudnessNormalization
            .removeDuplicates().dropFirst().sink { _ in
                Task { @MainActor in LoudnessNormalizer.shared.refreshEnabled() }
            }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let position = self.engine.currentPlaybackTime ?? self.progress
                self.flushPlaybackReporting(position: position)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
                PlaybackDiagnostics.note("route change reason=\(reasonValue) outputs=\(outputs) playing=\(self.isPlaying)")
                guard reason == .oldDeviceUnavailable else { return }
                // Headphones gone: no waiting batch may start playing aloud.
                if self.isPlaying { self.pause() } else { self.qishuiLoader.notePaused() }
            }
        }
        // The media server restarted: every audio object is gone, ours too.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        }
        for (name, label) in [(UIApplication.didEnterBackgroundNotification, "background"),
                              (UIApplication.willEnterForegroundNotification, "foreground")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // An uncommitted switch prepared in the foreground
                    // must not commit unseen in the background; it is
                    // abandoned and can be re-requested on return. A
                    // committed fade is unaffected (token already spent
                    // by the takeover turn).
                    if label == "background" { self.pendingReplacementToken = nil }
                    ForegroundDiagnostics.trace("playerService \(label)") {
                        PlaybackDiagnostics.note("app \(label) playing=\(self.isPlaying) engine=\(self.engine.state) "
                            + "resolving=\(self.trackResolution != nil) at=\(Int(self.progress))")
                    }
                }
            }
        }
        #endif

        startClockSampling()

        lyricsSettingsObservation = SettingsManager.shared.$verbatimLyrics
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                // This switch changes presentation and lead time, not
                // the authored source timeline. @Published delivers before
                // the setting is stored, so use its incoming value explicitly.
                self.updateLyricsCursor(at: self.livePlaybackTime, wordByWord: enabled)
                self.lyricsCursor.seekRevision &+= 1
            }

        NowPlayingManager.shared.attach(to: self)
        #if os(iOS)
        YadaFlowPusher.shared.attach(to: self)
        #endif
        networkObservation = DownloadManager.shared.$network.removeDuplicates().sink { [weak self] network in
            self?.networkState = network
        }
        engine.onBufferEvent = { [weak self] event in self?.handleBufferEvent(event) }
        observePrefetchInputs()
        setUpAutoMix()
        setUpQishuiLoader()
        // The cache keeps its default limit until something writes to it, and
        // trims to that on every release; a cache-only session must not lose
        // songs on the way.
        if SettingsManager.shared.enableAudioCache {
            Task { try? await AudioCache.shared.enforce(maximumSizeMB: await SettingsManager.shared.effectiveAudioCacheSizeMB()) }
        }
        restoreState()
        // Restoring a paused session does not call startPlaying. Its lyrics
        // still need to load before the player is opened for the first time.
        Task { await loadCurrentLyricsIfNeeded() }
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    /// Starting a drag invalidates an uncommitted seamless switch: its
    /// alignment target no longer matches where the user is heading.
    var isScrubbing = false {
        didSet { if isScrubbing { pendingReplacementToken = nil } }
    }

    private static var appStateName: String {
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
        #else
        return NSApp?.isActive == true ? "active" : "inactive"
        #endif
    }

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false
    private var sessionMixesWithOthers = SettingsManager.shared.mixWithOtherApps
    private var mixSettingObservation: AnyCancellable?
    private var loudnessSettingObservation: AnyCancellable?

    /// The long-form policy and `mixWithOthers` cannot be combined.
    private func setSessionCategory(mixing: Bool) throws {
        try AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .default,
            policy: mixing ? .default : .longFormAudio,
            options: mixing ? .mixWithOthers : [])
    }

    private func applyMixSetting() {
        let mixing = SettingsManager.shared.mixWithOtherApps
        guard mixing != sessionMixesWithOthers else { return }
        // Changing the policy can reroute the output: stop the hardware first
        // and let the resume reactivate the session and restart the engine.
        let resumes = engine.state == .playing
        if resumes { engine.pause() }
        do {
            try setSessionCategory(mixing: mixing)
            sessionMixesWithOthers = mixing
        } catch {
            // Keep the previous behavior, and the switch in step with it.
            SettingsManager.shared.mixWithOtherApps = sessionMixesWithOthers
            ToastCenter.shared.show("无法切换播放方式，请稍后重试")
        }
        guard resumes else { return }
        engine.play()
        isPlaying = engine.state == .playing || engine.state == .loading
        NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: isPlaying ? 1 : 0)
    }


    private func handleMediaServicesReset() {
        PlaybackDiagnostics.note("media services reset playing=\(isPlaying)")
        try? setSessionCategory(mixing: sessionMixesWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard isPlaying, let track = currentTrack else { return }
        startPlaying(track, resumeAt: progress)
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        let reasonValue = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
        let wasSuspended = reasonValue == AVAudioSession.InterruptionReason.appWasSuspended.rawValue
            || (note.userInfo?["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool) == true
        PlaybackDiagnostics.note("interruption \(type == .began ? "began" : "ended") reason=\(reasonValue.map(String.init) ?? "-") "
            + "options=\(optionsValue.map(String.init) ?? "-") suspended=\(wasSuspended) playing=\(isPlaying) "
            + "engine=\(engine.state) app=\(Self.appStateName)")
        switch type {
        case .began where wasSuspended:
            // Not a new interruption: the system took the session while the
            // app was suspended, and says so once the app runs again. Playback
            // is still wanted; restart the output instead of pausing.
            guard isPlaying else { return }
            if engine.isReady {
                engine.pause()
                engine.play()
            }
        case .began:
            pendingReplacementToken = nil
            wasPlayingBeforeInterruption = isPlaying
            // A batch landing mid-interruption must not start playing.
            qishuiLoader.notePaused()
            if isPlaying {
                // Freeze decoding too, so resume can restart the hardware after
                // the system releases our audio session.
                engine.pause()
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: 0)
                persistState()
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = wasPlayingBeforeInterruption && options.contains(.shouldResume)
            wasPlayingBeforeInterruption = false
            guard shouldResume else { return }
            engine.play()
            isPlaying = engine.state == .playing || engine.state == .loading
            NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: isPlaying ? 1 : 0)
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    /// - Parameter announceStart: false only when the tap that asked for
    ///   this start was already reported where it happened, because the
    ///   tracks arrived later (a listening-mode scene finishing loading);
    ///   reporting again here would buzz a second time, detached from
    ///   any touch.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil, announceStart: Bool = true) {
        guard !tracks.isEmpty else { return }
        // Every manual start funnels through here: tapping a song in any
        // list, play-all and shuffle-play (via playShuffled). Automatic
        // advances never call this, so they stay silent.
        if announceStart { Haptics.fire(.startPlayback) }
        RunLog.info(.playback, "播放列表 \(tracks.count) 首，从 \(PlaybackDiagnostics.name(track ?? tracks[0])) 开始")
        tracks.forEach { PlatformCatalogStore.shared.restore($0) }
        if let context { recordRecent(context) }
        isFMMode = false
        queue = tracks
        self.source = source
        playNextList.removeAll()
        let startTrack = track ?? tracks[0]
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.id == startTrack.id }) ?? 0
        }
        // Reset before starting: startPlaying may already trigger a Qishui
        // prefetch for a short first batch, which a later reset would kill.
        qishuiLoader.reset()
        startPlaying(activeQueue[currentIndex])
    }

    func playShuffled(tracks: [Track], source: PlaySource, context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        if queueOrder != .shuffled {
            queueOrder = .shuffled
        }
        let startTrack = tracks.randomElement() ?? tracks[0]
        play(tracks: tracks, source: source, startAt: startTrack, context: context)
    }

    func playQishuiScene(_ scene: QishuiListeningScene) {
        // Re-tapping the scene already loading does nothing, silently.
        guard pendingQishuiScene != scene else { return }
        // The card tap is the manual start, so it is reported here, under
        // the finger. The scene's tracks only arrive with the load, and
        // that later `play` is told not to report again.
        Haptics.fire(.startPlayback)
        pause()
        let outgoing = currentTrack
        let played = QishuiPlayedMedia(track: outgoing, position: progress)
        // A scene switch is a session change: it invalidates any in-flight
        // batch from the old queue.
        qishuiLoader.startScene(scene, excluding: [outgoing].compactMap { $0 },
                                played: [played].compactMap { $0 })
    }

    /// Connects the feed loader to the queue. The loader owns the load
    /// state machine; the player only supplies queue snapshots and carries
    /// out appends, advances and toasts.
    private func setUpQishuiLoader() {
        qishuiLoader.contextProvider = { [weak self] in
            guard let self else {
                return QishuiFeedLoader.Context(activeQueue: [], currentIndex: -1, playNext: [],
                                                currentTrack: nil, progress: 0, isPlaying: false)
            }
            return QishuiFeedLoader.Context(activeQueue: activeQueue, currentIndex: currentIndex,
                                            playNext: playNextList, currentTrack: currentTrack,
                                            progress: progress, isPlaying: isPlaying)
        }
        qishuiLoader.onStateChange = { [weak self] in
            guard let self else { return }
            if isLoadingQishuiFeed != qishuiLoader.isLoading {
                isLoadingQishuiFeed = qishuiLoader.isLoading
            }
            if pendingQishuiScene != qishuiLoader.pendingScene {
                pendingQishuiScene = qishuiLoader.pendingScene
            }
        }
        qishuiLoader.onFeedState = { [weak self] state in
            guard let self else { return }
            source = source.withQishuiFeed(state)
        }
        qishuiLoader.onAppend = { [weak self] tracks in
            guard let self else { return }
            queue.append(contentsOf: tracks)
            if shuffleEnabled { shuffledQueue.append(contentsOf: tracks) }
        }
        qishuiLoader.onSettled = { [weak self] in self?.persistState() }
        qishuiLoader.onWaitingSuccess = { [weak self] waiting in
            // `autoplay` was captured when the wait began, so a batch that
            // was already prefetched and one started at the queue's end
            // behave the same.
            self?.advanceToNext(userInitiated: waiting.userInitiated, forcePlay: waiting.autoplay)
        }
        qishuiLoader.onWaitingFailure = { [weak self] waiting, message in
            guard let self else { return }
            if waiting.drained {
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: 0)
            }
            ToastCenter.shared.show(message)
        }
        qishuiLoader.onWaitTimeout = { waiting in
            if waiting.drained {
                ToastCenter.shared.show(String(localized: "汽水推荐加载超时，可稍后重试"))
            }
        }
        qishuiLoader.onBackgroundSuccess = { [weak self] in self?.checkQishuiPrefetch() }
        qishuiLoader.onSceneSuccess = { [weak self] tracks, state in
            guard let self else { return }
            guard !tracks.isEmpty else {
                ToastCenter.shared.show(String(localized: "此场景暂无推荐歌曲"))
                return
            }
            play(tracks: tracks, source: .qishuiFeed(state, playlistID: nil), announceStart: false)
        }
        qishuiLoader.onSceneFailure = { message in
            ToastCenter.shared.show(message)
        }
    }

    func playTrack(_ track: Track) {
        Haptics.fire(.startPlayback)
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track)
        if playNow || currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放"))
            checkQishuiPrefetch()
        }
    }

    /// Play a track right away without replacing the queue: it jumps ahead
    /// of everything queued, and playback returns to the queue after it.
    func insertAndPlay(_ track: Track) {
        PlatformCatalogStore.shared.restore(track)
        guard currentTrack != nil, !isFMMode, !usesOfflineQueue else {
            play(tracks: [track], source: .none)
            return
        }
        Haptics.fire(.startPlayback)
        playNextList.removeAll { $0.id == track.id }
        playNextList.insert(track, at: 0)
        if isPlaying {
            advanceToNext(userInitiated: true)
        } else {
            // advanceToNext only selects while paused; a tap means play.
            playNextList.removeFirst()
            startPlaying(track)
        }
    }

    func togglePlayPause() {
        Haptics.fire(.playPause)
        RunLog.info(.playback, isPlaying ? "点击暂停" : "点击播放 \(currentTrack.map(PlaybackDiagnostics.name) ?? "（无歌曲）")")
        if isLoadingQishuiFeed || fmLoadID != nil {
            pause()
            return
        }
        guard let track = currentTrack else { return }
        if !isPlaying, qishuiLoader.drained, source.qishuiFeed != nil {
            // A play press on a drained queue: the batch it waits for (or the
            // one already appended) plays, it does not merely get selected.
            advanceToNext(userInitiated: true, forcePlay: true)
            return
        }
        if isPlaying {
            pause()
            return
        } else if !engine.hasCurrentItem {
            zzTrace("toggle restart resumeAt=\(progress)")
            // Restored session: re-resolve the source.
            startPlaying(track, resumeAt: progress)
            return
        } else {
            engine.play()
            zzTrace("toggle engine.play state=\(engine.state) t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
            isPlaying = engine.state == .playing || engine.state == .loading
            if isPlaying { scrobbleStartIfNeeded() }
        }
        // Resuming near the end of a Qishui queue re-checks the background
        // prefetch (an in-flight batch was never cancelled by the pause).
        checkQishuiPrefetch()
        NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: isPlaying ? 1 : 0)
    }

    func pause() {
        // An uncommitted seamless switch does not survive a pause; the
        // transaction sees the nil token and drops its standby deck.
        pendingReplacementToken = nil
        if isPlaying { RunLog.info(.playback, "暂停 \(currentTrack?.id ?? 0) at=\(Int(progress))") }
        fmLoadID = nil
        // Pausing abandons a scene start / waiting autoplay, but an
        // in-flight batch keeps loading in the background.
        qishuiLoader.notePaused()
        if let resolution = trackResolution, resolution.generation == resolveGeneration {
            resolveGeneration += 1
            resolution.task.cancel()
            trackResolution = nil
            clearEngine()
            releaseCurrentPlaybackResources()
        }
        engine.pause()
        isPlaying = false
        AudioSpectrum.shared.reset()
        NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: 0)
        persistState()
    }

    func next() {
        Haptics.fire(.skip)
        RunLog.info(.playback, "下一首（当前 \(currentTrack?.id ?? 0)）")
        advanceToNext(userInitiated: true)
    }

    func previous() {
        Haptics.fire(.skip)
        RunLog.info(.playback, "上一首（当前 \(currentTrack?.id ?? 0)）")
        guard let idx = PlaybackAdvancePlan.previousIndex(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            isFM: isFMMode, repeatMode: repeatMode) else { return }
        currentIndex = idx
        if isPlaying {
            startPlaying(activeQueue[idx])
        } else {
            selectPausedTrack(activeQueue[idx])
        }
    }

    /// Recomputes the current lyric line, publishing only on a change.
    /// Uses the same media-time basis as karaoke word highlighting.
    private func updateLyricsCursor(at seconds: TimeInterval, wordByWord: Bool? = nil) {
        let wordTimed = (wordByWord ?? SettingsManager.shared.verbatimLyrics) && lyricsHaveWordTiming
        let playing = isPlaying && !isBuffering && pendingSeek == nil
        lyricsCursor.synchronize(lyrics: lyrics, revision: lyricsRevision, at: seconds, playing: playing,
            rate: Double(engine.rate), duration: duration, advanceTime: wordTimed ? 0 : 0.2, timeOffset: lyricsTimeOffset)
        surfaceLyricsCursor.synchronize(lyrics: lyrics, revision: lyricsRevision, at: seconds, playing: playing,
            rate: Double(engine.rate), duration: duration, advanceTime: wordTimed ? 0.05 : 0.25, timeOffset: lyricsTimeOffset)
    }

    /// After a user adjustment (progress, lyrics timing/source, audio quality),
    /// wait until the engine is actually rendering again, then re-anchor the
    /// lyrics to its media time. A few follow-up checks catch a stream that
    /// settles late; they only redraw when the lyric clock has drifted.
    private func scheduleLyricsResync() {
        lyricsResync?.cancel()
        lyricsResync = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                guard !Task.isCancelled, let self else { return }
                if self.pendingSeek == nil, !self.isBuffering, !self.isScrubbing,
                   self.engine.currentPlaybackTime != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            for (index, delay) in [0, 400, 1200, 3000].enumerated() {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self else { return }
                self.resyncLyricsToPlayback(force: index == 0)
            }
        }
    }

    private func resyncLyricsToPlayback(force: Bool) {
        guard !isScrubbing, pendingSeek == nil, !isBuffering,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        let drift = abs(lyricsCursor.playbackTime - lyricsTimeOffset - seconds)
        progress = seconds
        updateLyricsCursor(at: seconds)
        if force || drift > 0.12 {
            zzTrace("lyricsResync t=\(seconds) drift=\(drift) force=\(force)")
            lyricsCursor.seekRevision &+= 1
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
    }

    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        RunLog.info(.playback, "跳转 \(currentTrack?.id ?? 0) \(Int(progress))s → \(Int(seconds))s")
        guard seconds.isFinite else { return }
        // A seek invalidates a seamless switch still aligning its
        // standby deck (its target position is meaningless now); the
        // transaction notices the token and drops the standby deck.
        // `cancelAutoMix` below clears that deck either way.
        pendingReplacementToken = nil
        scheduleLyricsResync()
        // A seek cancels the skip/scene intent, never the in-flight batch;
        // the prefetch is re-checked below so seeking inside the last song
        // stays a background load instead of degrading to a blocking one.
        qishuiLoader.noteSeek()
        cloudHistoryReporter.discontinuity()
        localHistory.discontinuity()
        for reporter in platformReporters { reporter.willSeek(position: engine.currentPlaybackTime ?? progress) }
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        zzTrace("seek target=\(target) item=\(engine.itemID != nil) state=\(engine.state) progress=\(progress)")
        progress = target
        guard let itemID = engine.itemID else {
            updateLyricsCursor(at: target)
            lyricsCursor.seekRevision &+= 1
            persistState()
            checkQishuiPrefetch()
            completion?()
            return
        }
        seekCompletion?()
        cancelAutoMix()
        prefetchSeekGeneration += 1
        // A seek (repeat-one's restart included) does not carry the old
        // position's low-water closure or stable-playback stretch with it.
        prefetchLowWaterClosed = false
        lastPrefetchSeekAt = ProcessInfo.processInfo.systemUptime
        resetPrefetchFallback()
        scheduleUpdatePrefetch()
        seekGeneration &+= 1
        pendingSeek = (target, itemID, seekGeneration)
        seekCompletion = completion
        engine.seek(to: target, generation: seekGeneration)
        updateLyricsCursor(at: target)
        lyricsCursor.seekRevision &+= 1
        NowPlayingManager.shared.updateElapsed(target, rate: 0)
        persistState()
        checkQishuiPrefetch()
    }

    /// Resolve first while the old stream keeps playing. Only swap after a
    /// usable URL arrives; the queue, lyrics and current play/pause state stay put.
    /// Pass `persistPreference: false` when switching quality for the current track
    /// only (e.g. from the Now Playing quality capsule) so global Wi-Fi/cellular
    /// quality preferences in Settings are not overwritten.
    func switchAudioQuality(to quality: AudioQuality?, alwaysHighest: Bool, persistPreference: Bool = true) async {
        await switchStream(to: quality, alwaysHighest: alwaysHighest, choice: nil, persistPreference: persistPreference)
    }

    /// Plays the current song from one source the user picked, without
    /// touching the quality preference.
    func switchSource(
        to choice: PlaybackSourceChoice,
        prefetchedStream: AudioSourceStream? = nil,
        prefetchedOfficial: SongURLData? = nil
    ) async {
        switch choice {
        case .downloaded, .cached: await switchToLocalCopy(choice)
        default:
            await switchStream(
                to: nil, alwaysHighest: true, choice: choice,
                prefetchedStream: prefetchedStream, prefetchedOfficial: prefetchedOfficial
            )
        }
    }

    func officialQualityCap(for trackID: Int, sourceID: AudioSourceID?) -> AudioQuality? {
        officialQualityCaps[officialQualityCapKey(trackID: trackID, sourceID: sourceID)]
    }

    private func officialQualityCapKey(trackID: Int, sourceID: AudioSourceID?) -> String {
        "\(offlineAccountScope ?? "anon"):\(trackID):\(sourceID?.rawValue ?? "own")"
    }

    func recordOfficialQualityCap(_ cap: AudioQuality, for trackID: Int, sourceID: AudioSourceID?) {
        let key = officialQualityCapKey(trackID: trackID, sourceID: sourceID)
        if let existing = officialQualityCaps[key],
           DownloadSourceSearch.rank(existing) <= DownloadSourceSearch.rank(cap) {
            return
        }
        officialQualityCaps[key] = cap
    }

    /// Moves the current song onto its downloaded or cached file at the same
    /// position. Needs no network; a file that fails to open takes the
    /// ordinary failure path, which loads the song again without local copies.
    private func switchToLocalCopy(_ choice: PlaybackSourceChoice) async {
        guard !isSwitchingAudioQuality, let track = currentTrack else { return }
        var generation = resolveGeneration
        isSwitchingAudioQuality = true
        defer { isSwitchingAudioQuality = false }
        var offlineLease: OfflinePlaybackLease?
        var cached: (entry: AudioCacheEntry, lease: UUID)?
        switch choice {
        case .downloaded(let id):
            offlineLease = try? await OfflineStore.shared.acquire(id: id)
        case .cached:
            if let entry = try? await AudioCache.shared.fallbackEntry(for: track.id) {
                cached = (entry, await AudioCache.shared.retain(entry))
            }
        default:
            return
        }
        guard generation == resolveGeneration, currentTrack?.id == track.id,
              let url = offlineLease?.url ?? cached?.entry.fileURL else {
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            if let cached { releaseAudioCacheLease(cached.lease) }
            if generation == resolveGeneration, currentTrack?.id == track.id {
                ToastCenter.shared.show(String(localized: "本地文件已不可用"))
            }
            return
        }
        // The load still in flight is superseded by the chosen file.
        if !engine.hasCurrentItem || isBuffering {
            resolveGeneration &+= 1
            generation = resolveGeneration
        }
        let position = livePlaybackTime
        progress = position
        pinnedSource = nil
        currentExternalSourceID = nil
        servedQishuiQualityOption = nil
        isTrial = false
        let reported = offlineLease?.descriptor.identity.quality ?? cached?.entry.metadata.servedQuality
        servedQuality = AudioQualityCheck.localLevel(url: url, reported: reported)
        if let cached, case .external(let name) = cached.entry.metadata.source {
            externalSource = name
            externalQualityTitle = cachedQualityTitle(cached.entry, track: track)
            externalBitrate = cached.entry.metadata.servedBitrate
            reportingBitrate = externalBitrate.map { $0 / 1000 }
        } else {
            externalSource = nil
            reportingBitrate = nil
        }
        AudioSpectrum.shared.beginPreparing()
        let loaded = await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                                durationMS: offlineLease.map { Int($0.descriptor.duration * 1000) },
                                                cacheLease: cached?.lease, offlineLease: offlineLease,
                                                resumeAt: position)
        guard generation == resolveGeneration, currentTrack?.id == track.id, case .loaded = loaded else { return }
        scheduleLyricsResync()
        persistState()
        let quality = servedQuality.flatMap(AudioQuality.init(rawValue:))
            .map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        ToastCenter.shared.show(offlineLease != nil
            ? String(localized: "已切换到已下载的文件（\(quality)）")
            : String(localized: "已切换到已缓存的文件（\(quality)）"))
    }

    /// Moves the current song onto a specific locally downloaded or cached quality
    /// copy without touching global quality preferences. Returns true if switched.
    private func switchToLocalQualityIfAvailable(_ quality: AudioQuality, for track: Track) async -> Bool {
        var offlineLease: OfflinePlaybackLease?
        var cached: (entry: AudioCacheEntry, lease: UUID)?
        offlineLease = try? await OfflineStore.shared.acquire(
            accountScope: DownloadManager.scope,
            trackID: track.id,
            preferredQuality: quality.rawValue,
            accepts: { $0 == quality.rawValue }
        )
        if offlineLease == nil, SettingsManager.shared.enableAudioCache,
           let entry = try? await AudioCache.shared.entry(for: track.id, quality: quality) {
            cached = (entry, await AudioCache.shared.retain(entry))
        }
        guard let url = offlineLease?.url ?? cached?.entry.fileURL else { return false }
        var generation = resolveGeneration
        guard currentTrack?.id == track.id else {
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            if let cached { releaseAudioCacheLease(cached.lease) }
            return false
        }
        if !engine.hasCurrentItem || isBuffering {
            resolveGeneration &+= 1
            generation = resolveGeneration
        }
        let position = livePlaybackTime
        progress = position
        pinnedSource = nil
        currentExternalSourceID = nil
        servedQishuiQualityOption = nil
        isTrial = false
        let reported = offlineLease?.descriptor.identity.quality ?? cached?.entry.metadata.servedQuality
        servedQuality = AudioQualityCheck.localLevel(url: url, reported: reported)
        if let cached, case .external(let name) = cached.entry.metadata.source {
            externalSource = name
            externalQualityTitle = cachedQualityTitle(cached.entry, track: track)
            externalBitrate = cached.entry.metadata.servedBitrate
            reportingBitrate = externalBitrate.map { $0 / 1000 }
        } else {
            externalSource = nil
            externalQualityTitle = nil
            externalBitrate = nil
            reportingBitrate = nil
        }
        AudioSpectrum.shared.beginPreparing()
        let loaded = await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                                durationMS: offlineLease.map { Int($0.descriptor.duration * 1000) },
                                                cacheLease: cached?.lease, offlineLease: offlineLease,
                                                resumeAt: position)
        guard generation == resolveGeneration, currentTrack?.id == track.id, case .loaded = loaded else { return true }
        scheduleLyricsResync()
        persistState()
        let qualityName = servedQuality.flatMap(AudioQuality.init(rawValue:))
            .map { AudioQualityOption.unifiedTitle(quality: $0) } ?? quality.displayName
        ToastCenter.shared.show(offlineLease != nil
            ? String(localized: "已切换到已下载的文件（\(qualityName)）")
            : String(localized: "已切换到已缓存的文件（\(qualityName)）"))
        return true
    }

    /// The source and tier a switch asks, when it is not the platform's own
    /// stream: a chosen platform, or the source serving a gray track.
    private func replacementTarget(_ choice: PlaybackSourceChoice?, quality: AudioQuality? = nil) -> (AudioSourceID, AudioQuality)? {
        let settings = SettingsManager.shared
        switch choice {
        case .platform(let id, let quality)?: return (id, quality)
        case nil:
            guard let id = currentExternalSourceID ?? (settings.playbackSourceMode == .custom ? .custom : nil) else { return nil }
            return (id, quality ?? settings.preferredPlaybackQuality)
        default: return nil
        }
    }

    private func switchStream(to quality: AudioQuality?, alwaysHighest: Bool, choice: PlaybackSourceChoice?,
                              persistPreference: Bool = true,
                              prefetchedStream: AudioSourceStream? = nil,
                              prefetchedOfficial: SongURLData? = nil) async {
        guard !isSwitchingAudioQuality else { return }
        let settings = SettingsManager.shared
        if choice == nil, persistPreference {
            settings.alwaysHighestAudioQuality = alwaysHighest
            if let quality { settings.audioQuality = quality }
        }
        guard let track = currentTrack else { return }
        if choice == nil, !persistPreference, let quality {
            isSwitchingAudioQuality = true
            let switchedLocally = await switchToLocalQualityIfAvailable(quality, for: track)
            isSwitchingAudioQuality = false
            if switchedLocally { return }
        }
        guard networkState.connected else {
            if choice != nil {
                ToastCenter.shared.show(String(localized: "联网后才能切换音源"))
            } else if persistPreference {
                ToastCenter.shared.show(String(localized: "音质偏好已保存，联网播放时生效"))
            } else {
                ToastCenter.shared.show(String(localized: "联网后才能切换音质"))
            }
            return
        }
        // A chosen source may replace a song that is still loading or stuck
        // buffering, which is when it is needed most; a preference change
        // waits for the next load.
        let replacesLoading = !engine.hasCurrentItem || isBuffering
        guard choice != nil || !replacesLoading else {
            ToastCenter.shared.show(persistPreference
                ? String(localized: "音质偏好已保存，下次载入时生效")
                : String(localized: "正在加载中，请稍后再切换音质"))
            return
        }
        var generation = resolveGeneration
        let scope = offlineAccountScope
        isSwitchingAudioQuality = true
        defer { isSwitchingAudioQuality = false }
        // The tier this switch is after, for the auto-retry below: the
        // capsule path (`persistPreference: false`) never writes it to
        // Settings, so `QualityRace.Goal.current` would race for the
        // wrong tier.
        let switchGoal = QualityRace.Goal(
            wanted: quality ?? settings.preferredPlaybackQuality,
            strict: !alwaysHighest, spatial: settings.preferSpatialAudio)
        do {
            var url: URL
            let served: String?
            var qishuiOption: AudioQualityOption?
            var bitrate: Int?
            var durationMS: Int?
            var trial = false
            var external: ResolvedAudioSource?
            if case .custom(let pin)? = choice {
                let resolved: ResolvedAudioSource
                do {
                    resolved = try await CustomAudioSource.resolve(track: track, pin: pin)
                } catch is CancellationError {
                    return
                } catch {
                    guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                    ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(PlaybackFailure.describe(error))"))
                    return
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                url = resolved.url
                served = resolved.quality?.rawValue
                external = resolved
            } else if let (sourceID, wanted) = replacementTarget(choice, quality: quality) {
                // Reuse the stream already resolved by the source-switcher probe
                // so switching to another official platform doesn't re-search from scratch.
                if case .platform = choice, let prefetchedStream {
                    let resolved = ResolvedAudioSource(id: sourceID, stream: prefetchedStream)
                    url = resolved.url
                    served = resolved.quality?.rawValue
                    external = resolved
                } else {
                    // A gray track switches tiers on the source that is serving
                    // it; a chosen platform is asked for the chosen tier.
                    let resolution = await AudioSourceResolver.resolve(track, source: sourceID, quality: wanted)
                    guard !Task.isCancelled, generation == resolveGeneration,
                          currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                    guard let resolved = resolution.source else {
                        if choice == nil,
                           await retrySeamlessSwitchWithOtherSources(
                               track, generation: generation, scope: scope,
                               goal: switchGoal, failedExternal: nil,
                               failedSourceID: sourceID) {
                            return
                        }
                        if choice != nil {
                            let reason = resolution.failures.first?.reason ?? String(localized: "没有找到这首歌")
                            ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(reason)"))
                        } else {
                            ToastCenter.shared.show("当前音源暂不支持此音质，继续原音质播放")
                        }
                        return
                    }
                    url = resolved.url
                    served = resolved.quality?.rawValue
                    external = resolved
                }
            } else {
                let result: SongURLData?
                let requestedQuality = quality ?? settings.audioQuality
                if case .official(let level)? = choice {
                    if let prefetchedOfficial, prefetchedOfficial.url?.isEmpty == false {
                        result = prefetchedOfficial
                    } else {
                        result = try await MusicLibrary.songURL(ids: [track.id], level: level.rawValue).first
                    }
                } else if alwaysHighest {
                    result = try await MusicLibrary.preferredSongURL(id: track.id,
                        quality: settings.preferredPlaybackQuality, alwaysHighest: true)
                } else {
                    result = try await MusicLibrary.songURL(ids: [track.id], level: requestedQuality.rawValue).first
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                guard let data = result, let address = data.url,
                      let platformURL = track.playbackURL(address) else {
                    if !alwaysHighest,
                       let currentActual = servedQuality.flatMap(AudioQuality.init(rawValue:)),
                       DownloadSourceSearch.rank(requestedQuality) > DownloadSourceSearch.rank(currentActual) {
                        recordOfficialQualityCap(currentActual, for: track.id, sourceID: nil)
                    }
                    if choice == nil,
                       await retrySeamlessSwitchWithOtherSources(
                           track, generation: generation, scope: scope,
                           goal: switchGoal, failedExternal: nil) {
                        return
                    }
                    ToastCenter.shared.show("当前歌曲或账号暂不支持此音质，继续原音质播放")
                    return
                }
                guard data.freeTrialInfo == nil || isTrial else {
                    if !alwaysHighest,
                       let currentActual = servedQuality.flatMap(AudioQuality.init(rawValue:)),
                       DownloadSourceSearch.rank(requestedQuality) > DownloadSourceSearch.rank(currentActual) {
                        recordOfficialQualityCap(currentActual, for: track.id, sourceID: nil)
                    }
                    if choice == nil,
                       await retrySeamlessSwitchWithOtherSources(
                           track, generation: generation, scope: scope,
                           goal: switchGoal, failedExternal: nil) {
                        return
                    }
                    ToastCenter.shared.show("此音质仅可试听，继续原音质完整播放")
                    return
                }
                url = platformURL
                served = data.resolvedAudioQuality?.rawValue ?? data.level
                qishuiOption = track.platformSong?.source == .qishui ? data.qishuiQualityOption : nil
                bitrate = data.br > 0 ? data.br / 1000 : nil
                durationMS = data.time
                trial = data.freeTrialInfo != nil
            }
            let actual = served.flatMap(AudioQuality.init(rawValue:))
            if let actual, !alwaysHighest, let requested = quality,
               DownloadSourceSearch.rank(actual) < DownloadSourceSearch.rank(requested),
               external == nil || external?.id != .custom {
                recordOfficialQualityCap(actual, for: track.id, sourceID: external?.id)
            }
            if choice == nil || external == nil, let served, served == servedQuality,
               external?.id == currentExternalSourceID, trial == isTrial {
                if choice != nil { pinnedSource = nil; return }
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
                return
            }
            if ContentDecryption.isEncrypted(url) {
                do {
                    url = try await ContentDecryption.prepareForPlayback(url)
                    if var ext = external {
                        ext.url = url
                        external = ext
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                    ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(PlaybackFailure.describe(error))"))
                    return
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
            }
            // The load still in flight is superseded by the chosen source.
            if replacesLoading {
                resolveGeneration &+= 1
                generation = resolveGeneration
            }
            // Seamless first: preload the replacement on the standby
            // deck while this source keeps playing, then crossfade at
            // an aligned position. Only a `fallback` verdict (decided
            // before anything is touched) continues into the cold-open
            // path below; a preload/alignment failure keeps the current
            // source playing and says so, instead of stopping it to
            // cold-open either source.
            var seamlessPinned: PinnedPlaybackSource?
            if case .custom(let pin)? = choice {
                seamlessPinned = PinnedPlaybackSource(trackID: track.id, pin: pin)
            } else {
                seamlessPinned = external?.pin.map {
                    PinnedPlaybackSource(trackID: track.id, pin: $0)
                }
            }
            let seamlessState = SeamlessSwitchState(
                servedQuality: served,
                qishuiQualityOption: qishuiOption,
                reportingBitrate: external?.bitrate.map { $0 / 1000 } ?? bitrate,
                externalSourceName: external?.displayName,
                externalQualityTitle: external?.title,
                externalBitrate: external?.bitrate,
                externalSourceID: external?.id,
                streamOrigin: AudioCacheOrigin(sourceID: external?.id, pin: external?.pin),
                pinnedSource: seamlessPinned)
            switch await installResolvedAssetSeamless(
                track, url: url, durationMS: durationMS,
                generation: generation, scope: scope,
                replacesLoading: replacesLoading, trial: trial,
                state: seamlessState) {
            case .committed:
                guard generation == resolveGeneration,
                      currentTrack?.id == track.id else { return }
                if choice != nil {
                    ToastCenter.shared.show(
                        PlaybackSourceChoice.switchedMessage(
                            external: external, served: actual))
                }
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
                return
            case .failedKeepCurrent:
                guard generation == resolveGeneration,
                      currentTrack?.id == track.id else { return }
                // A tier switch (no source pinned by hand) that the
                // standby deck could not carry tries the other sources
                // at the same tier while the current one keeps playing,
                // instead of just giving up on the tier.
                if choice == nil,
                   await retrySeamlessSwitchWithOtherSources(
                       track, generation: generation, scope: scope,
                       goal: switchGoal, failedExternal: external) {
                    return
                }
                guard generation == resolveGeneration,
                      currentTrack?.id == track.id else { return }
                ToastCenter.shared.show("音质切换失败，继续原音源")
                return
            case .superseded:
                return
            case .fallback:
                break
            }
            let position = livePlaybackTime
            let previousURL = engine.sourceURL
            let previousQuality = servedQuality
            let previousQishuiQualityOption = servedQishuiQualityOption
            let previousBitrate = reportingBitrate
            let previousDuration = duration
            let previousTrial = isTrial
            let previousExternal = externalSource
            let previousExternalTitle = externalQualityTitle
            let previousExternalBitrate = externalBitrate
            let previousSourceID = currentExternalSourceID
            let previousStreamOrigin = streamOrigin
            let previousLocalKind = localAudioPlaybackKind
            // Hold a file lease until the replacement succeeds, so a cache trim
            // cannot remove the rollback file while the new stream is buffering.
            let previousCacheLease = audioCacheLease
            let previousOfflineLease = offlinePlaybackLease
            audioCacheLease = nil
            offlinePlaybackLease = nil
            var transferredPreviousLeases = false
            // Cold-switch watchdog: each load has its own 12 s start
            // timeout, but a rollback load can hang past it (observed
            // in background), leaving the switching spinner up
            // forever. Bound the whole cold path at 20 s: abandon,
            // restore the old source's displayed state, clear the
            // engine so a late load cannot start playing, and end
            // the spinner. The abandoned flow's generation guard
            // makes it return without touching state again.
            var coldFlag = SeamlessCommitFlag()
            let coldStartedAt = Date()
            // Armed once for the cold load and again for the
            // auto-retry + rollback below, so each leg gets its own
            // 20 s bound instead of the retry inheriting a nearly
            // spent one.
            func armColdWatchdog() {
                let flag = SeamlessCommitFlag()
                coldFlag = flag
                Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard let self, !flag.coldSwitchFinished,
                      generation == self.resolveGeneration,
                      self.currentTrack?.id == track.id else { return }
                RunLog.warning(.playback, "切音质冷切换超时 track=\(track.id) "
                    + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(coldStartedAt)))s "
                    + "servedQuality=\(served ?? "nil") previousQuality=\(previousQuality ?? "nil")")
                self.resolveGeneration &+= 1
                self.clearEngine()
                self.servedQuality = previousQuality
                self.servedQishuiQualityOption = previousQishuiQualityOption
                self.reportingBitrate = previousBitrate
                self.duration = previousDuration
                self.isTrial = previousTrial
                self.externalSource = previousExternal
                self.externalQualityTitle = previousExternalTitle
                self.externalBitrate = previousExternalBitrate
                self.currentExternalSourceID = previousSourceID
                self.streamOrigin = previousStreamOrigin
                self.localAudioPlaybackKind = previousLocalKind
                self.isReplacingQualityStream = false
                self.isSwitchingAudioQuality = false
                ToastCenter.shared.show("音质切换超时，请重试播放")
                }
            }
            armColdWatchdog()
            defer {
                coldFlag.coldSwitchFinished = true
                isReplacingQualityStream = false
                if !transferredPreviousLeases {
                    if let previousCacheLease { releaseAudioCacheLease(previousCacheLease) }
                    if let previousOfflineLease {
                        Task { try? await OfflineStore.shared.release(previousOfflineLease) }
                    }
                }
            }
            isReplacingQualityStream = true
            progress = position
            servedQuality = served
            servedQishuiQualityOption = qishuiOption
            reportingBitrate = bitrate
            isTrial = trial
            externalSource = external?.displayName
            externalQualityTitle = external?.title
            externalBitrate = external?.bitrate
            if let external { reportingBitrate = external.bitrate.map { $0 / 1000 } }
            currentExternalSourceID = external?.id
            streamOrigin = AudioCacheOrigin(sourceID: external?.id, pin: external?.pin)
            AudioSpectrum.shared.beginPreparing()
            let loaded = await loadResolvedURL(track, url: url, durationMS: durationMS,
                generation: generation, resumeAt: position)
            guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
            RunLog.info(.playback, "切音质冷切换结果 track=\(track.id) "
                + "loaded=\(loaded == .loaded) servedQuality=\(served ?? "nil") "
                + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(coldStartedAt)))s")
            if case .loaded = loaded {
                scheduleLyricsResync()
                persistState()
                if case .custom(let pin)? = choice {
                    pinnedSource = PinnedPlaybackSource(trackID: track.id, pin: pin)
                } else {
                    pinnedSource = external?.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
                }
                if choice != nil { ToastCenter.shared.show(PlaybackSourceChoice.switchedMessage(external: external, served: actual)) }
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
            } else if let previousURL {
                // A tier switch whose cold load failed races the other
                // sources at the same tier before rolling back: the
                // failed source is excluded, local copies are skipped
                // (playing one would silently drop the tier), and an
                // all-sources failure falls through to the rollback
                // below instead of skipping the song.
                if choice == nil {
                    await excludeFailedSwitchSource(external, track: track)
                    guard generation == resolveGeneration,
                          currentTrack?.id == track.id else { return }
                    coldFlag.coldSwitchFinished = true
                    armColdWatchdog()
                    ToastCenter.shared.show(String(localized: "该音源暂时无法播放，正在查找其他音源"))
                    if await resolveAndLoad(track, generation: generation,
                                            skipsLocalCopies: true, resumeAt: position,
                                            goalOverride: switchGoal,
                                            rollbackOnFailure: true) {
                        guard generation == resolveGeneration,
                              currentTrack?.id == track.id else { return }
                        if currentExternalSourceID == nil { pinnedSource = nil }
                        scheduleLyricsResync()
                        persistState()
                        let actualName = externalSource ?? String(localized: "官方音源")
                        let actualQuality = servedQuality
                            .flatMap(AudioQuality.init(rawValue:))?.displayName
                            ?? String(localized: "未知音质")
                        ToastCenter.shared.show(String(
                            localized: "已自动切换到\(actualName)（\(actualQuality)）"))
                        return
                    }
                    guard generation == resolveGeneration,
                          currentTrack?.id == track.id else { return }
                }
                servedQuality = previousQuality
                servedQishuiQualityOption = previousQishuiQualityOption
                reportingBitrate = previousBitrate
                duration = previousDuration
                NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
                isTrial = previousTrial
                externalSource = previousExternal
                externalQualityTitle = previousExternalTitle
                externalBitrate = previousExternalBitrate
                currentExternalSourceID = previousSourceID
                // The cache origin and local-copy kind belong to the
                // restored source too: leaving the new source's origin
                // behind would mislabel the old stream's cache entry,
                // and the rollback install only re-derives the local
                // kind from leases (a writer-completed cache copy has
                // none), so restore both verbatim.
                streamOrigin = previousStreamOrigin
                transferredPreviousLeases = true
                let restored = await installResolvedAsset(AVURLAsset(url: previousURL), for: track,
                    generation: generation, durationMS: nil,
                    remoteURL: previousURL.isFileURL ? nil : previousURL,
                    cacheLease: previousCacheLease, offlineLease: previousOfflineLease,
                    resumeAt: position)
                guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                RunLog.info(.playback, "切音质冷切换回滚结果 track=\(track.id) "
                    + "loaded=\(restored == .loaded) previousQuality=\(previousQuality ?? "nil") "
                    + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(coldStartedAt)))s")
                if case .loaded = restored {
                    localAudioPlaybackKind = previousLocalKind
                    scheduleLyricsResync()
                    ToastCenter.shared.show("音质切换失败，已恢复原音源")
                } else {
                    ToastCenter.shared.show("音质切换失败，请重试播放")
                }
            } else if replacesLoading {
                // Nothing played before: look for a source again from here.
                ToastCenter.shared.show(String(localized: "该音源暂时无法播放，正在查找其他音源"))
                await resolveAndLoad(track, generation: generation, resumeAt: position)
            } else {
                // No previous address to roll back to: at least put the
                // displayed source/quality back, so the badge and the
                // source checkmark do not claim the new source is
                // playing when its load just failed.
                servedQuality = previousQuality
                servedQishuiQualityOption = previousQishuiQualityOption
                reportingBitrate = previousBitrate
                duration = previousDuration
                isTrial = previousTrial
                externalSource = previousExternal
                externalQualityTitle = previousExternalTitle
                externalBitrate = previousExternalBitrate
                currentExternalSourceID = previousSourceID
                streamOrigin = previousStreamOrigin
                localAudioPlaybackKind = previousLocalKind
                ToastCenter.shared.show("音质切换失败，请重试播放")
            }
        } catch is CancellationError { return }
        catch {
            guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
            ToastCenter.shared.show("音质切换失败，继续原音质播放")
        }
    }

    /// Rules the source a manual tier switch just failed on out of the
    /// auto-retry race, so the race cannot hand the same dead stream
    /// back. An external source goes through the ordinary stream-
    /// failure bookkeeping (a custom pin is marked unplayable for this
    /// song, other scripts stay available); the official stream rules
    /// the track's own platform out, which is how the race knows not
    /// to ask it again.
    private func excludeFailedSwitchSource(_ external: ResolvedAudioSource?,
                                           sourceID: AudioSourceID? = nil,
                                           track: Track) async {
        if let external {
            await attempts.streamFailed(external.id, pin: external.pin,
                                        track: track, error: engine.error)
        } else if let sourceID {
            attempts.resolved([sourceID])
        } else if let ownID = AudioSourceID(platform: track.provider) {
            attempts.resolved([ownID])
        }
    }

    /// After a seamless tier switch proved the chosen source cannot
    /// carry the song: race the other sources at the same tier and
    /// seamless-preload the winner, up to three candidates, while the
    /// current source keeps playing untouched. Only a candidate above
    /// the tier already playing is worth moving to — the race picked
    /// its best, so an equal-or-lower answer ends the retry — and the
    /// toast names the actual source and tier that landed, never a
    /// silent downgrade. Returns true when the caller should stop
    /// (committed, or superseded); false keeps the old failure toast.
    private func retrySeamlessSwitchWithOtherSources(
        _ track: Track, generation: Int, scope: String?,
        goal: QualityRace.Goal,
        failedExternal: ResolvedAudioSource?,
        failedSourceID: AudioSourceID? = nil) async -> Bool {
        await excludeFailedSwitchSource(failedExternal, sourceID: failedSourceID,
                                        track: track)
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              scope == offlineAccountScope else { return true }
        ToastCenter.shared.show(String(localized: "该音源暂时无法播放，正在查找其他音源"))
        let currentRank = AudioCache.rank(servedQuality)
        for _ in 0..<3 {
            let resolution = await PlaybackSourceResolver.resolve(
                track, excluding: attempts.excluded, goalOverride: goal)
            guard generation == resolveGeneration,
                  currentTrack?.id == track.id,
                  scope == offlineAccountScope else { return true }
            attempts.resolved(resolution.attemptedSources)
            guard let url = resolution.url, !resolution.isTrial,
                  url != engine.sourceURL else { break }
            let candidate = resolution.external
            let candidateServed = candidate?.quality?.rawValue
                ?? resolution.data?.resolvedAudioQuality?.rawValue
                ?? resolution.data?.level
            guard AudioCache.rank(candidateServed) > currentRank else { break }
            let state = SeamlessSwitchState(
                servedQuality: candidateServed,
                qishuiQualityOption: candidate == nil
                    && track.platformSong?.source == .qishui
                    ? resolution.data?.qishuiQualityOption : nil,
                reportingBitrate: candidate?.bitrate.map { $0 / 1000 }
                    ?? resolution.data.flatMap { $0.br > 0 ? $0.br / 1000 : nil },
                externalSourceName: candidate?.displayName,
                externalQualityTitle: candidate?.title,
                externalBitrate: candidate?.bitrate,
                externalSourceID: candidate?.id,
                streamOrigin: AudioCacheOrigin(sourceID: candidate?.id,
                                               pin: candidate?.pin),
                pinnedSource: candidate?.pin.map {
                    PinnedPlaybackSource(trackID: track.id, pin: $0)
                })
            switch await installResolvedAssetSeamless(
                track, url: url, durationMS: resolution.data?.time,
                generation: generation, scope: scope,
                replacesLoading: false, trial: false, state: state) {
            case .committed:
                guard generation == resolveGeneration,
                      currentTrack?.id == track.id else { return true }
                ToastCenter.shared.show(PlaybackSourceChoice.switchedMessage(
                    external: candidate,
                    served: candidateServed.flatMap(AudioQuality.init(rawValue:))))
                return true
            case .failedKeepCurrent:
                await excludeFailedSwitchSource(candidate, track: track)
                guard generation == resolveGeneration,
                      currentTrack?.id == track.id else { return true }
                continue
            case .fallback:
                // Seamless conditions no longer hold; do not tear the
                // playing source down to cold-open a retry.
                return false
            case .superseded:
                return true
            }
        }
        return false
    }

    private func finishSeek(generation: UInt?) {
        guard let pendingSeek, generation == pendingSeek.generation,
              engine.itemID == pendingSeek.itemID else { return }
        self.pendingSeek = nil
        progress = livePlaybackTime
        zzTrace("finishSeek progress=\(progress)")
        updateLyricsCursor(at: progress)
        lyricsCursor.seekRevision &+= 1
        NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: Double(engine.rate))
        let completion = seekCompletion
        seekCompletion = nil
        completion?()
        persistState()
    }

    private func clearEngine() {
        pendingReplacementToken = nil
        cancelAutoMix()
        currentTrackCacheProgress = nil
        localAudioPlaybackKind = nil
        engineInstallationID = UUID()
        engine.onStateChanged = nil
        engine.onSeekCompleted = nil
        engine.onEnded = nil
        engine.onFailure = nil
        pendingSeek = nil
        let completion = seekCompletion
        seekCompletion = nil
        engine.clear()
        engine.httpDataSink = nil
        isBuffering = false
        completion?()
    }

    /// Reanchor from the engine before showing lyrics after system overlays or
    /// background suspension; a projected clock may span missed engine events.
    func refreshPlaybackPresentation() {
        samplePlaybackClock()
        updateLyricsCursor(at: livePlaybackTime)
        lyricsCursor.seekRevision &+= 1
    }

    /// Playback is wanted but nothing sounds: a song resolving, opening or
    /// buffering. In the background the keep-alive holds the app awake through
    /// it; a wait that outlasts every source's timeouts is a stall the player
    /// will not leave by itself (a request frozen by a suspension, a lost
    /// callback), and gets the restart a manual pause and play would give it.
    /// Samples the engine's clock at 30 Hz while anything moves. Paused or
    /// stopped, nothing does: it then ticks once a second instead of waking
    /// the app 30 times a second, in the background too.
    private func startClockSampling() {
        clockSampling?.cancel()
        clockSampling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = self?.clockSampleInterval ?? .seconds(1)
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                self?.syncSpectrumSamplingEnabled()
                self?.superviseSoundGap()
                self?.samplePlaybackClock()
            }
        }
    }

    private var clockIsActive: Bool {
        isPlaying || isBuffering || engine.state == .playing || engine.state == .loading
    }

    private var clockSampleInterval: Duration {
        guard clockIsActive else { return .seconds(1) }
        #if os(iOS)
        if UIApplication.shared.applicationState == .background {
            return .seconds(1)
        }
        let showsLyrics = showNowPlaying || activePanel == .lyrics
        #else
        let showsLyrics = showNowPlaying || activePanel == .lyrics || SettingsManager.shared.showDesktopLyrics
        if !MainWindowVisibility.shared.isVisible && !SettingsManager.shared.showDesktopLyrics {
            return .milliseconds(500)
        }
        #endif
        return showsLyrics ? .milliseconds(33) : .milliseconds(200)
    }

    private func syncSpectrumSamplingEnabled() {
        #if os(iOS)
        let visible = UIApplication.shared.applicationState != .background
        #else
        let visible = MainWindowVisibility.shared.isVisible
        #endif
        if AudioSpectrum.isSamplingEnabled != visible {
            AudioSpectrum.isSamplingEnabled = visible
        }
        engine.setSpectrumTapEnabled(visible)
    }

    private func superviseSoundGap() {
        let waiting = isPlaying && currentTrack != nil && engine.state != .playing
        #if os(iOS)
        backgroundKeepAlive.update(needed: waiting && UIApplication.shared.applicationState != .active)
        #endif
        if isPlaying, engine.state == .playing, stallRecoveries?.trackID == currentTrack?.id {
            stallRecoveries = nil
        }
        guard waiting, let track = currentTrack else { playbackStall = nil; return }
        let now = ContinuousClock.now
        guard var stall = playbackStall, stall.generation == resolveGeneration else {
            playbackStall = (resolveGeneration, now, .zero, now)
            return
        }
        // Only time the app was running counts toward `awake`: after a
        // suspension the frozen requests get a moment to finish on their own.
        stall.awake += min(stall.lastTick.duration(to: now), .milliseconds(500))
        stall.lastTick = now
        playbackStall = stall
        // 20 s of silence is a stuck source, not buffering: a single
        // load already fails at the 12 s no-data timeout and moves to
        // the next source, so what is left here is a frozen request or
        // callback. The awake floor keeps a suspension from counting.
        guard stall.began.duration(to: now) >= .seconds(20), stall.awake >= .seconds(8) else { return }
        playbackStall = nil
        let count = stallRecoveries?.trackID == track.id ? stallRecoveries!.count : 0
        let resumeAt = progress
        PlaybackDiagnostics.note("stall \(track.id) for \(Int(stall.began.duration(to: now).components.seconds))s "
            + "awake=\(Int(stall.awake.components.seconds))s engine=\(engine.state) resolving=\(trackResolution != nil) "
            + "recoveries=\(count) -> \(count < 2 ? "restart at \(Int(resumeAt))" : "pause")")
        guard count < 2 else {
            stallRecoveries = nil
            pause()
            ToastCenter.shared.show(String(localized: "播放长时间没有响应，已暂停"))
            return
        }
        stallRecoveries = (track.id, count + 1)
        startPlaying(track, resumeAt: resumeAt)
    }

    private func samplePlaybackClock() {
        guard !isScrubbing, pendingSeek == nil,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        samplePlaybackReporting(position: seconds, advancing: isPlaying && engine.state == .playing && !isBuffering)
        updateLyricsCursor(at: seconds)
        if let actualDuration = engine.playbackDuration(referenceDuration: currentTrack?.duration ?? duration), abs(actualDuration - duration) > 0.1 {
            duration = actualDuration
            if let track = currentTrack { NowPlayingManager.shared.updateMetadata(for: track, duration: duration) }
        }
        #if os(iOS)
        let isBackground = UIApplication.shared.applicationState == .background
        #else
        let isBackground = false
        #endif
        if !isBackground, abs(seconds - progress) > 0.45 {
            progress = seconds
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
        if isPlaying, lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) { persistState() }
        if lastAutoMixCheck.duration(to: .now) >= .milliseconds(250) {
            lastAutoMixCheck = .now
            prepareAutoMixIfNeeded()
        }
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        Haptics.fire(.mode)
        shuffleEnabled.toggle()
        RunLog.info(.playback, "随机播放：\(shuffleEnabled ? "开" : "关")")
        guard let current = currentTrack else { return }
        if shuffleEnabled {
            reshuffle(keeping: current)
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
        checkQishuiPrefetch()
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        Haptics.fire(.mode)
        repeatMode = repeatMode.next
        RunLog.info(.playback, "循环模式：\(repeatMode.rawValue)")
        checkQishuiPrefetch()
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        Haptics.fire(.startPlayback)
        if let nextIdx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.removeSubrange(0...nextIdx)
            startPlaying(track)
            return
        }
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        if let idx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.remove(at: idx)
            checkQishuiPrefetch()
            return
        }
        if let idx = queue.firstIndex(where: { $0.id == track.id }), idx != currentIndex || shuffleEnabled {
            queue.remove(at: idx)
        }
        if let idx = shuffledQueue.firstIndex(where: { $0.id == track.id }) {
            shuffledQueue.remove(at: idx)
        }
        checkQishuiPrefetch()
    }

    /// Queue rows carry their occurrence, so a repeated song selects the row
    /// the listener clicked rather than its first occurrence.
    func jumpToUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        Haptics.fire(.startPlayback)
        switch selected.origin {
        case .inserted(let offset):
            playNextList.removeSubrange(0...offset)
        case .queue(let offset):
            if !playNextList.isEmpty { playNextList.removeAll() }
            currentIndex = offset
        case .fm: return
        }
        startPlaying(selected.track)
    }

    /// Removes the row itself: a repeated song leaves the occurrence the
    /// listener chose, not its first one, so the current index stays put.
    func removeUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset): playNextList.remove(at: offset)
        case .queue(let offset): removeQueueRow(at: offset, trackID: selected.track.id)
        case .fm: return
        }
        checkQishuiPrefetch()
    }

    /// Match the displayed snapshot so a drag cannot edit a different row if
    /// playback advances before it is dropped. Index-based movement preserves
    /// separate occurrences of the same song.
    @discardableResult
    func moveUpcoming(from offsets: IndexSet, to destination: Int, matching trackIDs: [Int]) -> Bool {
        guard !isFMMode, upcomingTracks.map(\.id) == trackIDs,
              offsets.allSatisfy({ trackIDs.indices.contains($0) }),
              (0...trackIDs.count).contains(destination),
              let reordered = PlaybackQueuePlan.reorderingUpcoming(
                queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                from: offsets, to: destination
              ) else { return false }
        if shuffleEnabled {
            // Keep the canonical order's membership in sync when priority
            // entries are promoted; only the active shuffled order is edited.
            queue.append(contentsOf: playNextList)
            shuffledQueue = reordered
        } else {
            queue = reordered
        }
        playNextList.removeAll()
        persistState()
        return true
    }

    /// The row sits after the current index in the active order; the other
    /// order drops one copy of the same song so both stay the same length.
    private func removeQueueRow(at offset: Int, trackID: Int) {
        if shuffleEnabled {
            shuffledQueue.remove(at: offset)
            if let idx = queue.firstIndex(where: { $0.id == trackID }) { queue.remove(at: idx) }
        } else {
            queue.remove(at: offset)
            if let idx = shuffledQueue.firstIndex(where: { $0.id == trackID }) { shuffledQueue.remove(at: idx) }
        }
    }

    /// The row at `index` of `upcomingTracks`, if it still shows `trackID`.
    private func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    // MARK: - Personal FM

    /// - Parameter provider: the platform to roam; defaults to the active one.
    func startFM(provider: MusicProvider? = nil, qqScene: QQMusicRecommendationMode? = nil) {
        let context = MusicProviderContext.shared
        let provider = provider ?? context.current
        let switchesProvider = context.fmProvider != provider
        let switchesScene = qqScene?.id != qqFMSceneID || switchesProvider
        guard fmLoadID == nil, !isFMMode || !isPlaying || switchesScene else { return }
        Haptics.fire(.startPlayback)
        context.fmProvider = provider
        if switchesProvider { fmUpcoming = [] }
        if provider == .qq {
            if switchesScene { fmUpcoming = [] }
            qqFMSceneID = qqScene?.id
        }
        qishuiLoader.reset()
        recordRecent(.fm)
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        Task { await fmAdvance() }
    }

    func fmNext() {
        guard isFMMode else { return }
        Task { await fmAdvance() }
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        Task {
            await fmAdvance()
            try? await MusicLibrary.fmTrash(id: track.id)
        }
    }

    private func fmAdvance() async {
        guard isFMMode, fmLoadID == nil else { return }
        if usesOfflineQueue {
            advanceOffline()
            return
        }
        if fmUpcoming.isEmpty {
            pause()
            let requestID = UUID()
            fmLoadID = requestID
            let refill = await PersonalFMRefill.load { self.fmLoadID == requestID }
            if refill == .superseded { return }
            if case .loaded(let tracks) = refill { fmUpcoming = tracks }
            fmLoadID = nil
        }
        guard !fmUpcoming.isEmpty else { return }
        let track = fmUpcoming.removeFirst()
        pendingAutoAdvance = true
        startPlaying(track)
        if fmUpcoming.isEmpty {
            let generation = resolveGeneration
            if let more = try? await MusicLibrary.personalFM(),
               isFMMode, fmLoadID == nil, generation == resolveGeneration {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    /// `forcePlay` carries a waiting Qishui load's captured autoplay intent
    /// (and a resume press on a drained queue): the next song plays even
    /// though `isPlaying` is currently false. A plain paused skip only
    /// selects it.
    private func advanceToNext(userInitiated: Bool, forcePlay: Bool = false) {
        if pendingQishuiScene != nil { qishuiLoader.cancelScene() }
        let step = PlaybackAdvancePlan.next(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            hasPlayNext: !playNextList.isEmpty, isFM: isFMMode,
            offlineHasCandidates: usesOfflineQueue && !nextCandidates().isEmpty,
            repeatMode: repeatMode, qishuiFeed: source.qishuiFeed,
            // A background prefetch counts too: reaching the end while it is
            // in flight waits for that batch instead of stopping.
            isLoadingQishuiFeed: qishuiLoader.isLoadActive)
        // Captured before the step runs: entering a wait must remember
        // whether playback was wanted, not re-derive it when the batch lands.
        let autoplay = forcePlay || !userInitiated || isPlaying
        switch step {
        case .offline:
            pendingAutoAdvance = !userInitiated
            advanceOffline()
        case .personalFM:
            Task { await fmAdvance() }
        case .playNext:
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            if userInitiated && !isPlaying && !forcePlay {
                selectPausedTrack(track)
            } else {
                startPlaying(track)
            }
        case .queue(let idx):
            currentIndex = idx
            pendingAutoAdvance = !userInitiated
            if userInitiated && !isPlaying && !forcePlay {
                selectPausedTrack(activeQueue[idx])
            } else {
                startPlaying(activeQueue[idx])
            }
        case .loadMoreQishui, .waitForQishui:
            // The queue ran dry: start a batch or upgrade the in-flight
            // background one to a wait. Playback is not paused first — the
            // last song keeps playing under a user skip, and an auto-advance
            // keeps `isPlaying` — so success behaves the same either way.
            if let feed = source.qishuiFeed {
                qishuiLoader.beginWaiting(state: feed, userInitiated: userInitiated,
                                          autoplay: autoplay)
            }
        case .endOfQueue:
            if userInitiated {
                ToastCenter.shared.show(String(localized: "已经是最后一首了"))
            } else {
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: 0)
            }
        case .idle:
            break
        }
    }

    /// Songs still to play after the current one, play-next entries included.
    private var qishuiRemainingCount: Int {
        playNextList.count + max(0, activeQueue.count - currentIndex - 1)
    }

    /// Early continuation: once three or fewer songs remain, fetch the next
    /// Qishui batch in the background and append it without interrupting
    /// playback. Called after track changes, queue edits, seeks and resumes;
    /// the guards (and the loader's active/cooldown checks) make it a no-op
    /// outside a playing Qishui queue.
    private func checkQishuiPrefetch() {
        guard isPlaying, !isFMMode, pendingQishuiScene == nil,
              !usesOfflineQueue, repeatMode != .one, currentTrack != nil, currentIndex >= 0,
              let feed = source.qishuiFeed else { return }
        let remaining = qishuiRemainingCount
        guard remaining <= 3 else { return }
        if !qishuiLoader.isLoadActive, !qishuiLoader.isCoolingDown {
            PlaybackDiagnostics.note("qishui feed prefetch remaining=\(remaining) hasMore=\(feed.hasMore) "
                + "requestCount=\(feed.requestCount)")
        }
        qishuiLoader.beginBackground(state: feed)
    }

    private func handleItemEnded() {
        PlaybackDiagnostics.note("ended \(currentTrack?.id ?? 0) at=\(Int(progress)) playing=\(isPlaying) app=\(Self.appStateName)")
        scrobbleIfNeeded(completed: true)

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }

        guard isPlaying else { return }

        if repeatMode == .one, !isFMMode {
            for reporter in platformReporters { reporter.restart() }
            seek(to: 0)
            engine.play()
            isPlaying = true
            scrobbleStartIfNeeded()
            return
        }
        advanceToNext(userInitiated: false)
    }

    // MARK: - Source resolution

    /// Switches the active track while paused without starting audio playback.
    private func selectPausedTrack(_ track: Track) {
        fmLoadID = nil
        qishuiLoader.noteTrackChanged()
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        pendingAutoAdvance = false
        scrobbleIfNeeded(completed: false)
        trackResolution?.task.cancel()
        trackResolution = nil
        clearEngine()
        releaseCurrentPlaybackResources()
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = 0
        duration = track.duration
        reportingBitrate = nil
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = nil
        currentExternalSourceID = nil
        attempts.reset()
        rebufferSwitches = nil
        rebufferSwitchInFlight = false
        playbackFailure = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        isPlaying = false
        lyricsCursor.activeIndex = nil
        AudioSpectrum.shared.reset()
        resolveGeneration += 1
        let generation = resolveGeneration
        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        NowPlayingManager.shared.updateElapsed(0, rate: 0)
        persistState()
        Task {
            await loadLyrics(for: track, generation: generation)
        }
    }

    private func startPlaying(_ track: Track,
                              localLease: OfflinePlaybackLease? = nil, resumeAt: TimeInterval = 0) {
        PlaybackDiagnostics.note("play \(PlaybackDiagnostics.name(track)) platform=\(track.provider.rawValue) "
            + "auto=\(pendingAutoAdvance) resumeAt=\(Int(resumeAt)) local=\(localLease != nil)")
        pendingReplacementToken = nil
        fmLoadID = nil
        // A track change drops any waiting/scene intent but never cancels
        // an in-flight batch; its retries continue across songs.
        qishuiLoader.noteTrackChanged()
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = pendingAutoAdvance
        pendingAutoAdvance = false
        scrobbleIfNeeded(completed: false)
        clearEngine()
        releaseCurrentPlaybackResources()
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = resumeAt
        duration = track.duration
        reportingBitrate = nil
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = nil
        currentExternalSourceID = nil
        attempts.reset()
        playbackFailure = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        isPlaying = true
        lyricsCursor.activeIndex = nil
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration
        if advancingAfterFailure {
            advancingAfterFailure = false
        } else {
            consecutiveFailures = 0
        }

        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()

        trackResolution?.task.cancel()
        let resolution = Task {
            defer {
                if trackResolution?.generation == generation { trackResolution = nil }
            }
            guard generation == resolveGeneration else { return }
            await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt)
        }
        trackResolution = (generation, resolution)
        Task {
            await loadLyrics(for: track, generation: generation)
        }
        // Re-check for this song: starts a batch near the feed's end, or
        // no-ops while the one carried over from the previous song runs.
        checkQishuiPrefetch()
    }

    /// Downloads first (any tier: an explicit download is never gated),
    /// then the song cache, then every enabled source at once
    /// (`PlaybackSourceResolver`). A cached copy plays when it serves the
    /// expected tier, or was lately found as good as anything the sources had
    /// for it (`BestOfferMemory`, `AudioCacheMetadata.bestFor`); otherwise
    /// the sources are asked, and a local copy at least as good as their best
    /// still plays.
    ///
    /// - Parameter skipsLocalCopies: set when the downloaded or cached copy
    ///   just failed to play, so the reload fetches the song again instead
    ///   of the same file.
    /// - Parameter goalOverride: race for this tier instead of the
    ///   Settings tier (a manual switch's target).
    /// - Parameter rollbackOnFailure: the caller still holds the
    ///   previous source to restore, so an all-sources failure returns
    ///   false instead of the unplayable path that skips the song.
    /// - Returns: whether a stream was handed to the engine.
    @discardableResult
    private func resolveAndLoad(_ track: Track, generation: Int,
                                localLease: OfflinePlaybackLease? = nil,
                                skipsLocalCopies: Bool = false,
                                resumeAt: TimeInterval = 0,
                                goalOverride: QualityRace.Goal? = nil,
                                rollbackOnFailure: Bool = false) async -> Bool {
        let goal = goalOverride ?? QualityRace.Goal.current
        let cacheEnabled = SettingsManager.shared.enableAudioCache && !skipsLocalCopies
        // A stream found by a fresh resolution is the best the sources had
        // for the goal; one found after a source failed may not be.
        streamOrigin = AudioCacheOrigin(bestFor: attempts.excluded.isEmpty ? goal : nil)

        // A downloaded copy beats the network, and is all there is without one.
        // It is the listener's explicit choice — often downloaded precisely
        // because no higher tier exists — so it plays at once at whatever
        // tier it is, never gated behind the quality goal or the source race.
        if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, reusing: localLease) {
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return true
        }
        guard generation == resolveGeneration else { return false }

        if cacheEnabled, !usesOfflineQueue, let cached = await goodCachedCopy(of: track, goal: goal) {
            guard generation == resolveGeneration else { return false }
            await playCachedCopy(cached, for: track, generation: generation, resumeAt: resumeAt)
            return true
        }
        guard generation == resolveGeneration else { return false }

        // Without a network, the cache is the last place to look.
        if usesOfflineQueue {
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return true }
            guard generation == resolveGeneration else { return false }
            if rollbackOnFailure { return false }
            unavailableOffline(track, generation: generation)
            return false
        }

        // The same chain for every platform: every enabled source at once,
        // then a local copy of any tier, then the platform's preview.
        guard let resolution = await openResolvedSource(track, official: nil, generation: generation,
                                                        prefersLocalCopy: !skipsLocalCopies, resumeAt: resumeAt,
                                                        goalOverride: goalOverride) else { return true }
        if resolution.url == nil || resolution.isTrial {
            // No full stream anywhere: any local copy beats a preview.
            if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation) {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return true
            }
            guard generation == resolveGeneration else { return false }
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return true }
            guard generation == resolveGeneration else { return false }
        }
        // Playback-state commit point: a superseded resolution must not
        // relabel the new track, toast, or start a load under it. (Cache
        // resources the old task completed stay registered to their own
        // track id in AudioCache; they are never adopted here.)
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return false }
        // A preview is not a replacement for the source being rolled
        // back to.
        if rollbackOnFailure, resolution.isTrial { return false }
        guard let url = resolution.url else {
            if !rollbackOnFailure { handleUnplayable(track) }
            return false
        }
        let data = resolution.data
        streamOrigin = AudioCacheOrigin(bestFor: streamOrigin.bestFor)
        if !skipsLocalCopies, !resolution.isTrial,
           await playBetterLocalCopy(track, than: data?.resolvedAudioQuality?.rawValue ?? data?.level,
                                     generation: generation, resumeAt: resumeAt) { return true }

        servedQuality = data?.resolvedAudioQuality?.rawValue ?? data?.level
        servedQishuiQualityOption = track.platformSong?.source == .qishui ? data?.qishuiQualityOption : nil
        reportingBitrate = data.flatMap { $0.br > 0 ? $0.br / 1000 : nil }
        if data?.freeTrialInfo != nil {
            isTrial = true
            ToastCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段"))
        }
        let loaded = await loadResolvedURL(track, url: url, durationMS: data?.time, generation: generation, resumeAt: resumeAt)
        // The ordinary path leaves a failed official load to the
        // engine-error recovery; a rollback caller needs the verdict.
        return rollbackOnFailure ? loaded == .loaded : true
    }

    /// The song's cached copy when it is good enough for `goal`: it serves the
    /// tier, it was the best on offer when cached, or the sources lately had
    /// nothing better.
    private func goodCachedCopy(of track: Track, goal: QualityRace.Goal) async -> AudioCacheEntry? {
        if let entry = try? await AudioCache.shared.entry(for: track.id, goal: goal) { return entry }
        guard let floor = await BestOfferMemory.shared.floor(trackID: track.id, goal: goal),
              let entry = try? await AudioCache.shared.storedEntry(for: track.id),
              AudioCache.rank(entry.metadata.servedQuality) >= floor else { return nil }
        return entry
    }

    private func playCachedCopy(_ cached: AudioCacheEntry, for track: Track, generation: Int,
                                resumeAt: TimeInterval) async {
        let lease = await AudioCache.shared.retain(cached)
        guard generation == resolveGeneration else {
            releaseAudioCacheLease(lease)
            return
        }
        servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
        if case .external(let source) = cached.metadata.source {
            externalSource = source
            externalQualityTitle = cachedQualityTitle(cached, track: track)
        } else {
            // Own-platform cache: drop any previous track's source name so
            // surfaces label this platform, not the last external winner.
            externalSource = nil
            currentExternalSourceID = nil
        }
        _ = await installResolvedAsset(
            AVURLAsset(url: cached.fileURL),
            for: track,
            generation: generation,
            durationMS: nil,
            cacheLease: lease,
            resumeAt: resumeAt
        )
    }

    /// Resolves the track and opens replacement streams one after another until
    /// one plays. Returns nil when that happened (or the track was replaced),
    /// otherwise what is left: the platform's own stream, or nothing.
    private func openResolvedSource(
        _ track: Track,
        official: PlaybackSourceResolver.Official?,
        generation: Int,
        requiresActivePlayback: Bool = false,
        prefersLocalCopy: Bool = false,
        resumeAt: TimeInterval = 0,
        goalOverride: QualityRace.Goal? = nil
    ) async -> PlaybackSourceResolver.Resolution? {
        var official = official
        var pass = 0
        while true {
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            // After a stream failed, the next one is not known to be the best.
            if pass > 0 { streamOrigin.bestFor = nil }
            pass += 1
            let fresh = official == nil ? streamOrigin.bestFor : nil
            let resolution = await PlaybackSourceResolver.resolve(track, official: official, excluding: attempts.excluded,
                                                                 goalOverride: goalOverride)
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            attempts.resolved(resolution.attemptedSources)
            official = official ?? resolution.official
            noteFailure(resolution.failure)
            // Every source was asked: what won is the best there is for now.
            if let goal = fresh, resolution.url != nil, !resolution.isTrial {
                let data = resolution.data
                let best = resolution.external.map { $0.quality?.rawValue } ?? (data?.resolvedAudioQuality?.rawValue ?? data?.level)
                await BestOfferMemory.shared.record(trackID: track.id, goal: goal, best: best)
                if let officialData = resolution.official?.data,
                   officialData.url?.isEmpty == false,
                   officialData.freeTrialInfo == nil,
                   let officialServed = (officialData.resolvedAudioQuality?.rawValue ?? officialData.level).flatMap(AudioQuality.init(rawValue:)),
                   DownloadSourceSearch.rank(officialServed) < DownloadSourceSearch.rank(goal.wanted) {
                    recordOfficialQualityCap(officialServed, for: track.id, sourceID: nil)
                }
                if let external = resolution.external, external.id != .custom,
                   let externalServed = external.quality,
                   DownloadSourceSearch.rank(externalServed) < DownloadSourceSearch.rank(goal.wanted) {
                    recordOfficialQualityCap(externalServed, for: track.id, sourceID: external.id)
                }
            }
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            guard let external = resolution.external else { return resolution }
            if pass == 1, prefersLocalCopy,
               await playBetterLocalCopy(track, than: external.quality?.rawValue, generation: generation, resumeAt: resumeAt) {
                return nil
            }
            guard generation == resolveGeneration, currentTrack?.id == track.id,
                  !requiresActivePlayback || isPlaying else { return nil }

            currentExternalSourceID = external.id
            pinnedSource = external.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
            streamOrigin = AudioCacheOrigin(sourceID: external.id, pin: external.pin, bestFor: streamOrigin.bestFor)
            externalSource = external.displayName
            externalQualityTitle = external.title
            externalBitrate = external.bitrate
            reportingBitrate = external.bitrate.map { $0 / 1000 }
            servedQishuiQualityOption = nil
            servedQuality = external.quality?.rawValue
            isTrial = false
            openingExternalGeneration = generation
            let result = await loadResolvedURL(track, url: external.url, durationMS: nil,
                                               generation: generation, resumeAt: resumeAt)
            if openingExternalGeneration == generation { openingExternalGeneration = nil }
            guard case .failed = result else { return nil }
            let loadError = engine.error
            // The address answered but the stream parser could not read it:
            // the whole file usually plays, as it does on the Mac.
            if StreamAttempts.playsAsWholeFile(loadError) {
                PlaybackDiagnostics.note("load \(track.id) downloading whole file after: \(loadError.map(PlaybackFailure.describe) ?? "?")")
                isBuffering = true
                let file: URL?
                do {
                    file = try await WholeFileDownload.fetch(external.url)
                } catch {
                    file = nil
                    PlaybackDiagnostics.note("load \(track.id) whole file failed: \(PlaybackFailure.describe(error))")
                }
                if let file, generation == resolveGeneration, !requiresActivePlayback || isPlaying {
                    openingExternalGeneration = generation
                    let fileResult = await installResolvedAsset(AVURLAsset(url: file), for: track, generation: generation,
                                                                durationMS: nil, resumeAt: resumeAt)
                    if openingExternalGeneration == generation { openingExternalGeneration = nil }
                    guard case .failed = fileResult else { return nil }
                }
                guard generation == resolveGeneration else { return nil }
            }
            noteFailure(source: external.id, reason: loadError.map(PlaybackFailure.describe)
                        ?? String(localized: "音频无法播放"))
            await attempts.streamFailed(external.id, pin: external.pin, track: track, error: loadError)
            currentExternalSourceID = nil
            externalSource = nil
            externalQualityTitle = nil
            externalBitrate = nil
            reportingBitrate = nil
            servedQuality = nil
            clearEngine()
            releaseCurrentPlaybackResources()
            AudioSpectrum.shared.beginPreparing()
        }
    }

    /// Keeps the first answer of each source: a later pass excludes the ones already tried.
    private func noteFailure(_ failure: PlaybackFailure) {
        guard let previous = playbackFailure else { playbackFailure = failure; return }
        var merged = PlaybackFailure(platform: previous.platform ?? failure.platform,
                                     official: failure.official ?? previous.official,
                                     reason: failure.reason ?? previous.reason, sources: previous.sources)
        for item in failure.sources where !merged.sources.contains(where: { $0.source == item.source }) {
            merged.sources.append(item)
        }
        playbackFailure = merged
    }

    private func noteFailure(source: AudioSourceID, reason: String) {
        guard var failure = playbackFailure else { return }
        failure.sources.removeAll { $0.source == source }
        failure.sources.append(.init(source: source, reason: reason))
        playbackFailure = failure
    }

    private func handleUnplayable(_ track: Track) {
        consecutiveFailures += 1
        let failure = playbackFailure ?? (SettingsManager.shared.playbackSourceMode.usesOfficial
            ? PlaybackFailure(platform: PlaybackSourceResolver.platformName(track), official: String(localized: "没有返回播放地址"))
            : PlaybackSourceResolver.noSourceFailure)
        PlaybackDiagnostics.note("unplayable \(track.id) streak=\(consecutiveFailures) playing=\(isPlaying) -> skip: \(failure.lines)")
        ToastCenter.shared.show(failure.message(for: track))
        guard isPlaying else {
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }
        if consecutiveFailures < 5 {
            advancingAfterFailure = true
            advanceToNext(userInitiated: false)
        } else {
            isPlaying = false
        }
    }

    private func loadResolvedURL(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        // Skip a CDN host that just failed to connect (see NeteaseCDNHost).
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)

        return await installResolvedAsset(
            AVURLAsset(url: remote), for: track, generation: generation,
            durationMS: durationMS, remoteURL: remote.isFileURL ? nil : remote, resumeAt: resumeAt
        )
    }

    /// The sources were asked and their best is no better than a local copy
    /// of the song: the copy plays instead, a download first. A cached copy is
    /// kept as the best there is for the goal.
    private func playBetterLocalCopy(_ track: Track, than served: String?, generation: Int,
                                     resumeAt: TimeInterval) async -> Bool {
        if let copy = try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: track.id).first,
           AudioCache.rank(copy.descriptor.identity.quality) >= AudioCache.rank(served),
           let lease = try? await OfflineStore.shared.acquire(id: copy.descriptor.identity.id) {
            guard generation == resolveGeneration else {
                try? await OfflineStore.shared.release(lease)
                return true
            }
            PlaybackDiagnostics.note("download \(track.id) \(copy.descriptor.identity.quality) beats \(served ?? "?")")
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return true
        }
        guard generation == resolveGeneration, SettingsManager.shared.enableAudioCache,
              let cached = try? await AudioCache.shared.storedEntry(for: track.id),
              AudioCache.rank(cached.metadata.servedQuality) >= AudioCache.rank(served),
              generation == resolveGeneration else { return false }
        PlaybackDiagnostics.note("cache \(track.id) \(cached.metadata.servedQuality ?? "?") beats \(served ?? "?")")
        if let goal = streamOrigin.bestFor { try? await AudioCache.shared.confirmBest(trackID: track.id, for: goal) }
        return await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt)
    }

    private func loadFallbackCache(
        for track: Track,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        do {
            guard let cached = try await AudioCache.shared.fallbackEntry(for: track.id) else { return false }
            guard generation == resolveGeneration else { return true }
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return true
            }
            servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
            servedQishuiQualityOption = nil
            if case .external(let source) = cached.metadata.source {
                externalSource = source
                externalQualityTitle = cachedQualityTitle(cached, track: track)
            } else {
                externalSource = nil
                currentExternalSourceID = nil
            }
            _ = await installResolvedAsset(
                AVURLAsset(url: cached.fileURL),
                for: track,
                generation: generation,
                durationMS: nil,
                cacheLease: lease,
                resumeAt: resumeAt
            )
            return true
        } catch {
            print("Audio cache fallback lookup failed: \(error)")
            return false
        }
    }

    /// The bitrate the source reported when the file was cached; only older
    /// entries without one fall back to measuring the file.
    private func cachedQualityTitle(_ cached: AudioCacheEntry, track: Track) -> String? {
        servedQuality.flatMap(AudioQuality.init(rawValue:)).map { quality in
            if let bitrate = cached.metadata.servedBitrate {
                return AudioQualityOption.unifiedTitle(quality: quality, bitrate: Double(bitrate))
            }
            return AudioQualityOption.unifiedLocal(url: cached.fileURL, quality: quality, duration: track.duration).title
        }
    }

    private func installResolvedAsset(
        _ asset: AVURLAsset,
        for track: Track,
        generation: Int,
        durationMS: Int?,
        remoteURL: URL? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        guard generation == resolveGeneration else {
            if let cacheLease { releaseAudioCacheLease(cacheLease) }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return .superseded
        }
        currentAudioURL = asset.url
        clearEngine()
        releaseCurrentPlaybackResources()
        audioCacheLease = cacheLease
        offlinePlaybackLease = offlineLease
        if offlineLease != nil {
            localAudioPlaybackKind = .downloaded
        } else if cacheLease != nil {
            localAudioPlaybackKind = .cached
        } else {
            localAudioPlaybackKind = nil
        }
        let installationID = engineInstallationID
        let sourceID = currentExternalSourceID
        if let remoteURL, SettingsManager.shared.enableAudioCache, !isTrial, !ContentDecryption.isEncrypted(remoteURL) {
            let writer = await StreamingAudioCacheWriter.make(
                url: remoteURL, track: track,
                requestedQuality: SettingsManager.shared.alwaysHighestAudioQuality
                    ? (servedQuality ?? SettingsManager.shared.preferredPlaybackQuality.rawValue)
                    : SettingsManager.shared.preferredPlaybackQuality.rawValue,
                servedQuality: servedQuality,
                source: externalSource.map(AudioCacheSource.external) ?? .netease,
                servedBitrate: externalSource == nil ? nil : externalBitrate,
                origin: streamOrigin,
                onProgress: { [weak self] progress in
                    guard let self, generation == self.resolveGeneration,
                          installationID == self.engineInstallationID,
                          self.currentTrack?.id == track.id else { return }
                    self.currentTrackCacheProgress = progress
                },
                onCompleted: { [weak self] in
                    guard let self, generation == self.resolveGeneration,
                          installationID == self.engineInstallationID,
                          self.currentTrack?.id == track.id else { return }
                    self.currentTrackCacheProgress = nil
                    self.engine.httpDataSink = nil
                    if self.localAudioPlaybackKind == nil {
                        self.localAudioPlaybackKind = .cached
                    }
                })
            guard generation == resolveGeneration, installationID == engineInstallationID else {
                writer?.cancel()
                return .superseded
            }
            streamCache = writer
            engine.httpDataSink = writer.map { writer in { chunk in writer.receive(chunk) } }
            engine.cachedChunkReader = writer.map { writer in
                { offset, maxLength in writer.readCached(from: offset, maxLength: maxLength) }
            }
        } else {
            engine.cachedChunkReader = nil
        }
        LoudnessNormalizer.shared.beginTrack(id: track.id)
        engine.sampleSink = LoudnessNormalizer.shared.wrapping(AudioSpectrum.shared.makeStreamingSink())
        bindEngineCallbacks(track: track, generation: generation, installationID: installationID,
                            sourceID: sourceID, remoteURL: remoteURL, durationMS: durationMS)
        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        }
        let length = durationMS.map { TimeInterval($0) / 1000 } ?? duration
        let initialPosition = max(0, length > 0.1 ? min(resumeAt, length - 0.1) : resumeAt)
        zzTrace("install start=\(initialPosition) resumeAt=\(resumeAt) file=\(asset.url.isFileURL) ext=\(asset.url.pathExtension)")
        let extendedBuffer = !asset.url.isFileURL
            && ["lossless", "hires", "jyeffect", "sky", "jymaster"].contains(servedQuality ?? "")
        let loadStart = Date()
        PlaybackDiagnostics.note("load \(track.id) \(asset.url.isFileURL ? "file" : (asset.url.host ?? "?")) "
            + "source=\(sourceID?.rawValue ?? "official") quality=\(servedQuality ?? "?") at=\(Int(initialPosition))")
        let loaded = await engine.load(asset.url, identifier: track.id, startAt: initialPosition,
                                       autoplay: isPlaying, bufferDuration: extendedBuffer ? 16 : 8,
                                       startTimeout: asset.url.isFileURL ? nil : StreamAttempts.noDataTimeout)
        PlaybackDiagnostics.note("load \(track.id) \(loaded ? "playing" : "failed") in \(String(format: "%.1f", Date().timeIntervalSince(loadStart)))s"
            + (engine.error.map { " error=\(PlaybackFailure.describe($0))" } ?? ""))
        guard generation == resolveGeneration, installationID == engineInstallationID else { return .superseded }
        if loaded {
            itemBecameReady(generation: generation)
            if track.platformSong?.source == .qishui, asset.url.isFileURL,
               let option = AudioQualityOption.qishuiLocal(url: asset.url, level: servedQuality, duration: duration) {
                servedQishuiQualityOption = option
            }
            progress = livePlaybackTime
            updateLyricsCursor(at: progress)
            lyricsCursor.seekRevision &+= 1
            if isPlaying { scrobbleStartIfNeeded() }
            zzTrace("install loaded t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
        }
        return loaded ? .loaded : .failed
    }

    /// The seamless half of a same-song source switch: preload the
    /// replacement on the standby deck at a position ahead of the live
    /// deck, wait for the live deck to reach it, prove the incoming
    /// deck's real buffered audio by rendering it muted in sync
    /// (playing switches only; see `seamlessBufferThresholdSeconds`),
    /// then crossfade (60 ms) and take the new source over in the
    /// same turn. The old deck is never stopped before the commit, so
    /// every failure before it leaves the current source playing
    /// untouched — no cold-open rollback. Both sources are the same
    /// recording, so the alignment offset is zero; a source whose
    /// timing differs would land off by that difference, which the
    /// short fade only softens.
    ///
    /// `fallback` is returned for conditions decided before the
    /// standby deck is touched (AutoMix hand-over running, too little
    /// song left, trial, a load still in flight, …) and when the
    /// standby preparation itself produces nothing: the old deck is
    /// still playing untouched at that point, so the caller cold-opens
    /// the new source the old way (and rolls back to the old source if
    /// that fails too) instead of reporting a failed switch for a
    /// source that was never actually tried on the active deck. Once
    /// a replacement is prepared, an alignment / buffer-proof / commit
    /// failure is `failedKeepCurrent`: the standby deck proved it
    /// cannot carry the song, so the current source keeps playing.
    private func installResolvedAssetSeamless(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        scope: String?,
        replacesLoading: Bool,
        trial: Bool,
        state: SeamlessSwitchState
    ) async -> SeamlessSwitchOutcome {
        let playingMode = isPlaying
        let lead: TimeInterval = playingMode
            ? (url.isFileURL ? 0.3 : 2.5) : 0
        guard Self.seamlessSwitchEnabled, !replacesLoading,
              !trial, !isTrial, engine.hasCurrentItem, !isBuffering,
              engine.error == nil,
              pendingSeek == nil, !isScrubbing,
              !autoMixStatus.isActive,
              pendingReplacementToken == nil,
              outgoingResources == nil,
              playingMode ? engine.state == .playing
                          : engine.state == .paused,
              duration > 0,
              let liveStart = engine.currentPlaybackTime,
              liveStart.isFinite,
              duration - liveStart >= lead + 2 else {
            return .fallback
        }
        // Free the standby deck from any AutoMix preparation that has
        // not begun its hand-over; a begun hand-over was excluded
        // above, and anything still prepared after this is not ours to
        // clear.
        cancelAutoMixPreparation()
        guard !engine.hasPreparedAutoMix else { return .fallback }
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              scope == offlineAccountScope else { return .superseded }

        let token = UUID()
        pendingReplacementToken = token
        let flag = SeamlessCommitFlag()
        var writer: StreamingAudioCacheWriter?
        var prepared: AutoMixDeckTransitionController.PreparedReplacement?
        // Owns the old deck's failure while the switch is in flight:
        // the bound callbacks must not start their own reload under us.
        // The poll below spots a dead old deck and falls back instead.
        isReplacingQualityStream = true
        defer {
            isReplacingQualityStream = false
            if pendingReplacementToken == token {
                pendingReplacementToken = nil
            }
        }
        func isCurrent() -> Bool {
            pendingReplacementToken == token
                && generation == resolveGeneration
                && currentTrack?.id == track.id
                && scope == offlineAccountScope
                && isPlaying == playingMode
                && !Task.isCancelled
        }
        func abort(_ outcome: SeamlessSwitchOutcome)
            -> SeamlessSwitchOutcome {
            if let prepared { engine.cancelReplacement(prepared) }
            writer?.cancel()
            return outcome
        }
        func fail(_ reason: String) -> SeamlessSwitchOutcome {
            RunLog.warning(.playback, "切音质失败保留当前源 track=\(track.id) servedQuality=\(state.servedQuality ?? "nil") reason=\(reason)")
            return abort(.failedKeepCurrent)
        }
        let deadline = ContinuousClock.now + .seconds(25)

        // The replacement's cache writer and spectrum channel are built
        // detached, like an AutoMix incoming source: nothing the
        // playing deck reads or displays changes before the commit.
        let remoteURL = url.isFileURL
            ? nil : NeteaseCDNHost.preferred(for: url)
        let playURL = remoteURL ?? url
        if let remoteURL, SettingsManager.shared.enableAudioCache,
           !ContentDecryption.isEncrypted(remoteURL) {
            writer = await StreamingAudioCacheWriter.make(
                url: remoteURL, track: track,
                requestedQuality: SettingsManager.shared
                    .alwaysHighestAudioQuality
                    ? (state.servedQuality
                        ?? SettingsManager.shared
                            .preferredPlaybackQuality.rawValue)
                    : SettingsManager.shared
                        .preferredPlaybackQuality.rawValue,
                servedQuality: state.servedQuality,
                source: state.externalSourceName
                    .map(AudioCacheSource.external) ?? .netease,
                servedBitrate: state.externalSourceName == nil
                    ? nil : state.externalBitrate,
                origin: state.streamOrigin,
                onProgress: { [weak self] progress in
                    guard let self, flag.committed,
                          self.currentTrack?.id == track.id else {
                        return
                    }
                    self.currentTrackCacheProgress = progress
                },
                onCompleted: { [weak self] in
                    guard let self else { return }
                    guard flag.committed else {
                        flag.writerCompletedBeforeCommit = true
                        return
                    }
                    guard self.currentTrack?.id == track.id else {
                        return
                    }
                    self.currentTrackCacheProgress = nil
                    self.engine.httpDataSink = nil
                    if self.localAudioPlaybackKind == nil {
                        self.localAudioPlaybackKind = .cached
                    }
                })
            guard isCurrent() else { return abort(.superseded) }
            if engine.error != nil { return abort(.fallback) }
        }
        let spectrumChannel = AudioSpectrum.shared.makeDetachedChannel()
        // Wrapped now, not at commit: a deck's tap captures its sink at
        // load. Loudness measurement simply continues for this track —
        // `beginTrack` is not called again — and the standby deck is
        // paused until the fade, so it contributes no duplicate frames.
        let sampleSink = LoudnessNormalizer.shared
            .wrapping(spectrumChannel.sink)
        let extendedBuffer = !playURL.isFileURL
            && ["lossless", "hires", "jyeffect", "sky", "jymaster"]
                .contains(state.servedQuality ?? "")
        guard let liveBeforePrepare = engine.currentPlaybackTime,
              duration - (liveBeforePrepare + lead) >= 0.5 else {
            return abort(.fallback)
        }
        // Log-ready description of what the standby deck is being asked
        // to open, for the failure line below. Host and extension only:
        // never the full address, whose query/fragment can carry a
        // signed token or a decryption key.
        let prepareContext: String = {
            let ext = playURL.pathExtension.isEmpty
                ? "none" : playURL.pathExtension.lowercased()
            let encrypted = ContentDecryption.scheme(of: playURL)?.rawValue ?? "none"
            let location: String
            if playURL.isFileURL {
                let size = (try? FileManager.default
                    .attributesOfItem(atPath: playURL.path)[.size] as? NSNumber)?
                    .int64Value
                location = "file size=\(size.map { String($0) } ?? "missing")"
            } else {
                location = "remote host=\(playURL.host ?? "?")"
            }
            return "\(location) ext=\(ext) encrypted=\(encrypted) "
                + "source=\(state.externalSourceID?.rawValue ?? "official") "
                + "writer=\(writer != nil) startAt=\(Int(liveBeforePrepare + lead)) "
                + "lead=\(lead) playing=\(playingMode)"
        }()
        let prepareStartedAt = Date()
        switch await engine.prepareReplacement(
            PlaybackSource(
                url: playURL,
                format: playURL.pathExtension.isEmpty
                    ? nil : playURL.pathExtension,
                bufferDuration: extendedBuffer ? 16 : 8),
            identifier: track.id,
            startAt: liveBeforePrepare + lead,
            httpDataSink: writer.map { writer in
                { chunk in writer.receive(chunk) }
            },
            cachedChunkReader: writer.map { writer in
                { offset, maxLength in
                    writer.readCached(from: offset, maxLength: maxLength)
                }
            },
            sampleSink: sampleSink) {
        case .prepared(let replacement):
            prepared = replacement
        case .failed(let reason):
            if !isCurrent() { return abort(.superseded) }
            // The standby preparation produced nothing and the old
            // deck is untouched (or died meanwhile): cold-open the new
            // source the old way rather than declaring the switch
            // failed. The caller's fallback path owns the state sync
            // and toast for whichever way that lands — success shows
            // the new source/quality, failure rolls back to the old
            // one — so no failure toast is shown here.
            RunLog.warning(.playback, "切音质无缝预载失败，转冷切换 track=\(track.id) "
                + "servedQuality=\(state.servedQuality ?? "nil") "
                + "elapsed=\(String(format: "%.1f", Date().timeIntervalSince(prepareStartedAt)))s "
                + "\(prepareContext) reason=\(reason)")
            return abort(.fallback)
        }
        guard let prepared else { return abort(.superseded) }
        guard isCurrent() else { return abort(.superseded) }
        if engine.error != nil { return abort(.fallback) }

        // Wait for the live deck to reach the position the standby deck
        // actually settled at. Overshoot (a slow preload or seek) is
        // re-aligned to a fresh target, twice at most; the old source
        // plays throughout either way.
        var realignments = 0
        var seekSettleDeadline: ContinuousClock.Instant? =
            ContinuousClock.now + .seconds(playURL.isFileURL ? 2 : 6)
        alignment: while true {
            guard isCurrent() else { return abort(.superseded) }
            if engine.error != nil { return abort(.fallback) }
            guard engine.replacementIsReady(prepared) else {
                return fail("alignment replacementIsReady false")
            }
            guard ContinuousClock.now < deadline else {
                return fail("alignment deadline 25s")
            }
            let live = engine.currentPlaybackTime ?? progress
            guard duration - live >= 1 else {
                return fail("alignment duration left <1s")
            }
            if let standby = engine.standbyPlaybackTime(prepared) {
                seekSettleDeadline = nil
                if playingMode {
                    if live >= standby - 0.01, live <= standby + 0.12 {
                        break alignment
                    }
                    if live < standby - 0.01,
                       standby - live <= max(lead + 1, 2) {
                        try? await Task.sleep(for: .milliseconds(15))
                        continue alignment
                    }
                } else if abs(standby - live) <= 0.5 {
                    break alignment
                }
            } else {
                // A re-alignment seek is still settling; give it a
                // bounded wait, then spend another re-alignment on it.
                if let seekSettleDeadline,
                   ContinuousClock.now >= seekSettleDeadline {
                    // Fall through to the re-alignment below.
                } else {
                    try? await Task.sleep(for: .milliseconds(15))
                    continue alignment
                }
            }
            guard realignments < 2 else {
                return fail("realignments exhausted")
            }
            realignments += 1
            let target = playingMode ? live + lead : live
            guard duration - target >= 0.5,
                  engine.seekStandby(prepared, to: target) else {
                return fail("seekStandby false or target too close to end")
            }
            seekSettleDeadline = ContinuousClock.now
                + .seconds(playURL.isFileURL ? 2 : 6)
            try? await Task.sleep(for: .milliseconds(15))
        }

        // Buffer proof (playing switches): item readiness above does
        // not prove buffered audio — the standby deck settled paused
        // with its source suspended after as little as the post-seek
        // grace frames. Render it muted in sync with the old deck,
        // which keeps playing at full gain, and commit only once the
        // incoming ring is proven at or above
        // `seamlessBufferThresholdSeconds` ahead of the position:
        // either a full proof window with no low-water / waiting /
        // rebuffer signal, or a low-water start that refills to the
        // recovery level and then sustains. Waiting, a rebuffer, or
        // the proof deadline abandons the switch with the old source
        // still playing; the usual invalidation (pause / seek /
        // scrub / interruption / background nils the token, and
        // `isCurrent` also pins the play state) abandons it the same
        // way, and `abort` clears the muted proof deck. A paused
        // switch skips the proof: rendering would move the paused
        // position and break the paused state, and resuming into
        // ordinary buffering is not an audible gap in playing audio.
        if playingMode {
            guard duration - (engine.currentPlaybackTime ?? progress)
                    >= Self.seamlessBufferProofSeconds + 1 else {
                return fail("buffer proof duration left insufficient")
            }
            guard engine.beginReplacementBufferProof(prepared) else {
                return isCurrent() ? fail("beginReplacementBufferProof false") : abort(.superseded)
            }
            let proofStart = ContinuousClock.now
            let proofDeadline = min(
                deadline,
                proofStart + .seconds(Self.seamlessBufferProofMaxSeconds))
            var proofStartStandby = engine.standbyPlaybackTime(prepared)
            var lastSignalSequence = 0
            var sawLowWater = false
            var recoveredAt: ContinuousClock.Instant?
            var bufferProven = false
            proof: while !bufferProven {
                guard isCurrent() else { return abort(.superseded) }
                if engine.error != nil { return abort(.fallback) }
                // Not ready here means waiting for data (`.loading`)
                // or failed: either way the incoming buffer cannot
                // sustain playback, so the old source keeps playing.
                guard engine.replacementIsReady(prepared),
                      engine.replacementStandbyState(prepared) != .loading
                else {
                    return fail("buffer proof waiting/not ready")
                }
                let now = ContinuousClock.now
                guard now < proofDeadline else {
                    return fail("buffer proof timeout")
                }
                let live = engine.currentPlaybackTime ?? progress
                guard duration - live >= 1 else {
                    return fail("buffer proof duration left <1s")
                }
                if let report = engine.replacementBufferSignal(prepared),
                   report.sequence != lastSignalSequence {
                    lastSignalSequence = report.sequence
                    switch report.signal {
                    case .rebufferBegan, .rebufferEnded:
                        // It actually stalled while muted; the old
                        // deck is still primary, so simply abandon.
                        return fail("buffer proof rebuffer")
                    case let .lowWater(bufferedSeconds):
                        if !sawLowWater {
                            PlaybackDiagnostics.note(
                                "seamless switch \(track.id) buffer proof "
                                    + "low water buffered="
                                    + "\(String(format: "%.2f", bufferedSeconds))s")
                        }
                        sawLowWater = true
                        recoveredAt = nil
                    case let .recovered(bufferedSeconds):
                        if sawLowWater {
                            recoveredAt = now
                            PlaybackDiagnostics.note(
                                "seamless switch \(track.id) buffer proof "
                                    + "recovered buffered="
                                    + "\(String(format: "%.2f", bufferedSeconds))s")
                        }
                    }
                }
                let standby = engine.standbyPlaybackTime(prepared)
                if proofStartStandby == nil { proofStartStandby = standby }
                let elapsed = proofStart.duration(to: now)
                // Both decks advance at rate 1 from the aligned
                // position; a standby that cannot keep up (resume
                // latency, stalls the state poll has not surfaced)
                // would land the fade audibly off the old deck.
                if elapsed >= .milliseconds(300), let standby,
                   abs(standby - live) > 0.3 {
                    return fail("buffer proof drift >0.3s")
                }
                if !sawLowWater {
                    if elapsed >= .seconds(Self.seamlessBufferProofSeconds),
                       let start = proofStartStandby, let standby,
                       standby - start
                           >= Self.seamlessBufferProofSeconds - 0.2 {
                        bufferProven = true
                        break proof
                    }
                } else if let recoveredAt,
                          now >= recoveredAt + .milliseconds(300),
                          engine.replacementStandbyState(prepared)
                              == .playing {
                    bufferProven = true
                    break proof
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            PlaybackDiagnostics.note(
                "seamless switch \(track.id) buffer proof passed "
                    + "lowWater=\(sawLowWater)")
        }

        // Final re-check in the commit turn itself: latest live
        // position, standby still aligned with it, and enough song
        // left. Item readiness and (playing) buffer readiness are
        // judged separately: `replacementIsReady` is the item, the
        // proof above plus a still-playing standby state is the
        // buffer — a standby that fell behind or into waiting during
        // alignment/proof is abandoned, old source kept.
        let liveAtCommit = engine.currentPlaybackTime ?? progress
        let standbyAtCommit = engine.standbyPlaybackTime(prepared)
        guard isCurrent(), engine.replacementIsReady(prepared),
              engine.error == nil,
              duration - liveAtCommit >= 1,
              let standbyAtCommit,
              playingMode
                ? (engine.replacementStandbyState(prepared) == .playing
                    && liveAtCommit >= standbyAtCommit - 0.25
                    && liveAtCommit <= standbyAtCommit + 0.25)
                : abs(standbyAtCommit - liveAtCommit) <= 0.5 else {
            return isCurrent() ? fail("final commit check (ready/aligned/duration)") : abort(.superseded)
        }
        let committed = engine.commitReplacement(
            prepared, crossfade: playingMode ? 0.06 : 0,
            wantsPlayback: playingMode,
            onCompleted: { [weak self] in
                // Outgoing resources are released by the transaction
                // after it decides commit vs rollback, not here: a
                // fade failure rolls back onto them.
                flag.fadeCompleted = true
                flag.fadeContinuation?.resume()
                flag.fadeContinuation = nil
                _ = self
            })
        guard committed else { return fail("commitReplacement false") }
        flag.committed = true

        // Takeover, same turn as the deck flip: the old leases/writer
        // move to `outgoingResources` and are released when the fade
        // completes (already fired, for a paused switch — released
        // just below); the new writer takes their place. UI state
        // changes only now, never during preparation.
        // Snapshot of the old source's state, restored verbatim if the
        // incoming deck fails inside the fade and we roll back.
        let previous = (
            audioURL: currentAudioURL, reportingBitrate: reportingBitrate,
            isTrial: isTrial, externalSource: externalSource,
            externalQualityTitle: externalQualityTitle,
            externalBitrate: externalBitrate,
            externalSourceID: currentExternalSourceID,
            servedQuality: servedQuality,
            qishuiOption: servedQishuiQualityOption,
            streamOrigin: streamOrigin, pinnedSource: pinnedSource,
            localKind: localAudioPlaybackKind, duration: duration)
        releaseOutgoingResources()
        outgoingResources = (audioCacheLease, offlinePlaybackLease,
                             streamCache)
        audioCacheLease = nil
        offlinePlaybackLease = nil
        streamCache = writer
        writer = nil
        localAudioPlaybackKind = flag.writerCompletedBeforeCommit
            ? .cached : nil
        currentTrackCacheProgress = nil
        if flag.writerCompletedBeforeCommit {
            engine.httpDataSink = nil
        }
        AudioSpectrum.shared.activate(spectrumChannel)
        engineInstallationID = UUID()
        bindEngineCallbacks(track: track, generation: generation,
                            installationID: engineInstallationID,
                            sourceID: state.externalSourceID,
                            remoteURL: remoteURL,
                            durationMS: durationMS)
        currentAudioURL = playURL
        reportingBitrate = state.reportingBitrate
        isTrial = false
        externalSource = state.externalSourceName
        externalQualityTitle = state.externalQualityTitle
        externalBitrate = state.externalBitrate
        currentExternalSourceID = state.externalSourceID
        servedQuality = state.servedQuality
        servedQishuiQualityOption = state.qishuiQualityOption
        if track.platformSong?.source == .qishui, playURL.isFileURL,
           let option = AudioQualityOption.qishuiLocal(
               url: playURL, level: servedQuality, duration: duration) {
            servedQishuiQualityOption = option
        }
        streamOrigin = state.streamOrigin
        pinnedSource = state.pinnedSource
        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            NowPlayingManager.shared.updateMetadata(
                for: track, duration: duration)
        }
        isBuffering = engine.state == .loading
        progress = livePlaybackTime
        updateLyricsCursor(at: progress)
        NowPlayingManager.shared.updateElapsed(
            progress, rate: Double(engine.rate))
        itemBecameReady(generation: generation)
        PlaybackDiagnostics.note(
            "seamless switch \(track.id) "
                + "source=\(state.externalSourceID?.rawValue ?? "official") "
                + "quality=\(state.servedQuality ?? "?") "
                + "playing=\(playingMode) realign=\(realignments) "
                + "at=\(Int(progress))")
        scheduleLyricsResync()
        persistState()
        // Hold the switch until the fade lands, polling for an
        // incoming-deck failure or waiting-for-data inside it: while
        // the fade still runs the old deck is alive and can take
        // playback back at full gain with its state restored. The
        // incoming deck was proven rendering at commit, so entering
        // `.loading` (the custom player's waiting/rebuffering state)
        // inside the 60 ms fade means its buffer gave out under it;
        // rolling back beats landing on a stalled source. A pause
        // lands the deck in `.paused`, not `.loading`, and a
        // seek/track change cutting the fade short still fires the
        // completion (and makes the rollback call itself fail), so
        // neither is mistaken for a stall. The deadline is a
        // belt-and-braces bound.
        let fadeDeadline = ContinuousClock.now + .seconds(2)
        while !flag.fadeCompleted, ContinuousClock.now < fadeDeadline {
            let fadeFailure = engine.error != nil
                ? "error"
                : (playingMode && engine.state == .loading
                    ? "waiting" : nil)
            if let fadeFailure, engine.rollbackReplacementFade() {
                // Rollback: old deck active again (controller restored
                // gains and muted/cleared the failed deck first).
                streamCache?.cancel()
                if let resources = outgoingResources {
                    outgoingResources = nil
                    audioCacheLease = resources.cacheLease
                    offlinePlaybackLease = resources.offlineLease
                    streamCache = resources.streamCache
                }
                currentAudioURL = previous.audioURL
                reportingBitrate = previous.reportingBitrate
                isTrial = previous.isTrial
                externalSource = previous.externalSource
                externalQualityTitle = previous.externalQualityTitle
                externalBitrate = previous.externalBitrate
                currentExternalSourceID = previous.externalSourceID
                servedQuality = previous.servedQuality
                servedQishuiQualityOption = previous.qishuiOption
                streamOrigin = previous.streamOrigin
                pinnedSource = previous.pinnedSource
                localAudioPlaybackKind = previous.localKind
                duration = previous.duration
                engineInstallationID = UUID()
                bindEngineCallbacks(
                    track: track, generation: generation,
                    installationID: engineInstallationID,
                    sourceID: previous.externalSourceID,
                    remoteURL: previous.audioURL.flatMap {
                        $0.isFileURL ? nil : $0
                    },
                    durationMS: nil)
                isBuffering = engine.state == .loading
                progress = livePlaybackTime
                updateLyricsCursor(at: progress)
                NowPlayingManager.shared.updateElapsed(
                    progress, rate: Double(engine.rate))
                PlaybackDiagnostics.note(
                    "seamless switch rolled back \(track.id) fade \(fadeFailure)")
                ToastCenter.shared.show(
                    String(localized: "切换失败，继续原音源"))
                return .failedKeepCurrent
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        releaseOutgoingResources()
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              engine.hasCurrentItem else { return .superseded }
        if let error = engine.error {
            // The new deck failed inside the fade, while its failure
            // callback was still owned by this switch: hand it to the
            // ordinary failure path now instead of leaving it silent.
            if let sourceID = state.externalSourceID {
                handleExternalItemFailure(
                    track: track, generation: generation,
                    sourceID: sourceID, error: error)
            } else {
                handleItemFailure(
                    track: track, generation: generation,
                    remoteURL: remoteURL, durationMS: durationMS,
                    error: error)
            }
            return .superseded
        }
        return .committed
    }

    /// Routes the active deck's events to the song it plays. Called for every
    /// load and again when an AutoMix hand-over gives playback to the next
    /// song, so a late event from either can only reach its own song.
    private func bindEngineCallbacks(track: Track, generation: Int, installationID: UUID,
                                     sourceID: AudioSourceID?, remoteURL: URL?, durationMS: Int?) {
        engine.onStateChanged = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            if self.isPlaying, self.engine.state != .idle {
                PlaybackDiagnostics.note("engine \(self.engine.state) at=\(Int(self.livePlaybackTime)) app=\(Self.appStateName)")
            }
            self.isBuffering = self.engine.state == .loading
            self.updateLyricsCursor(at: self.livePlaybackTime)
            NowPlayingManager.shared.updateElapsed(self.livePlaybackTime, rate: Double(self.engine.rate))
        }
        engine.onSeekCompleted = { [weak self] seekGeneration in
            guard let self, installationID == self.engineInstallationID else { return }
            self.finishSeek(generation: seekGeneration)
        }
        engine.onEnded = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            self.progress = self.engine.currentPlaybackTime ?? self.duration
            self.handleItemEnded()
        }
        engine.onFailure = { [weak self] error in
            guard let self else { return }
            // Decided now, while the load that owns this failure is still
            // waiting: by the time the task below runs, the opener has already
            // cleared its flag and is retrying, and the failure must not be
            // handled a second time.
            let ownedByLoader = self.isReplacingQualityStream || self.openingExternalGeneration == generation
            // Leave the delegate stack before replacing/discarding its player.
            Task { @MainActor in
                guard generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
                // A quality replacement owns its rollback. It must not trigger
                // the ordinary failure path that may advance to another song.
                guard !ownedByLoader else { return }
                if let sourceID {
                    self.handleExternalItemFailure(track: track, generation: generation, sourceID: sourceID, error: error)
                } else {
                    self.handleItemFailure(track: track, generation: generation, remoteURL: remoteURL,
                                           durationMS: durationMS, error: error)
                }
            }
        }
    }

    private func handleExternalItemFailure(
        track: Track,
        generation: Int,
        sourceID: AudioSourceID,
        error: Error
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentExternalSourceID == sourceID
        else { return }

        noteFailure(source: sourceID, reason: PlaybackFailure.describe(error))
        PlaybackDiagnostics.note("stream failed \(track.id) source=\(sourceID.rawValue) at=\(Int(progress)): \(PlaybackFailure.describe(error))")
        let resumeAt = progress > 1 ? progress : 0
        let pin = pinnedSource.flatMap { $0.trackID == track.id ? $0.pin : nil }
        currentExternalSourceID = nil
        externalSource = nil
        clearEngine()
        releaseCurrentPlaybackResources()
        AudioSpectrum.shared.beginPreparing()

        guard isPlaying else {
            return
        }
        Task {
            await attempts.streamFailed(sourceID, pin: pin, track: track, error: error)
            guard generation == resolveGeneration else { return }
            openAnotherSource(track, generation: generation, reason: nil, requiresActivePlayback: true, resumeAt: resumeAt)
        }
    }

    /// The stream that was playing is beyond saving: try every source not yet
    /// tried, or say why nothing plays.
    private func openAnotherSource(_ track: Track, generation: Int, reason: Error?,
                                   requiresActivePlayback: Bool, resumeAt: TimeInterval) {
        Task {
            if let reason, ConnectivityFailure.matches(reason),
               let lease = await acquireOfflineLease(for: track, generation: generation) {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return
            }
            guard generation == resolveGeneration else { return }
            let official = PlaybackSourceResolver.Official(error: reason)
            guard let rest = await openResolvedSource(track, official: official, generation: generation,
                                                      requiresActivePlayback: requiresActivePlayback,
                                                      resumeAt: resumeAt) else { return }
            guard generation == resolveGeneration, rest.url == nil else { return }
            handleUnplayable(track)
        }
    }

    /// The song is playing for real: the failure streak is over.
    private func itemBecameReady(generation: Int) {
        guard generation == resolveGeneration else { return }
        consecutiveFailures = 0
    }

    /// A NetEase stream or a cached file failed. The song gets one reload,
    /// resuming where it stopped: on the CDN twin when the host could not be
    /// reached (the caching loader already swaps hosts itself, so this covers
    /// streams that bypass it), otherwise from a freshly resolved URL, since a
    /// signature may have expired, the network changed, or the local file
    /// was bad. With no network at all, or when the reload fails for lack of
    /// one, a downloaded copy takes over; any other second failure goes to the
    /// third-party sources, then skips.
    private func handleItemFailure(
        track: Track,
        generation: Int,
        remoteURL: URL?,
        durationMS: Int?,
        error: Error?
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentExternalSourceID == nil
        else { return }

        PlaybackDiagnostics.note("stream failed \(track.id) source=official at=\(Int(progress)): \(error.map(PlaybackFailure.describe) ?? "?")")
        clearEngine()
        releaseCurrentPlaybackResources()
        let connectivity = error.map(ConnectivityFailure.matches) ?? false

        guard itemRetryGeneration != generation else {
            if connectivity, usesOfflineQueue {
                handleConnectivityItemFailure(track: track, generation: generation)
                return
            }
            openAnotherSource(track, generation: generation, reason: error, requiresActivePlayback: false,
                              resumeAt: progress > 1 ? progress : 0)
            return
        }
        itemRetryGeneration = generation
        let twin = remoteURL.flatMap { url in
            error.flatMap { NeteaseCDNHost.failover(from: url, after: $0) }
        }
        // No network at all: the downloaded copy is the only way on.
        if twin == nil, connectivity, usesOfflineQueue {
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        AudioSpectrum.shared.beginPreparing()
        let resumeAt = progress > 1 ? progress : 0
        zzTrace("itemFailure resumeAt=\(resumeAt) error=\(String(describing: error))")
        Task {
            if let twin {
                _ = await loadResolvedURL(track, url: twin, durationMS: durationMS, generation: generation, resumeAt: resumeAt)
            } else {
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: remoteURL == nil, resumeAt: resumeAt)
            }
        }
    }

    private func releaseAudioCacheLease(_ leaseID: UUID) {
        Task {
            do {
                try await AudioCache.shared.release(leaseID)
            } catch {
                print("Audio cache could not release its playback lease: \(error)")
            }
        }
    }

    private func releaseCurrentPlaybackResources() {
        let cacheLease = audioCacheLease
        audioCacheLease = nil
        streamCache?.cancel()
        streamCache = nil
        if let cacheLease {
            releaseAudioCacheLease(cacheLease)
        }
        releaseOfflineLease()
    }

    /// Parses off the main thread, like the interim-lyrics path, and only
    /// publishes if the request that asked is still the current one.
    /// Returns whether the parsed lyrics were shown.
    @discardableResult
    private func displayLyrics(_ response: LyricResponse, track: Track?,
                               isCurrent: @MainActor () -> Bool) async -> Bool {
        let parsed = await Task.detached(priority: .userInitiated) {
            LyricsParser.parse(response, track: track)
        }.value
        guard isCurrent() else { return false }
        lyrics = parsed
        return true
    }

    func selectLyricsSource(_ source: LyricsSource) async {
        guard let track = currentTrack else { return }
        lyricsLoad?.task.cancel()
        lyricsLoad = nil
        source.save(for: track.id)
        await loadLyrics(for: track, generation: resolveGeneration, userInitiated: true)
        scheduleLyricsResync()
    }

    func loadCurrentLyricsIfNeeded() async {
        guard lyrics == nil, let track = currentTrack else { return }
        await loadLyrics(for: track, generation: resolveGeneration)
    }

    /// The lyrics page's 重新加载 button: a real retry. It must not be
    /// answered by a kept "none found" entry or a recently failed AMLL
    /// index download — that made the button do nothing after a cache
    /// clear poisoned the negative entry.
    func reloadCurrentLyrics() async {
        guard let track = currentTrack else { return }
        lyricsLoad?.task.cancel()
        lyricsLoad = nil
        await AMLLLyricsIndex.shared.resetFailure()
        await loadLyrics(for: track, generation: resolveGeneration, userInitiated: true)
        scheduleLyricsResync()
    }

    private func loadLyrics(for track: Track, generation: Int, userInitiated: Bool = false) async {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        if let pending = lyricsLoad, pending.trackID == track.id, pending.generation == generation {
            await pending.task.value
            return
        }
        lyricsLoad?.task.cancel()
        lyricsLoadFailed = false
        // Owned by the player, so closing the lyric view does not cancel a
        // useful request. Startup and presentation share this same task.
        let requestID = UUID()
        lyricsRequestID = requestID
        let source = LyricsSource.saved(for: track.id)
        if lyrics == nil { lyricsSource = source }
        lyricsSourceLoading = true
        let task = Task { await fetchLyrics(for: track, generation: generation, source: source, requestID: requestID, userInitiated: userInitiated) }
        lyricsLoad = (track.id, generation, requestID, task)
        await task.value
        if lyricsLoad?.requestID == requestID {
            lyricsLoad = nil
        }
    }

    private func fetchLyrics(for track: Track, generation: Int, source: LyricsSource, requestID: UUID, userInitiated: Bool) async {
        defer { if lyricsRequestID == requestID { lyricsSourceLoading = false } }
        func isCurrent() -> Bool {
            lyricsRequestID == requestID && generation == resolveGeneration && currentTrack?.id == track.id
        }
        // Lyrics kept with a download or a cached copy show at once; offline
        // they are all there is, whichever source they came from. A source
        // the listener just picked is asked even when a copy is kept.
        let scope = DownloadManager.scope
        let offline = usesOfflineQueue
        let activeProviders = LyricsSource.activeProviders
        var showedStored = false
        if offline || !userInitiated, let stored = await OfflineMetadataStore.shared.lyrics(trackID: track.id, scope: scope),
           offline || stored.requested == source.rawValue {
            guard !Task.isCancelled, isCurrent() else { return }
            await showStoredLyrics(stored, source: source, track: track, isCurrent: isCurrent)
            guard isCurrent() else { return }
            showedStored = stored.response != nil
            if offline || stored.isFresh(activeProviders: activeProviders) { return }
        }
        let checks = LyricsSourceChecks()
        do {
            guard !offline else { throw URLError(.notConnectedToInternet) }
            let selection = try await AlternativeLyricsAPI.resolve(track: track, source: source, onUpdate: { [weak self] interim in
                let parsed = await Task.detached(priority: .userInitiated) {
                    LyricsParser.parse(interim.response, track: track)
                }.value
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == track.id else { return }
                    self.lyrics = parsed
                    self.lyricsSource = source
                    self.resolvedLyricsSource = interim.source
                    self.updateLyricsCursor(at: self.livePlaybackTime)
                }
            }, onChecked: { [weak self] checked, hasLyrics in
                await checks.record(checked, hasLyrics)
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == track.id else { return }
                    if hasLyrics {
                        self.lyricsSourcesWithoutLyrics.remove(checked)
                    } else {
                        self.lyricsSourcesWithoutLyrics.insert(checked)
                    }
                }
            })
            guard !Task.isCancelled, isCurrent() else { return }
            guard await displayLyrics(selection.response, track: track, isCurrent: isCurrent) else { return }
            lyricsSource = source
            resolvedLyricsSource = selection.source
            updateLyricsCursor(at: livePlaybackTime)
            await keepLyrics(OfflineLyrics(requested: source, selection: selection, checks: await checks.values,
                                           activeProviders: LyricsSource.activeProviders), for: track)
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            if (error as? AlternativeLyricsAPI.Failure) == .noMatch {
                // "None found" is worth keeping too, so the song does not search again.
                await keepLyrics(OfflineLyrics(requested: source, selection: nil, checks: await checks.values,
                                               activeProviders: LyricsSource.activeProviders), for: track)
                guard isCurrent() else { return }
            }
            lyricsLoadFailed = lyrics == nil
            // Keep the displayed lyrics and their selection if a replacement fails.
            if lyrics != nil { lyricsSource.save(for: track.id) }
            // A refresh of kept lyrics fails quietly: they are still showing.
            guard !(showedStored && !userInitiated) else { return }
            if let message = source.failureToast(for: error, userInitiated: userInitiated, keptLyrics: !(lyrics?.isEmpty ?? true)) {
                ToastCenter.shared.show(message)
            }
        }
    }

    /// Shows lyrics kept on disk, as a finished load would.
    private func showStoredLyrics(_ stored: OfflineLyrics, source: LyricsSource, track: Track,
                                  isCurrent: @MainActor () -> Bool) async {
        for (raw, hasLyrics) in stored.checks {
            guard let checked = LyricsSource(rawValue: raw) else { continue }
            if hasLyrics { lyricsSourcesWithoutLyrics.remove(checked) } else { lyricsSourcesWithoutLyrics.insert(checked) }
        }
        guard let response = stored.response else {
            lyricsLoadFailed = lyrics == nil
            return
        }
        guard await displayLyrics(response, track: track, isCurrent: isCurrent) else { return }
        lyricsSource = LyricsSource(rawValue: stored.requested) ?? source
        resolvedLyricsSource = stored.source.flatMap(LyricsSource.init(rawValue:))
        lyricsLoadFailed = false
        updateLyricsCursor(at: livePlaybackTime)
    }

    /// Keeps a song's lyrics with its download or cached copy, and its record
    /// and artwork with them. Only for songs that can play offline.
    private func keepLyrics(_ lyrics: OfflineLyrics, for track: Track) async {
        // Only songs that can actually play offline keep display data:
        // downloads, or songs already in the audio cache. A song merely
        // played (not cached) leaves nothing behind; if its cache copy
        // lands later, keepPlaybackData fetches the lyrics then.
        let cachedIDs = SettingsManager.shared.enableAudioCache ? ((try? await AudioCache.shared.cachedTrackIDs()) ?? []) : []
        let cached = cachedIDs.contains(track.id)
        guard cached || DownloadManager.shared.isDownloaded(trackID: track.id) else { return }
        let scope = DownloadManager.scope
        try? await OfflineMetadataStore.shared.saveLyrics(lyrics, trackID: track.id, scope: scope)
        await QueuePrefetcher.keepPlaybackData(track: track)
    }

    // MARK: - AutoMix (MeloX)

    private let autoMixAnalyzer = AutoMixAudioAnalyzer()
    private var autoMix: AutoMixPlaybackCoordinator!
    /// The running hand-over, for the now-playing quality badge.
    let autoMixStatus = AutoMixTransitionStatus()
    private var lastAutoMixCheck = ContinuousClock.now
    private var autoMixSettingObservation: AnyCancellable?
    /// The outgoing song's leases and cache writer: its deck keeps reading
    /// the file (or the stream keeps arriving) until the fade has finished.
    private var outgoingResources: (cacheLease: UUID?, offlineLease: OfflinePlaybackLease?,
                                    streamCache: StreamingAudioCacheWriter?)?

    private func setUpAutoMix() {
        autoMix = AutoMixPlaybackCoordinator(
            engine: engine, analyzer: autoMixAnalyzer,
            resolve: { [weak self] track in
                guard let self else { throw CancellationError() }
                return try await self.resolveAutoMixSource(for: track)
            },
            discard: { [weak self] incoming in self?.discardAutoMixSource(incoming) },
            vocalIntervals: { [weak self] track in
                await self?.autoMixVocalIntervals(for: track) ?? []
            })
        autoMix.onTransitionBegan = { [weak self] context, plan in
            guard let self, context.outgoingTrackID == self.currentTrack?.id else { return }
            PlaybackDiagnostics.note("automix begin \(context.outgoingTrackID)->\(context.incoming.id) "
                + "\(plan.kind.rawValue) at=\(Int(self.livePlaybackTime))")
            self.autoMixStatus.begin(incomingTitle: context.incoming.name)
        }
        autoMix.onTransitionProgress = { [weak self] progress in
            self?.autoMixStatus.update(progress: progress)
        }
        autoMix.onPlaybackHandoff = { [weak self] context in self?.adoptAutoMixTrack(context) }
        autoMix.onTransitionCompleted = { [weak self] context in
            guard let self else { return }
            PlaybackDiagnostics.note("automix done \(context.incoming.id)")
            self.autoMixStatus.end()
            self.releaseOutgoingResources()
        }
        autoMixSettingObservation = SettingsManager.shared.$automixEnabled
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                if !enabled { self?.cancelAutoMixPreparation() }
            }
    }

    /// The song the player would move to on its own, when a hand-over into it
    /// is possible: not a trial, a repeated song, the offline queue, personal
    /// FM (fetched on demand) or the end of a Qishui feed.
    private func autoMixTarget() -> Track? {
        guard !isTrial, repeatMode != .one, !isFMMode, !usesOfflineQueue, pendingQishuiScene == nil,
              sleepTimer.state != .endOfCurrentTrack else { return nil }
        // No queue position and nothing inserted: there is no "next" yet.
        guard currentIndex >= 0 || !playNextList.isEmpty else { return nil }
        return nextCandidates(limit: 1).first?.track
    }

    /// Sung intervals from timed lyrics for AutoMix vocal avoidance.
    /// The outgoing song uses its already-loaded lyrics; the incoming
    /// song only uses lyrics stored locally with its download/cache —
    /// a transition never triggers a network lyrics fetch.
    private func autoMixVocalIntervals(for track: Track) async -> [AutoMixVocalInterval] {
        let parsed: ParsedLyrics?
        if currentTrack?.id == track.id {
            parsed = lyrics
        } else if let stored = await OfflineMetadataStore.shared.lyrics(
            trackID: track.id, scope: DownloadManager.scope),
                  let response = stored.response {
            // Off the main thread, and without romaji/furigana annotation:
            // vocal intervals only need line text, times and word timings.
            parsed = await Task.detached(priority: .userInitiated) {
                LyricsParser.parse(response, track: track, includeAnnotations: false)
            }.value
        } else {
            parsed = nil
        }
        guard let parsed, !parsed.isInstrumental else { return [] }
        let lines = parsed.lines.filter {
            !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return lines.enumerated().compactMap { index, line in
            let wordEnd = line.words?.map(\.end).max()
            let nextStart = index + 1 < lines.count
                ? lines[index + 1].time : line.time + 6
            let end = min(wordEnd ?? nextStart, line.time + 8)
            guard end > line.time else { return nil }
            return AutoMixVocalInterval(start: line.time, end: end)
        }
    }

    private func prepareAutoMixIfNeeded() {
        guard let track = currentTrack, let url = currentAudioURL else { return }
        let enabled = SettingsManager.shared.automixEnabled && !isSwitchingAudioQuality && pendingSeek == nil
        let target = enabled ? autoMixTarget() : nil
        guard let target else {
            cancelAutoMixPreparation()
            return
        }
        autoMix.prepareIfNeeded(
            isEnabled: true,
            isPlaying: isPlaying && engine.state == .playing,
            repeatsCurrentSong: repeatMode == .one,
            outgoing: track,
            outgoingSource: PlaybackSource(url: url, format: url.pathExtension.isEmpty ? nil : url.pathExtension),
            outgoingSourceIsLocal: url.isFileURL,
            outgoingDuration: duration,
            outgoingProgress: livePlaybackTime,
            incoming: target,
            configuration: AutoMixPreferences.shared.configuration)
    }

    /// Drops a preparation that has not started; a running hand-over goes on.
    private func cancelAutoMixPreparation() {
        guard !autoMixStatus.isActive else { return }
        autoMix?.cancelPreparation()
    }

    /// Stops AutoMix outright: a hard track change, a seek or a new load.
    private func cancelAutoMix() {
        autoMix?.cancel()
        autoMixStatus.end()
        releaseOutgoingResources()
    }

    private func releaseOutgoingResources() {
        guard let resources = outgoingResources else { return }
        outgoingResources = nil
        resources.streamCache?.cancel()
        if let lease = resources.cacheLease { releaseAudioCacheLease(lease) }
        if let lease = resources.offlineLease { Task { try? await OfflineStore.shared.release(lease) } }
    }

    /// The next song through the same chain as playback: a download, a
    /// cached copy good enough for the wanted tier, then the sources. A
    /// stream is mirrored into the song cache as an ordinary load is.
    private func resolveAutoMixSource(for track: Track) async throws -> AutoMixIncomingSource {
        let incoming = try await resolveAutoMixIncomingSource(for: track)
        incoming.spectrumChannel = AudioSpectrum.shared.makeDetachedChannel()
        return incoming
    }

    private func resolveAutoMixIncomingSource(for track: Track) async throws -> AutoMixIncomingSource {
        let settings = SettingsManager.shared
        let wanted = settings.preferredPlaybackQuality.rawValue
        let goal = QualityRace.Goal.current
        // Downloaded copies play directly here too (see `resolveAndLoad`):
        // no quality gate on an explicit download.
        if let lease = try? await OfflineStore.shared.acquire(
            accountScope: DownloadManager.scope, trackID: track.id, preferredQuality: wanted,
            accepts: nil) {
            return AutoMixIncomingSource(
                source: PlaybackSource(url: lease.url, format: lease.url.pathExtension),
                isLocal: true,
                servedQuality: AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality),
                durationMS: Int(lease.descriptor.duration * 1000),
                offlineLease: lease)
        }
        try Task.checkCancellation()
        if settings.enableAudioCache, let cached = await goodCachedCopy(of: track, goal: goal) {
            let lease = await AudioCache.shared.retain(cached)
            var name: String?
            if case .external(let source) = cached.metadata.source { name = source }
            return AutoMixIncomingSource(
                source: PlaybackSource(url: cached.fileURL, format: cached.fileURL.pathExtension),
                isLocal: true,
                servedQuality: AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality),
                durationMS: nil,
                externalSourceName: name,
                externalQualityTitle: name == nil ? nil : cachedQualityTitle(cached, track: track),
                cacheLease: lease)
        }
        try Task.checkCancellation()
        let resolution = await PlaybackSourceResolver.resolve(track, purpose: .prefetch)
        try Task.checkCancellation()
        guard let url = resolution.url, !resolution.isTrial else { throw AutoMixPreparationError.itemFailed(nil) }
        let external = resolution.external
        let data = resolution.data
        let served = external?.quality?.rawValue ?? data?.resolvedAudioQuality?.rawValue ?? data?.level
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)
        let quality = served.flatMap(AudioQuality.init(rawValue:))
        let incoming = AutoMixIncomingSource(
            source: PlaybackSource(
                url: remote, format: remote.pathExtension.isEmpty ? nil : remote.pathExtension,
                bufferDuration: !remote.isFileURL && [.lossless, .hires, .jyeffect, .sky, .jymaster].contains(quality)
                    ? 16 : 8),
            isLocal: remote.isFileURL,
            servedQuality: served,
            durationMS: external == nil ? data?.time : nil,
            externalSourceID: external?.id,
            externalSourceName: external?.displayName,
            externalQualityTitle: external?.title,
            externalBitrate: external?.bitrate)
        if !remote.isFileURL, settings.enableAudioCache, !ContentDecryption.isEncrypted(remote) {
            let generation = resolveGeneration
            let installationID = engineInstallationID
            incoming.streamCache = await StreamingAudioCacheWriter.make(
                url: remote, track: track,
                requestedQuality: settings.alwaysHighestAudioQuality ? (served ?? wanted) : wanted,
                servedQuality: served,
                source: external.map { AudioCacheSource.external($0.displayName) } ?? .netease,
                servedBitrate: external?.bitrate,
                origin: AudioCacheOrigin(sourceID: external?.id, pin: external?.pin, bestFor: .current),
                onProgress: { [weak self] progress in
                    guard let self, generation == self.resolveGeneration,
                          installationID == self.engineInstallationID,
                          self.currentTrack?.id == track.id else { return }
                    self.currentTrackCacheProgress = progress
                },
                onCompleted: { [weak self] in
                    guard let self, generation == self.resolveGeneration,
                          installationID == self.engineInstallationID,
                          self.currentTrack?.id == track.id else { return }
                    self.currentTrackCacheProgress = nil
                    self.engine.httpDataSink = nil
                    if self.localAudioPlaybackKind == nil {
                        self.localAudioPlaybackKind = .cached
                    }
                })
        }
        return incoming
    }

    /// Releases what an unused preparation held. Safe to call twice.
    private func discardAutoMixSource(_ incoming: AutoMixIncomingSource) {
        incoming.streamCache?.cancel()
        incoming.streamCache = nil
        incoming.spectrumChannel = nil
        if let lease = incoming.cacheLease { releaseAudioCacheLease(lease) }
        incoming.cacheLease = nil
        if let lease = incoming.offlineLease { Task { try? await OfflineStore.shared.release(lease) } }
        incoming.offlineLease = nil
    }

    /// Moves the queue onto `track` the way an automatic advance would,
    /// without loading anything. False when `track` is no longer next.
    private func advanceQueueForAutoMix(to track: Track) -> Bool {
        guard let next = nextCandidates(limit: 1).first, next.track.id == track.id else {
            return false
        }
        switch next.origin {
        case .inserted:
            playNextList.removeFirst()
        case .queue(let index):
            guard currentIndex >= 0 else { return false }
            currentIndex = index
        case .fm:
            return false
        }
        return true
    }

    /// The transition midpoint: the incoming deck now carries playback, and
    /// the player takes its song over — the same state `startPlaying` sets,
    /// without touching the engine.
    private func adoptAutoMixTrack(_ context: PreparedAutoMixContext) {
        let track = context.incoming
        let incoming = context.source
        guard context.outgoingTrackID == currentTrack?.id else { return }
        if !advanceQueueForAutoMix(to: track) {
            PlaybackDiagnostics.note("automix handoff \(track.id) is no longer next; adopting it anyway")
        }
        PlaybackDiagnostics.note("automix handoff \(context.outgoingTrackID)->\(track.id) "
            + "source=\(incoming.externalSourceID?.rawValue ?? "official") local=\(incoming.isLocal)")
        scrobbleIfNeeded(completed: true)
        LoudnessNormalizer.shared.beginTrack(id: track.id)

        releaseOutgoingResources()
        outgoingResources = (audioCacheLease, offlinePlaybackLease, streamCache)
        audioCacheLease = incoming.cacheLease
        offlinePlaybackLease = incoming.offlineLease
        streamCache = incoming.streamCache
        if offlinePlaybackLease != nil {
            localAudioPlaybackKind = .downloaded
        } else if audioCacheLease != nil {
            localAudioPlaybackKind = .cached
        } else {
            localAudioPlaybackKind = nil
        }
        currentTrackCacheProgress = nil
        if let spectrumChannel = incoming.spectrumChannel {
            AudioSpectrum.shared.activate(spectrumChannel)
        }
        incoming.cacheLease = nil
        incoming.offlineLease = nil
        incoming.streamCache = nil
        incoming.spectrumChannel = nil

        trackResolution?.task.cancel()
        trackResolution = nil
        fmLoadID = nil
        // A track change like any other: drop waiting/scene intent (the
        // batch itself survives), then re-check below once this song is
        // current.
        qishuiLoader.noteTrackChanged()
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = true
        pendingAutoAdvance = false
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        resolveGeneration += 1
        let generation = resolveGeneration
        engineInstallationID = UUID()
        pendingSeek = nil
        progress = engine.currentPlaybackTime ?? 0
        duration = incoming.durationMS.map { TimeInterval($0) / 1000 } ?? track.duration
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = incoming.externalSourceName
        externalQualityTitle = incoming.externalQualityTitle
        externalBitrate = incoming.externalBitrate
        servedQuality = incoming.servedQuality
        reportingBitrate = incoming.externalBitrate.map { $0 / 1000 }
        currentExternalSourceID = incoming.externalSourceID
        pinnedSource = nil
        attempts.reset()
        playbackFailure = nil
        itemRetryGeneration = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        lyricsCursor.activeIndex = nil
        consecutiveFailures = 0
        currentAudioURL = incoming.source.url
        bindEngineCallbacks(track: track, generation: generation, installationID: engineInstallationID,
                            sourceID: incoming.externalSourceID,
                            remoteURL: incoming.source.url.isFileURL ? nil : incoming.source.url,
                            durationMS: incoming.durationMS)
        isBuffering = engine.state == .loading
        NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: Double(engine.rate))
        updateLyricsCursor(at: progress)
        lyricsCursor.seekRevision &+= 1
        if isPlaying { scrobbleStartIfNeeded() }
        persistState()
        Task { await loadLyrics(for: track, generation: generation) }
        scheduleUpdatePrefetch()
        checkQishuiPrefetch()
    }

    // MARK: - Offline playback

    /// The signed-in account a quality switch started under.
    private var offlineAccountScope: String? { AccountStore.shared.offlineScope }
    private var usesOfflineQueue: Bool { networkState.isKnown && !networkState.connected }

    /// The upcoming order, derived once in `PlaybackQueuePlan` — prefetch,
    /// AutoMix targeting and the AutoMix queue hand-over all read it here
    /// instead of re-deriving "what is next" their own way.
    private func nextCandidates(limit: Int = .max) -> [PlaybackQueueCandidate] {
        PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                               fm: fmUpcoming, isFM: isFMMode,
                               repeatAll: repeatMode == .all && source.qishuiFeed == nil, limit: limit)
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    private func observePrefetchInputs() {
        let player: [AnyPublisher<Void, Never>] = [
            $queue.map { _ in }.eraseToAnyPublisher(), $shuffledQueue.map { _ in }.eraseToAnyPublisher(),
            $shuffleEnabled.map { _ in }.eraseToAnyPublisher(), $playNextList.map { _ in }.eraseToAnyPublisher(),
            $currentIndex.map { _ in }.eraseToAnyPublisher(), $currentTrack.map { _ in }.eraseToAnyPublisher(),
            $fmUpcoming.map { _ in }.eraseToAnyPublisher(), $isFMMode.map { _ in }.eraseToAnyPublisher(),
            $repeatMode.map { _ in }.eraseToAnyPublisher(), $isPlaying.map { _ in }.eraseToAnyPublisher(),
            $isBuffering.map { _ in }.eraseToAnyPublisher(),
            $currentTrackCacheProgress.map { _ in }.eraseToAnyPublisher(),
            $localAudioPlaybackKind.map { _ in }.eraseToAnyPublisher(),
            $duration.map { _ in }.eraseToAnyPublisher(),
        ]
        let environment: [AnyPublisher<Void, Never>] = [
            DownloadManager.shared.$network.map { _ in }.eraseToAnyPublisher(),
            DownloadManager.shared.$jobs.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$enableAudioCache.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$wifiPrefetchCount.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$cellularPrefetchCount.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$audioQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$wifiPlaybackQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$cellularPlaybackQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$alwaysHighestAudioQuality.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(player + environment)
            .sink { [weak self] _ in self?.scheduleUpdatePrefetch() }
            .store(in: &prefetchObservations)
        // The fallback gate counts continuous stable playback, so a pause or
        // a buffering spell ends the stretch where it happens, not whenever
        // the coalesced gate update next runs. `@Published` emits the new
        // value before it lands, which is what these sinks act on. A pause
        // also drops a low-water closure no recovery event will clear while
        // paused; a still-low ring re-reports and closes the gate again.
        $isPlaying.removeDuplicates()
            .sink { [weak self] playing in
                guard !playing else { return }
                self?.resetPrefetchFallback()
                self?.prefetchLowWaterClosed = false
            }
            .store(in: &prefetchObservations)
        $isBuffering.removeDuplicates()
            .sink { [weak self] buffering in
                if buffering { self?.resetPrefetchFallback() }
            }
            .store(in: &prefetchObservations)
    }

    private func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    /// Buffering holds the window rather than ending it: a seek or a song
    /// change buffers briefly, and ending the window there threw away the
    /// sources' answers (several scripts and platforms each) only to ask
    /// for the same songs again a moment later.
    private func updatePrefetch() {
        let prefetchCount = SettingsManager.shared.preferredPrefetchCount(expensiveNetwork: networkState.expensive)
        let allowsExpensive = SettingsManager.shared.cellularPrefetchCount > 0
        guard isPlaying, SettingsManager.shared.enableAudioCache,
              prefetchCount > 0,
              let current = currentTrack,
              QueuePrefetcher.permits(network: networkState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                      allowsExpensive: allowsExpensive)
        else { queuePrefetcher.update(nil); return }
        guard !SettingsManager.shared.alwaysHighestAudioQuality else { queuePrefetcher.update(nil); return }
        let upcoming = PrefetchLimits(tracks: prefetchCount).window(nextCandidates().map(\.track))
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let pending = Set(DownloadManager.shared.pendingJobs.map(\.track.id))
        let gate = prefetchGate(current: current)
        queuePrefetcher.update(.init(currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.preferredPlaybackQuality.rawValue,
                                     pendingDownloadTrackIDs: pending,
                                     maxTracks: prefetchCount,
                                     allowsExpensiveNetwork: networkState.expensive && allowsExpensive),
                              held: gate.downloadHeld, resolveHeld: gate.resolveHeld)
    }

    /// The two-stage prefetch gate for the current song. Encrypted or trial
    /// streams report no cache progress; for those, a continuous stretch of
    /// stable playback opens the gate as a fallback.
    private func prefetchGate(current: Track) -> (downloadHeld: Bool, resolveHeld: Bool) {
        if prefetchGateTrackID != current.id {
            prefetchGateTrackID = current.id
            prefetchLowWaterClosed = false
            resetPrefetchFallback()
            prefetchGateLogState = nil
        }
        let progress = currentTrackCacheProgress
        let isLocal = localAudioPlaybackKind != nil
        let fallbackOpen = prefetchFallbackOpen(current: current, progress: progress, isLocal: isLocal)
        let leadSeconds = PlaybackBandwidthGate.leadSeconds(
            progress: progress, duration: duration, playhead: livePlaybackTime)
        // Repeat-one's next song is this one, already playing: its draining
        // ring must not hold the gate, and the restart seek clears any
        // closure an earlier mode left behind.
        let lowWaterHeld = prefetchLowWaterClosed && repeatMode != .one
        let (downloadHeld, resolveHeld) = PlaybackBandwidthGate.prefetchHeld(
            isLocal: isLocal, fallbackOpen: fallbackOpen, progress: progress,
            leadSeconds: leadSeconds, isBuffering: isBuffering, lowWaterHeld: lowWaterHeld)
        let logState = "resolve=\(!resolveHeld) download=\(!downloadHeld)"
        if logState != prefetchGateLogState {
            prefetchGateLogState = logState
            PlaybackDiagnostics.note("prefetch gate \(logState) track=\(current.id) "
                + "progress=\(progress.map { String(format: "%.2f", $0) } ?? "none") "
                + "lead=\(Int(leadSeconds))s local=\(isLocal) fallback=\(fallbackOpen) "
                + "lowWater=\(lowWaterHeld) buffering=\(isBuffering)")
        }
        return (downloadHeld, resolveHeld)
    }

    /// Whether the no-progress fallback has earned its opening: one
    /// uninterrupted stretch of actually-playing, not-buffering playback of
    /// this load of this track since the last seek. Pause, buffering and
    /// seek reset the stretch where they happen (see `observePrefetchInputs`
    /// and `seek`), and a same-track restart is a new load identity, so none
    /// of them can borrow time from before.
    private func prefetchFallbackOpen(current: Track, progress: Double?, isLocal: Bool) -> Bool {
        guard progress == nil, !isLocal, isPlaying, !isBuffering,
              engine.state == .playing, let loadID = engine.itemID else {
            resetPrefetchFallback()
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let fallback = prefetchFallback,
           fallback.trackID == current.id,
           fallback.seekGeneration == prefetchSeekGeneration,
           fallback.loadID == loadID {
            return now - fallback.stableSince >= PlaybackBandwidthGate.fallbackStableSeconds
        }
        resetPrefetchFallback()
        let fallback = PrefetchFallback(trackID: current.id,
                                        seekGeneration: prefetchSeekGeneration,
                                        loadID: loadID, stableSince: now)
        prefetchFallback = fallback
        prefetchFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(PlaybackBandwidthGate.fallbackStableSeconds
                                                 + PlaybackBandwidthGate.fallbackWakeMarginSeconds))
            guard let self, !Task.isCancelled,
                  self.prefetchFallback?.trackID == fallback.trackID,
                  self.prefetchFallback?.seekGeneration == fallback.seekGeneration,
                  self.prefetchFallback?.loadID == fallback.loadID,
                  self.prefetchFallback?.stableSince == fallback.stableSince,
                  self.isPlaying, !self.isBuffering,
                  self.engine.state == .playing, self.engine.itemID == fallback.loadID
            else { return }
            self.scheduleUpdatePrefetch()
        }
        return false
    }

    private func resetPrefetchFallback() {
        prefetchFallback = nil
        prefetchFallbackTask?.cancel()
        prefetchFallbackTask = nil
    }

    /// Rebuffer / low-water events from the render processor: diagnostics,
    /// and low water closes the prefetch gate until the ring recovers past
    /// the higher threshold. Events are stamped with the load and track
    /// that produced them; anything from a previous song is dropped, so a
    /// queued low-water report cannot close the new song's gate. Logging is
    /// on transitions only: the processor re-reports a continuing low-water
    /// state several times a second, and none of those repeats may reach
    /// the run log or reschedule the gate.
    private func handleBufferEvent(_ event: AudioBufferEvent) {
        guard event.loadID == engine.itemID else { return }
        if let trackID = event.trackID, trackID != currentTrack?.id { return }
        switch event.kind {
        case let .rebufferBegan(level, required, buffered, count):
            PlaybackDiagnostics.note("rebuffer began level=\(level) required=\(required)s "
                + "buffered=\(String(format: "%.2f", buffered))s count=\(count) track=\(event.trackID ?? 0)")
            if count >= 3 { switchSourceAfterRebuffering(count: count) }
        case let .rebufferEnded(durationSeconds, count):
            PlaybackDiagnostics.note("rebuffer ended after=\(String(format: "%.2f", durationSeconds))s count=\(count)")
        case let .lowWater(buffered):
            guard repeatMode != .one, !prefetchLowWaterClosed else { return }
            if let seekAt = lastPrefetchSeekAt,
               ProcessInfo.processInfo.systemUptime - seekAt < PlaybackBandwidthGate.staleLowWaterGraceSeconds {
                return
            }
            prefetchLowWaterClosed = true
            PlaybackDiagnostics.note("low water buffered=\(String(format: "%.2f", buffered))s prefetch gate closed")
            scheduleUpdatePrefetch()
        case let .waterRecovered(buffered):
            guard prefetchLowWaterClosed else { return }
            prefetchLowWaterClosed = false
            PlaybackDiagnostics.note("water recovered buffered=\(String(format: "%.2f", buffered))s")
            scheduleUpdatePrefetch()
        }
    }

    /// Repeated rebuffering on a remote stream: the CDN node serving it
    /// cannot sustain realtime. Resolve a backup source first — the
    /// current stream keeps buffering meanwhile — and only swap when a
    /// backup actually answered, resuming at the live position. A local
    /// download or cached copy is the best backup and needs no resolve.
    /// At most two switches per song, 30 s apart, so a bad network does
    /// not turn into source ping-pong.
    private func switchSourceAfterRebuffering(count: Int) {
        guard isPlaying, !rebufferSwitchInFlight, !autoMixStatus.isActive,
              let track = currentTrack,
              offlinePlaybackLease == nil, audioCacheLease == nil,
              let currentURL = currentAudioURL, !currentURL.isFileURL else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let spent = rebufferSwitches?.trackID == track.id ? rebufferSwitches : nil
        guard (spent?.count ?? 0) < 2, now - (spent?.lastAt ?? 0) >= 30 else { return }
        rebufferSwitches = (track.id, (spent?.count ?? 0) + 1, now)
        rebufferSwitchInFlight = true
        let generation = resolveGeneration
        let position = livePlaybackTime
        let sourceID = currentExternalSourceID ?? AudioSourceID(platform: track.provider)
        let pin = pinnedSource.flatMap { $0.trackID == track.id ? $0.pin : nil }
        PlaybackDiagnostics.note("rebuffer switch \(track.id) count=\(count) "
            + "from=\(sourceID?.rawValue ?? "official") host=\(currentURL.host ?? "?") at=\(Int(position))")
        Task { [weak self] in
            guard let self else { return }
            defer { self.rebufferSwitchInFlight = false }
            // Local copies first: no network, no race.
            if let lease = await self.acquireOfflineLease(for: track, generation: generation) {
                guard generation == self.resolveGeneration, self.currentTrack?.id == track.id else {
                    try? await OfflineStore.shared.release(lease)
                    return
                }
                self.cancelAutoMixPreparation()
                await self.playOfflineFile(lease, for: track, generation: generation,
                                           resumeAt: max(position, self.livePlaybackTime))
                return
            }
            guard generation == self.resolveGeneration, self.currentTrack?.id == track.id,
                  self.isPlaying else { return }
            if SettingsManager.shared.enableAudioCache,
               await self.loadFallbackCache(for: track, generation: generation,
                                            resumeAt: max(position, self.livePlaybackTime)) {
                return
            }
            guard generation == self.resolveGeneration, self.currentTrack?.id == track.id,
                  self.isPlaying else { return }
            // Exclude the slow source, then resolve a backup. Custom
            // sources step down a script/tier instead of losing the whole
            // custom entry (`StreamAttempts.streamFailed`).
            if let sourceID {
                await self.attempts.streamFailed(sourceID, pin: pin, track: track,
                                                 error: URLError(.timedOut))
            }
            guard generation == self.resolveGeneration, self.currentTrack?.id == track.id,
                  self.isPlaying else { return }
            let official = self.currentExternalSourceID == nil
                ? PlaybackSourceResolver.Official(error: URLError(.timedOut)) : nil
            let resolution = await PlaybackSourceResolver.resolve(
                track, official: official, excluding: self.attempts.excluded)
            guard generation == self.resolveGeneration, self.currentTrack?.id == track.id,
                  self.isPlaying else { return }
            self.attempts.resolved(resolution.attemptedSources)
            let resumeAt = max(position, self.livePlaybackTime)
            if let external = resolution.external {
                self.cancelAutoMixPreparation()
                self.currentExternalSourceID = external.id
                self.pinnedSource = external.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
                self.streamOrigin = AudioCacheOrigin(sourceID: external.id, pin: external.pin,
                                                     bestFor: nil)
                self.externalSource = external.displayName
                self.externalQualityTitle = external.title
                self.externalBitrate = external.bitrate
                self.reportingBitrate = external.bitrate.map { $0 / 1000 }
                self.servedQishuiQualityOption = nil
                self.servedQuality = external.quality?.rawValue
                self.isTrial = false
                let result = await self.loadResolvedURL(track, url: external.url, durationMS: nil,
                                                        generation: generation, resumeAt: resumeAt)
                if case .failed = result, generation == self.resolveGeneration {
                    await self.attempts.streamFailed(external.id, pin: external.pin,
                                                     track: track, error: self.engine.error)
                    self.currentExternalSourceID = nil
                    self.externalSource = nil
                    self.openAnotherSource(track, generation: generation, reason: nil,
                                           requiresActivePlayback: true, resumeAt: resumeAt)
                }
                return
            }
            if let url = resolution.url, !resolution.isTrial {
                self.cancelAutoMixPreparation()
                self.currentExternalSourceID = nil
                self.externalSource = nil
                self.externalQualityTitle = nil
                self.externalBitrate = nil
                self.servedQuality = resolution.data?.resolvedAudioQuality?.rawValue
                    ?? resolution.data?.level
                self.reportingBitrate = resolution.data.flatMap { $0.br > 0 ? $0.br / 1000 : nil }
                let result = await self.loadResolvedURL(track, url: url,
                                                        durationMS: resolution.data?.time,
                                                        generation: generation, resumeAt: resumeAt)
                if case .failed = result, generation == self.resolveGeneration {
                    self.openAnotherSource(track, generation: generation, reason: nil,
                                           requiresActivePlayback: true, resumeAt: resumeAt)
                }
                return
            }
            // No backup answered: keep the slow stream rather than skip.
            PlaybackDiagnostics.note("rebuffer switch \(track.id) no backup; keeping current stream")
        }
    }

    /// A downloaded copy of the song to play, any tier, the best first.
    /// A download is the listener's explicit choice and is never gated
    /// behind the quality goal: it often exists precisely because no
    /// higher tier could be had, and gating it once made a downloaded
    /// song wait through a full source race before playing the local file.
    private func acquireOfflineLease(for track: Track, generation: Int, reusing lease: OfflinePlaybackLease? = nil,
                                     goal: QualityRace.Goal? = nil) async -> OfflinePlaybackLease? {
        var lease = lease
        if lease == nil {
            lease = try? await OfflineStore.shared.acquire(accountScope: DownloadManager.scope, trackID: track.id,
                preferredQuality: (goal?.wanted ?? SettingsManager.shared.preferredPlaybackQuality).rawValue,
                accepts: nil)
        }
        guard let lease else { return nil }
        guard generation == resolveGeneration else {
            try? await OfflineStore.shared.release(lease)
            return nil
        }
        return lease
    }

    private func playOfflineFile(_ lease: OfflinePlaybackLease, for track: Track, generation: Int,
                                 resumeAt: TimeInterval = 0) async {
        externalSource = nil
        currentExternalSourceID = nil
        servedQishuiQualityOption = nil
        servedQuality = AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality)
        _ = await installResolvedAsset(AVURLAsset(url: lease.url), for: track, generation: generation,
                                       durationMS: Int(lease.descriptor.duration * 1000),
                                       offlineLease: lease, resumeAt: resumeAt)
    }

    /// The stream died for lack of network. A download of the same song picks
    /// up where it stopped; otherwise the song is reported or skipped.
    private func handleConnectivityItemFailure(track: Track, generation: Int) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        let position = max(progress, livePlaybackTime)
        resolveGeneration += 1
        let recovery = resolveGeneration
        clearEngine()
        releaseCurrentPlaybackResources()
        Task {
            if let lease = await acquireOfflineLease(for: track, generation: recovery) {
                await playOfflineFile(lease, for: track, generation: recovery, resumeAt: position)
                return
            }
            guard recovery == resolveGeneration else { return }
            unavailableOffline(track, generation: recovery, autoAdvance: currentWasAdvanced && position < 0.5)
        }
    }

    private func releaseOfflineLease() {
        guard let lease = offlinePlaybackLease else { return }
        offlinePlaybackLease = nil
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func unavailableOffline(_ track: Track, generation: Int, autoAdvance: Bool? = nil) {
        guard generation == resolveGeneration else { return }
        if autoAdvance ?? currentWasAdvanced {
            advanceOffline(initialSkipped: 1, excludingFailedCurrent: true)
            return
        }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        isBuffering = false
        offlineIssue = .init(kind: .missingTrack, trackName: track.name)
        NowPlayingManager.shared.updateElapsed(livePlaybackTime, rate: 0)
    }

    func playNextAvailableOffline() {
        offlineIssue = nil
        advanceOffline()
    }

    /// Walks the upcoming list for the first song that is on this device.
    private func advanceOffline(initialSkipped: Int = 0, excludingFailedCurrent: Bool = false) {
        offlineScan?.cancel()
        let requestID = UUID()
        offlineScanID = requestID
        resolveGeneration += 1
        let generation = resolveGeneration
        var candidates = nextCandidates()
        if excludingFailedCurrent { candidates.removeAll { $0.origin == .queue(currentIndex) } }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        offlineScan = Task { [weak self] in
            guard let self, !Task.isCancelled, self.offlineScanID == requestID else { return }
            let selected = try? await OfflineQueueSelector.firstAvailable(candidates,
                quality: SettingsManager.shared.preferredPlaybackQuality.rawValue, store: .shared,
                isCached: { await self.isCachedForOffline($0) })
            guard !Task.isCancelled, self.offlineScanID == requestID, self.resolveGeneration == generation else {
                if let lease = selected?.lease { try? await OfflineStore.shared.release(lease) }
                return
            }
            self.offlineScan = nil
            guard let selected else {
                self.pendingAutoAdvance = false
                self.offlineIssue = .init(kind: .emptyQueue, trackName: nil)
                self.isBuffering = false
                NowPlayingManager.shared.updateElapsed(self.progress, rate: 0)
                return
            }
            // The queue may have been edited while the scan ran.
            guard self.stillHolds(selected.candidate) else {
                if let lease = selected.lease { try? await OfflineStore.shared.release(lease) }
                self.advanceOffline(initialSkipped: initialSkipped, excludingFailedCurrent: excludingFailedCurrent)
                return
            }
            switch selected.candidate.origin {
            case .inserted(let index): self.playNextList.removeSubrange(0...index)
            case .queue(let index):
                if !self.playNextList.isEmpty { self.playNextList.removeAll() }
                self.currentIndex = index
            case .fm(let index): self.fmUpcoming.removeSubrange(0...index)
            }
            let skipped = initialSkipped + selected.skipped
            self.pendingAutoAdvance = true
            self.startPlaying(selected.candidate.track, localLease: selected.lease)
            if skipped > 0 { ToastCenter.shared.show(String(localized: "已跳过 \(skipped) 首未下载歌曲")) }
        }
    }

    /// Whether the song cache can play the track without the network.
    private func isCachedForOffline(_ trackID: Int) async -> Bool {
        guard SettingsManager.shared.enableAudioCache else { return false }
        return (try? await AudioCache.shared.fallbackEntry(for: trackID)) != nil
    }

    private func stillHolds(_ candidate: PlaybackQueueCandidate) -> Bool {
        switch candidate.origin {
        case .inserted(let index): return playNextList.indices.contains(index) && playNextList[index].id == candidate.track.id
        case .queue(let index): return activeQueue.indices.contains(index) && activeQueue[index].id == candidate.track.id
        case .fm(let index): return fmUpcoming.indices.contains(index) && fmUpcoming[index].id == candidate.track.id
        }
    }

    // MARK: - Scrobble

    private func samplePlaybackReporting() {
        guard !isScrubbing, pendingSeek == nil else { return }
        samplePlaybackReporting(position: engine.currentPlaybackTime ?? progress,
            advancing: isPlaying && !isBuffering && engine.state == .playing)
    }


    private func samplePlaybackReporting(position: TimeInterval, advancing: Bool) {
        for reporter in platformReporters { reporter.sample(position: position, advancing: advancing) }
        cloudHistoryReporter.sample(position: position, advancing: advancing)
        localHistory.sample(position: position, advancing: advancing)
    }

    private func scrobbleStartIfNeeded() {
        guard let track = currentTrack else { return }
        localHistory.begin(track)
        if !isTrial { cloudHistoryReporter.begin(track) }
        // Same track, session still open (resume / seamless switch):
        // the start was already reported or queued; do not repeat it.
        if PlaybackReportOutbox.enabled, let session = reportSession, session.report.track.id == track.id { return }
        let report = PlaybackReport(track: track, position: engine.currentPlaybackTime ?? progress,
                                    sourceID: source.sourceID > 0 ? source.sourceID : track.album.id,
                                    quality: servedQuality, bitrate: reportingBitrate)
        let sessionID = UUID()
        let accountID = playbackAccountID
        switch reportOutbox.begin(sessionID: sessionID, report: report, accountID: accountID) {
        case .live:
            for reporter in platformReporters { reporter.begin(report) }
            reportOutbox.markDelivered(sessionID: sessionID, isStart: true)
            reportSession = ReportSession(id: sessionID, report: report,
                                          accountID: accountID, wasLive: true)
        case .queued:
            reportSession = ReportSession(id: sessionID, report: report,
                                          accountID: accountID, wasLive: false)
        }
    }

    private func scrobbleIfNeeded(completed: Bool) {
        cloudHistoryReporter.finish()
        localHistory.finish()
        if source.qishuiFeed != nil { qishuiLoader.record(currentTrack, position: progress) }
        let end = PlaybackEnd(position: engine.currentPlaybackTime ?? progress, progress: progress,
                              duration: duration, completed: completed)
        guard let session = reportSession else {
            for reporter in platformReporters { reporter.finish(end) }
            return
        }
        reportSession = nil
        switch reportOutbox.finish(sessionID: session.id, end: end, start: session.report,
                                   accountID: session.accountID,
                                   sessionWasLive: session.wasLive) {
        case .live:
            for reporter in platformReporters { reporter.finish(end) }
            reportOutbox.markDelivered(sessionID: session.id, isStart: false)
        case .queued:
            break
        }
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
        let sample = currentTrack ?? queue.first
        let fallbackAlbumCover: String? = {
            guard context.kind == .album else { return nil }
            if let current = currentTrack, current.album.id == context.id, current.album.picUrl?.isEmpty == false {
                return current.album.picUrl
            }
            return queue.first(where: { $0.album.id == context.id && $0.album.picUrl?.isEmpty == false })?.album.picUrl
        }()
        RecentCollectionHistory.shared.record(
            context: context,
            coverURL: fallbackAlbumCover,
            provider: PlatformCatalogStore.shared.provider(ofID: context.id) ?? sample?.provider
        )
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        try await OfflineContextResolver.resolve(context, offline: usesOfflineQueue) { try await resolveOnline(context) }
    }

    private func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await MusicLibrary.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await MusicLibrary.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            return (try await MusicLibrary.dailyRecommendSongs(), .daily)
        case .cloud:
            let songs = try await MusicLibrary.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            await LocalPlaybackHistory.shared.load()
            let local = LocalPlaybackHistory.shared.tracks
            if !local.isEmpty { return (local, .none) }
            if MusicProviderContext.shared.current == .qishui {
                return (try await MusicLibrary.recentSongs().map(\.song), .none)
            }
            guard let uid = AccountStore.shared.profile?.userId else { return nil }
            return (try await MusicLibrary.playRecords(uid: uid, week: false).map(\.song), .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await MusicLibrary.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await MusicLibrary.playlistDetail(id: context.id)
            if response.playlist.qishuiFeed != nil {
                return (response.playlist.tracks, response.playlist.playSource)
            }
            var tracks = response.playlist.tracks
            // /v6/playlist/detail only carries the first page of tracks.
            let remaining = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
            for chunk in stride(from: 0, to: remaining.count, by: 500)
                .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
                guard let more = try? await MusicLibrary.songDetails(ids: chunk) else { break }
                tracks += more.songs
            }
            return (tracks, .playlist(context.id))
        }
    }

    var playbackSession: PlaybackSession? {
        guard let currentTrack else { return nil }
        return PlaybackSession(accountID: playbackAccountID, queue: queue, orderedQueue: activeQueue,
                               currentIndex: currentIndex, currentTrack: currentTrack, playNext: playNextList,
                               source: source, repeatMode: repeatMode.rawValue, shuffled: shuffleEnabled,
                               automaticOrder: false, isFM: isFMMode, progress: progress)
    }

    func resume(_ session: PlaybackSession) throws {
        let accountID = AccountStore.shared.authenticatedAccountID
        try session.validateAccess(accountID: accountID)
        scrobbleIfNeeded(completed: false)
        pause()
        applyPlaybackSession(session)
        startPlaying(session.currentTrack, resumeAt: session.progress)
    }

    private func applyPlaybackSession(_ session: PlaybackSession) {
        // Older Mac builds could reorder the queue for AutoMix; keep that order as listed.
        queue = session.automaticOrder ? session.orderedQueue : session.queue
        shuffledQueue = session.shuffled ? session.orderedQueue : []
        shuffleEnabled = session.shuffled
        currentIndex = session.currentIndex
        currentTrack = session.currentTrack
        playbackAccountID = session.accountID
        playNextList = session.playNext
        qishuiLoader.reset()
        source = PlatformCatalogStore.shared.restoredPlaySource(session.source)
        if let mode = RepeatMode(rawValue: session.repeatMode) { repeatMode = mode }
        isFMMode = session.isFM
        fmUpcoming = []
        progress = session.progress
        duration = session.currentTrack.duration
        reportOutbox.skip(sessionID: reportSession?.id)
        reportSession = nil
        for reporter in platformReporters { reporter.skipCurrent() }
    }

    func checkpointPlayback() {
        samplePlaybackReporting(); localHistory.checkpoint(); persistState()
        reportOutbox.checkpoint()
    }

    /// Flushes the current session's report through the outbox: handed
    /// to the live reporters when online, persisted for replay when not.
    private func flushPlaybackReporting(position: TimeInterval) {
        guard let session = reportSession else {
            for reporter in platformReporters { reporter.flush(position: position) }
            return
        }
        reportSession = nil
        let end = PlaybackEnd(position: position, progress: 0, duration: 0, completed: false)
        switch reportOutbox.finish(sessionID: session.id, end: end, start: session.report,
                                   accountID: session.accountID,
                                   sessionWasLive: session.wasLive) {
        case .live:
            for reporter in platformReporters { reporter.flush(position: position) }
            reportOutbox.markDelivered(sessionID: session.id, isStart: false)
        case .queued:
            break
        }
    }

    func finishPlaybackReporting() async {
        pause()
        flushPlaybackReporting(position: engine.currentPlaybackTime ?? progress)
        for reporter in platformReporters { await reporter.waitForPendingSubmissions(timeout: 3) }
        await reportOutbox.waitForDrain(timeout: 3)
    }

    func suspendForAccountChange() {
        cloudHistoryReporter.finish()
        localHistory.finish()
        resolveGeneration += 1
        trackResolution?.task.cancel()
        trackResolution = nil
        reportOutbox.skip(sessionID: reportSession?.id)
        reportSession = nil
        for reporter in platformReporters { reporter.skipCurrent() }
        reportOutbox.accountDidChange()
        pause()
        clearEngine()
        releaseCurrentPlaybackResources()
    }

    func resetForMusicAccountChange() {
        suspendForAccountChange()
        qishuiLoader.reset()
        queue = []; shuffledQueue = []; playNextList = []
        currentTrack = nil; currentIndex = -1
        recentContexts = []; source = .none; fmUpcoming = []
        progress = 0; duration = 0
        isPlaying = false; isBuffering = false; isFMMode = false
        showNowPlaying = false
        audioQualityBadgeState = nil
        lyricsLoad?.task.cancel(); lyricsLoad = nil
        lyricsRequestID = UUID(); lyrics = nil
        lyricsSourcesWithoutLyrics = []
        lyricsSourceLoading = false
        persistState()
        NowPlayingManager.shared.clear()
    }

    private func persistPositionCheckpoint(at seconds: TimeInterval) {
        guard let track = currentTrack else { return }
        lastPlaybackCheckpoint = .now
        let checkpoint = PlaybackPositionCheckpoint(trackID: track.id, currentIndex: currentIndex, progress: seconds)
        PlaybackStateStorage.save(checkpoint, to: Self.positionFileURL)
    }

    private func persistState() {
        lastPlaybackCheckpoint = .now
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts, audioQualityBadge: audioQualityBadgeState)
        PlaybackStateStorage.save(state, to: Self.stateFileURL)
        let checkpoint = currentTrack.map {
            PlaybackPositionCheckpoint(trackID: $0.id, currentIndex: currentIndex, progress: progress)
        }
        PlaybackStateStorage.save(checkpoint, to: Self.positionFileURL)
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let state = try? JSONDecoder().decode(PlaybackState.self, from: data)
        else { return }
        let positionCheckpoint = (try? Data(contentsOf: Self.positionFileURL))
            .flatMap { try? JSONDecoder().decode(PlaybackPositionCheckpoint?.self, from: $0) }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        if let rawSession = state.session {
            let session = rawSession.applying(positionCheckpoint)
            do {
                try session.validate()
                applyPlaybackSession(session)
                audioQualityBadgeState = state.audioQualityBadge
                NowPlayingManager.shared.updateMetadata(for: session.currentTrack, duration: duration)
                let savedQueue = session.queue
                Task { @MainActor in
                    await PlatformCatalogStore.shared.prepareCatalog()
                    savedQueue.forEach { PlatformCatalogStore.shared.restore($0) }
                }
            } catch { ToastCenter.shared.show(error.localizedDescription) }
            return
        }
        guard MusicProviderContext.shared.current == .netease, let legacy = state.legacy, !legacy.queue.isEmpty else { return }
        queue = legacy.queue
        shuffleEnabled = legacy.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let id = legacy.currentID,
           let idx = activeQueue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
        }
    }

    private static var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Coda", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("player-state.json")
    }

    private static var positionFileURL: URL {
        CodaDirectories.applicationSupport().appendingPathComponent("player-position.json")
    }

    #if DEBUG
    func configurePreviewIfNeeded() {
        guard currentTrack == nil else { return }
        let json = """
        {
            "id": 186016,
            "name": "晴天",
            "ar": [{"id": 6452, "name": "周杰伦"}],
            "al": {
                "id": 18905,
                "name": "叶惠美",
                "picUrl": "https://p2.music.126.net/9e2f3081639511936386538000/109951165560300513.jpg"
            },
            "dt": 269000,
            "no": 3
        }
        """
        guard let data = json.data(using: .utf8),
              let sample = try? JSONDecoder().decode(Track.self, from: data) else { return }
        queue = [sample]
        currentIndex = 0
        currentTrack = sample
        duration = sample.duration
        progress = 84
        servedQuality = "SQ"
        lyrics = ParsedLyrics(lines: [
            LyricLine(id: 0, time: 28, text: "故事的小黄花"),
            LyricLine(id: 1, time: 32, text: "从出生那年就飘着"),
            LyricLine(id: 2, time: 36, text: "童年的荡秋千"),
            LyricLine(id: 3, time: 40, text: "随记忆一直晃到现在"),
            LyricLine(id: 4, time: 78, text: "为你翘课的那一天"),
            LyricLine(id: 5, time: 82, text: "花落的那一天"),
            LyricLine(id: 6, time: 86, text: "教室的那一间"),
            LyricLine(id: 7, time: 90, text: "我怎么看不见"),
            LyricLine(id: 8, time: 94, text: "消失的下雨天"),
            LyricLine(id: 9, time: 98, text: "我好想再淋一遍")
        ])
        updateLyricsCursor(at: progress)
    }
    #endif
}

import os
private let zzLog = Logger(subsystem: "wow.caicai.coda.zz", category: "seek")
func zzTrace(_ m: String) { zzLog.notice("ZZ \(m, privacy: .public)") }

#if os(iOS)
/// Holds the app awake in the background while playback is wanted but no
/// song is producing sound: between songs the engine is torn down while the
/// next source resolves and opens, and iOS suspends an app whose audio has
/// stopped for a few seconds — freezing the very requests that would bring
/// the sound back. A looping, muted, silent clip keeps the session playing
/// until real audio starts. It must start before the app is suspended, so the
/// player starts it the moment the gap opens.
@MainActor
final class BackgroundPlaybackKeepAlive {
    /// Long enough for every source to time out more than once; past this the
    /// stall watchdog has already recovered or stopped playback.
    private static let limit: Duration = .seconds(240)
    private var player: AVAudioPlayer?
    private var startedAt: ContinuousClock.Instant?

    var isActive: Bool { player?.isPlaying == true }

    func update(needed: Bool) {
        guard needed else { stop(); return }
        if let startedAt {
            if startedAt.duration(to: .now) > Self.limit { stop(keepsExpiry: true) }
            return
        }
        start()
    }

    private func start() {
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silence)
            player?.numberOfLoops = -1
            player?.volume = 0
        }
        startedAt = .now
        if player?.play() == true {
            PlaybackDiagnostics.note("keep-alive on")
        } else {
            PlaybackDiagnostics.note("keep-alive failed to start")
        }
    }

    /// - Parameter keepsExpiry: an expired keep-alive stays off until the gap
    ///   closes, so it is not restarted on the next tick.
    private func stop(keepsExpiry: Bool = false) {
        if player?.isPlaying == true {
            player?.stop()
            PlaybackDiagnostics.note(keepsExpiry ? "keep-alive expired" : "keep-alive off")
        }
        if !keepsExpiry { startedAt = nil }
    }

    /// Half a second of 8 kHz, 16-bit mono silence as a WAV file.
    private static let silence: Data = {
        let sampleRate: UInt32 = 8000
        let samples = Data(count: Int(sampleRate / 2) * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count))
        data.append(samples)
        return data
    }()
}
#endif
