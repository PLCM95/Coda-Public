#if os(iOS)
import AVFoundation
import UIKit
#endif
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    #if os(iOS)
    private var animatedArtworkTask: Task<Void, Never>?
    #endif
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    private var elapsedAnchor: (elapsed: TimeInterval, rate: Double, uptime: TimeInterval)?
    private var lastRate: Double = 1.0
    #if os(iOS)
    /// The lyric line last written to the system surfaces, with the track
    /// it belongs to. Refreshes that would rewrite the same line skip the
    /// now-playing assignment entirely.
    private var appliedLyricLine: String?
    private var appliedLyricTrackID: Int?
    /// Lyric payload deferred while the app is active. Lock-screen
    /// lyrics are only visible once the app leaves the foreground, and
    /// rewriting now-playing metadata every line in the foreground is
    /// the prime suspect for resetting the auto-lock dim timer
    /// (beta3, same settings, dims normally). The pending line is
    /// flushed the moment the app resigns active, so the lock screen
    /// always shows the current line.
    private var pendingLyric: (activeIndex: Int?, lyrics: ParsedLyrics?,
                               enabled: Bool, simplified: Bool)?
    private var screenObservers: [NSObjectProtocol] = []
    #endif

    private init() {}

    /// Every info assignment goes through here. Assigning `nowPlayingInfo`
    /// alone can leave the centre's playback state at `.unknown` (the
    /// artwork/animated-artwork/lyric writes land long after the pause
    /// that set `.paused`), and rate 0 + unknown is treated as stopped:
    /// Bluetooth/AVRCP then reports no song at all while the app sits
    /// paused in the background. So the state is corrected from
    /// `lastRate` whenever the centre disagrees — but only then.
    /// Re-asserting `.playing` on every lyric-line write is avoided:
    /// together with the whole-dict rewrite it is the prime suspect
    /// for the screen never auto-locking while music plays.
    private func publishInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        let desired: MPNowPlayingPlaybackState = lastRate > 0 ? .playing : .paused
        if MPNowPlayingInfoCenter.default().playbackState != desired {
            MPNowPlayingInfoCenter.default().playbackState = desired
        }
    }

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        #if os(iOS)
        // Lock-screen lyrics: one combined subscription whose payload
        // carries the new line index, the lyrics, and the setting. The
        // values must come from the payload, never from re-reading the
        // cursor: @Published notifies in willSet, so a re-read inside
        // the callback still sees the previous line and the flip is
        // lost until the next one.
        Publishers.CombineLatest4(
            player.surfaceLyricsCursor.$activeIndex.removeDuplicates(),
            player.$lyrics,
            SettingsManager.shared.$lockScreenLyrics,
            SettingsManager.shared.$lyricsToSimplified
        )
        .sink { [weak self] activeIndex, lyrics, enabled, simplified in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Foreground: defer. The line is not visible anywhere
                // the user is looking (in-app lyrics render separately)
                // and per-line metadata writes must not reset the
                // auto-lock timer. Flushed on resign-active below.
                // protectedDataWillBecomeUnavailable is deliberately
                // NOT a pause trigger: it fires at lock, while the
                // lock screen is lit and lyrics are being read, and on
                // passcode-less devices it never fires at all.
                if UIApplication.shared.applicationState == .active {
                    self.pendingLyric = (activeIndex, lyrics, enabled, simplified)
                    return
                }
                self.refreshLockScreenLyric(activeIndex: activeIndex, lyrics: lyrics,
                                            enabled: enabled, simplified: simplified)
            }
        }
        .store(in: &playbackStateCancellables)

        // Flush the deferred line as soon as the app leaves the
        // foreground (lock, Home, app switch): the lock screen then
        // shows the current line and keeps receiving flips while
        // backgrounded. willResignActive also fires for transient
        // interruptions (call banner, Control Centre); flushing then
        // is harmless — one write, and deferral resumes on active.
        let screenCenter = NotificationCenter.default
        screenObservers.forEach { screenCenter.removeObserver($0) }
        screenObservers = [
            screenCenter.addObserver(forName: UIApplication.willResignActiveNotification,
                                     object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPendingLyric(reason: "resignActive") }
            },
            screenCenter.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                     object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPendingLyric(reason: "background") }
            },
            screenCenter.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                     object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPendingLyric(reason: "unlock") }
            },
        ]
        #endif
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        lastRate = 1.0
        publishInfo()
        elapsedAnchor = (0.0, 1.0, ProcessInfo.processInfo.systemUptime)
        refreshLikeState()
        #if os(iOS)
        // The info dict was just rebuilt, so the next refresh must write
        // even if it computes the same line as before. Reading the
        // cursor here is safe: these are settled values, not a
        // willSet-time payload.
        appliedLyricLine = nil
        appliedLyricTrackID = nil
        pendingLyric = nil
        refreshLockScreenLyric(activeIndex: player?.surfaceLyricsCursor.activeIndex,
                               lyrics: player?.lyrics,
                               enabled: SettingsManager.shared.lockScreenLyrics,
                               simplified: SettingsManager.shared.lyricsToSimplified)
        #endif

        artworkTask?.cancel()
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        if SettingsManager.shared.motionCoverEnabled {
            startAnimatedArtworkTask(for: track)
        }
        #endif
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                self.publishInfo()
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        lastRate = rate
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = elapsedAnchor, anchor.rate == rate, rate > 0 {
            let projected = anchor.elapsed + max(0, now - anchor.uptime) * anchor.rate
            // A paused write never early-returns, and neither does one
            // whose centre state no longer matches: both are the writes
            // Bluetooth metadata queries depend on.
            let centreState = MPNowPlayingInfoCenter.default().playbackState
            if abs(projected - elapsed) < 0.85, centreState == .playing {
                return
            }
        }
        elapsedAnchor = (elapsed, rate, now)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        publishInfo()
    }

    #if os(iOS)
    /// Swaps the system title/subtitle between the standard song metadata
    /// and the current lyric line, computed from the subscription
    /// payload. Mutates the persistent info dict so artwork and duration
    /// survive, and re-anchors the elapsed time to the live playback
    /// position so the lock-screen progress bar does not jump between
    /// the throttled elapsed updates. Line flips are driven by the
    /// cursor's own transition task and the engine sampler; each flip
    /// arrives here with its index, so no boundary timer is needed.
    private func flushPendingLyric(reason: String) {
        guard let pending = pendingLyric else { return }
        pendingLyric = nil
        RunLog.info(.playback, "锁屏歌词补写 reason=\(reason)")
        refreshLockScreenLyric(activeIndex: pending.activeIndex, lyrics: pending.lyrics,
                               enabled: pending.enabled, simplified: pending.simplified)
    }

    private func refreshLockScreenLyric(activeIndex: Int?, lyrics: ParsedLyrics?, enabled: Bool, simplified: Bool) {
        guard let player, let track = player.currentTrack, !info.isEmpty else { return }
        let line = enabled ? Self.lyricLineText(activeIndex: activeIndex, lyrics: lyrics, simplified: simplified) : nil
        if appliedLyricTrackID == track.id, appliedLyricLine == line { return }
        appliedLyricTrackID = track.id
        appliedLyricLine = line
        if let line {
            info[MPMediaItemPropertyTitle] = line
            info[MPMediaItemPropertyArtist] = "\(track.name) - \(track.artistNames)"
            // Upstream: drop the album name while a lyric line is shown.
            info.removeValue(forKey: MPMediaItemPropertyAlbumTitle)
        } else {
            info[MPMediaItemPropertyTitle] = track.name
            info[MPMediaItemPropertyArtist] = track.artistNames
            info[MPMediaItemPropertyAlbumTitle] = track.album.name
        }
        // Only re-anchor elapsed on real drift (same 0.85s window as
        // updateElapsed): the system extrapolates progress from the
        // last elapsed+rate, so rewriting both on every line flip is
        // churn that may keep the display awake. The info dict is
        // mutated in place, so artwork objects are never re-created
        // or re-inserted on a lyric write.
        let elapsed = player.livePlaybackTime
        let now = ProcessInfo.processInfo.systemUptime
        let projected = elapsedAnchor.map {
            $0.elapsed + max(0, now - $0.uptime) * $0.rate
        }
        if projected == nil || abs((projected ?? elapsed) - elapsed) >= 0.85 {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = lastRate
            elapsedAnchor = (elapsed, lastRate, now)
        }
        RunLog.info(.playback, "锁屏歌词写入 track=\(track.id) line=\(line == nil ? "无" : "有") state=\(UIApplication.shared.applicationState.rawValue)")
        publishInfo()
    }

    /// The lyric line under the playhead for one-line surfaces, from
    /// payload values. Mirrors `PlayerService.currentLyricLineText`:
    /// nil when there are no lyrics, the track is instrumental, the
    /// playhead is before the first line, or the line's text is blank.
    private static func lyricLineText(activeIndex: Int?, lyrics: ParsedLyrics?,
                                      simplified: Bool) -> String? {
        guard let lyrics, !lyrics.isEmpty, !lyrics.isInstrumental,
              let index = activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Display-only conversion, same toggle and kana guard as the
        // in-app renderers; stored lyrics keep the original text.
        return LyricSimplifiedDisplay.text(text, enabled: simplified)
    }
    #endif

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        #if os(iOS)
        appliedLyricLine = nil
        appliedLyricTrackID = nil
        pendingLyric = nil
        #endif
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        #endif
        info = [:]
        elapsedAnchor = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }

    #if os(iOS)
    private func startAnimatedArtworkTask(for track: Track) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
                || supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) else {
            return
        }

        let cached = MotionCoverStore.shared.cached(for: track)
        animatedArtworkTask = Task { [weak self] in
            if cached == nil {
                // Skipping through songs should not trigger Apple Music lookups for each track.
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            // A cached file that will not load (truncated download, wrong
            // album) is discarded and fetched once more; a second failure
            // leaves the still cover in place.
            var videoURL: URL?
            var asset: AVURLAsset?
            var width: CGFloat = 0
            var height: CGFloat = 0
            for attempt in 0..<2 {
                guard let candidate = await MotionCoverStore.shared.video(for: track),
                      !Task.isCancelled else { return }
                let candidateAsset = AVURLAsset(url: candidate)
                let playable = (try? await candidateAsset.load(.isPlayable)) == true
                let videoTrack = playable ? try? await candidateAsset.loadTracks(withMediaType: .video).first : nil
                guard !Task.isCancelled else { return }
                if let videoTrack {
                    let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
                    let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
                    let transformed = naturalSize.applying(transform)
                    width = abs(transformed.width)
                    height = abs(transformed.height)
                    if width > 0, height > 0 {
                        videoURL = candidate
                        asset = candidateAsset
                        break
                    }
                }
                guard attempt == 0 else { return }
                MotionCoverStore.shared.discard(for: track)
            }
            guard let videoURL, let asset else { return }

            let isTall = height > width * 1.15
            let key = isTall ? MPNowPlayingInfoProperty3x4AnimatedArtwork : MPNowPlayingInfoProperty1x1AnimatedArtwork
            guard supportedKeys.contains(key) else { return }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let previewCGImage = try? await generator.image(at: .zero).image
            guard !Task.isCancelled else { return }
            let previewImage = previewCGImage.map { UIImage(cgImage: $0) }

            let artworkID = "\(track.album.id)-\(videoURL.lastPathComponent)"
            let animatedArtwork = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { _, completion in
                    completion(previewImage)
                },
                videoAssetFileURLRequestHandler: { _, completion in
                    completion(FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil)
                }
            )

            guard let self, !Task.isCancelled else { return }
            self.info[key] = animatedArtwork
            self.publishInfo()
        }
    }
    #endif
}
