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
    private var lyricBoundaryTimer: DispatchSourceTimer?
    /// How far ahead of a line boundary the lock-screen line flips, to
    /// absorb background timer coalescing and the system's now-playing
    /// refresh latency (together ~0.5-2s, a full line at typical pace).
    private static let lyricEarlyBias: TimeInterval = 0.05
    #endif

    private init() {}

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
        // Lock-screen lyrics: re-derive the title/subtitle whenever the
        // current line, the lyrics themselves, or the setting changes.
        player.lyricsCursor.$activeIndex
            .removeDuplicates()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.applyLyricPresentation() }
            }
            .store(in: &playbackStateCancellables)
        player.$lyrics
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.applyLyricPresentation() }
            }
            .store(in: &playbackStateCancellables)
        SettingsManager.shared.$lockScreenLyrics
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.applyLyricPresentation() }
            }
            .store(in: &playbackStateCancellables)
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
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        elapsedAnchor = (0.0, 1.0, ProcessInfo.processInfo.systemUptime)
        lastRate = 1.0
        refreshLikeState()
        #if os(iOS)
        applyLyricPresentation()
        #endif

        artworkTask?.cancel()
        #if os(iOS)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        if #available(iOS 26.0, *), SettingsManager.shared.motionCoverEnabled {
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
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        lastRate = rate
        #if os(iOS)
        if rate <= 0 {
            cancelLyricBoundaryTimer()
        } else if lyricBoundaryTimer == nil {
            scheduleLyricBoundary()
        }
        #endif
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = elapsedAnchor, anchor.rate == rate {
            let projected = anchor.elapsed + max(0, now - anchor.uptime) * anchor.rate
            if abs(projected - elapsed) < 0.85 {
                return
            }
        }
        elapsedAnchor = (elapsed, rate, now)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    #if os(iOS)
    /// Swaps the system title/subtitle between the standard song metadata
    /// and the current lyric line. Mutates the persistent info dict so
    /// artwork and duration survive, and re-anchors the elapsed time so
    /// the lock-screen progress bar does not jump between the throttled
    /// elapsed updates.
    private func applyLyricPresentation() {
        guard let player, let track = player.currentTrack, !info.isEmpty else { return }
        let title: String
        let artist: String
        if SettingsManager.shared.lockScreenLyrics, let line = player.currentLyricLineText {
            title = line
            artist = "\(track.name) - \(track.artistNames)"
        } else {
            title = track.name
            artist = track.artistNames
        }
        if info[MPMediaItemPropertyTitle] as? String != title
            || info[MPMediaItemPropertyArtist] as? String != artist {
            info[MPMediaItemPropertyTitle] = title
            info[MPMediaItemPropertyArtist] = artist
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.progress
            info[MPNowPlayingInfoPropertyPlaybackRate] = lastRate
            elapsedAnchor = (player.progress, lastRate, ProcessInfo.processInfo.systemUptime)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        scheduleLyricBoundary()
    }

    /// Arms a one-shot timer for the next lyric boundary. The cursor's
    /// own transition task and the 500ms background sampler are both
    /// subject to iOS timer coalescing, so relying on sample-driven
    /// `activeIndex` publishes alone leaves the lock screen a line
    /// behind. At the boundary this timer refreshes the cursor's
    /// position from its clock — the same `activeIndex` the lyrics
    /// page renders — and reapplies the presentation, so the lock
    /// screen always shows the lyrics page's line, flipped on time.
    /// (Projecting a lookahead line instead made the two writers
    /// disagree for a moment at each boundary: the timer showed the
    /// next line, then the cursor's next publish flipped it back.)
    private func scheduleLyricBoundary() {
        cancelLyricBoundaryTimer()
        guard SettingsManager.shared.lockScreenLyrics, lastRate > 0,
              let player, player.currentTrack != nil,
              let delay = player.lyricsCursor.nextFocusDelay() else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + max(0.02, delay - Self.lyricEarlyBias), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                player.lyricsCursor.refreshPosition()
                self.applyLyricPresentation()
            }
        }
        lyricBoundaryTimer = timer
        timer.resume()
    }

    private func cancelLyricBoundaryTimer() {
        lyricBoundaryTimer?.cancel()
        lyricBoundaryTimer = nil
    }
    #endif

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        #if os(iOS)
        cancelLyricBoundaryTimer()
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
    @available(iOS 26.0, *)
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
            guard let videoURL = await MotionCoverStore.shared.video(for: track),
                  !Task.isCancelled else { return }

            let asset = AVURLAsset(url: videoURL)
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
                  !Task.isCancelled else { return }
            let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
            let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
            let transformed = naturalSize.applying(transform)
            let width = abs(transformed.width)
            let height = abs(transformed.height)
            guard width > 0, height > 0 else { return }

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
            MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
        }
    }
    #endif
}
