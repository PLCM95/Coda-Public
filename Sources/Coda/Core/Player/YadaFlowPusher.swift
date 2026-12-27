#if os(iOS)
import Combine
import Foundation
import UIKit

/// Pushes now-playing state to YadaFlow's ride-dashboard music card
/// over loopback UDP. YadaFlow cannot read another app's playback
/// (its card only sees Apple Music), so Coda sends: one JSON datagram
/// per packet to 127.0.0.1:48271, full state every time, never a
/// delta — a lost packet is healed by the next one.
///
/// Protocol v1, one JSON object per datagram:
///   magic "coda-yadaflow", v 1, session (UUID per app launch, so a
///   restarted Coda's sequence restarting at 1 is not mistaken for
///   stale packets), seq (monotonic within the session; the receiver
///   drops anything not newer), type "state" | "bye",
///   trackID, title, artist, album, duration, elapsed, rate,
///   ts (systemUptime at send; the same clock on both sides, so the
///   receiver anchors progress as elapsed + (now - ts) * rate),
///   playing, lyric (current line or null),
///   cover (base64 JPEG, 64px) — only on the first sends after a
///   track change and then every ~10s, so a receiver that started
///   mid-song still gets artwork without every heartbeat carrying it.
///   The cover travels as bytes, never a URL: riding, the phone sits
///   on the dashboard's hotspot, which has no internet to fetch from.
///
/// Cadence: immediately on track change, play/pause, seek and lyric
/// line change; heartbeat every 2s while playing, 5s while paused
/// (for as long as the process lives — a long pause lets iOS suspend
/// Coda, the packets stop, and the receiver times the card out).
/// Turning the setting off, clearing the track, or terminating sends
/// "bye" so the card falls back at once instead of waiting out the
/// timeout. Nothing here touches playback; with the setting off the
/// pusher sends nothing and holds no socket.
@MainActor
final class YadaFlowPusher {
    static let shared = YadaFlowPusher()

    private static let port: UInt16 = 48271
    private let session = UUID().uuidString
    private var seq = 0
    private weak var player: PlayerService?
    private var cancellables: Set<AnyCancellable> = []
    private var heartbeatTask: Task<Void, Never>?
    private var coverTask: Task<Void, Never>?
    private var socketFD: Int32 = -1

    private var currentLyricLine: String?
    private var coverTrackID: Int?
    private var coverBase64: String?
    private var coverLongestSide: CGFloat = 0
    private var coverSendsRemaining = 0
    private var lastCoverSentUptime: TimeInterval = 0
    private var lastCoverFetchUptime: TimeInterval = 0

    private var lastProgressSample: (value: TimeInterval, uptime: TimeInterval, trackID: Int, rate: Double)?
    private var lastSeekSendUptime: TimeInterval = 0

    private init() {}

    private var enabled: Bool { SettingsManager.shared.yadaFlowPushEnabled }

    func attach(to player: PlayerService) {
        self.player = player
        cancellables.removeAll()

        // @Published notifies in willSet: reading player.currentTrack
        // inside the sink still yields the OLD track, so cover fetch
        // targeted the previous song and setCover's guard then dropped
        // it — manual/auto skip both lost artwork. Carry the track
        // value from the publisher itself.
        player.$currentTrack
            .removeDuplicates { $0?.id == $1?.id }
            .sink { [weak self] track in
                MainActor.assumeIsolated { self?.trackChanged(to: track) }
            }
            .store(in: &cancellables)

        player.$isPlaying
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.sendState() }
            }
            .store(in: &cancellables)

        // Duration often lands after the track does (stream resolve);
        // the card's progress bar needs the real value.
        player.$duration
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.sendState() }
            }
            .store(in: &cancellables)

        // Same payload discipline as the lock-screen lyric: values
        // come from the subscription, never re-read from the cursor
        // inside the callback (@Published notifies in willSet).
        Publishers.CombineLatest(player.surfaceLyricsCursor.$activeIndex.removeDuplicates(),
                                 player.$lyrics)
            .sink { [weak self] activeIndex, lyrics in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let line = Self.lyricLineText(activeIndex: activeIndex, lyrics: lyrics)
                    guard line != self.currentLyricLine else { return }
                    self.currentLyricLine = line
                    self.sendState()
                }
            }
            .store(in: &cancellables)

        // Seek has no event of its own; a progress jump against the
        // predicted position is one. Throttled so scrubbing does not
        // flood, and the heartbeat anchor heals anything missed.
        player.clock.$progress
            .sink { [weak self] value in
                MainActor.assumeIsolated { self?.progressSampled(value) }
            }
            .store(in: &cancellables)

        SettingsManager.shared.$yadaFlowPushEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] on in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if on {
                        if let track = self.player?.currentTrack { self.fetchCover(for: track) }
                        self.sendState()
                        self.startHeartbeat()
                    } else {
                        self.sendBye()
                        self.stopHeartbeat()
                        self.coverTask?.cancel()
                        self.closeSocket()
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendBye() }
        }

        if enabled {
            if let track = player.currentTrack { fetchCover(for: track) }
            startHeartbeat()
        }
    }

    // MARK: - Events

    private func trackChanged(to track: Track?) {
        currentLyricLine = nil
        coverTask?.cancel()
        coverTrackID = track?.id
        coverBase64 = nil
        coverLongestSide = 0
        coverSendsRemaining = 0
        lastProgressSample = nil
        guard enabled else { return }
        if let track {
            fetchCover(for: track)
            // sendState reads player.currentTrack, still the old track
            // during willSet; the cover send + heartbeat heal it, and
            // fetchCover's sync cache hit already sends the new cover
            // only if currentTrack matches — defer one runloop so the
            // new track is installed before sending.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player?.currentTrack?.id == track.id else { return }
                if self.coverBase64 == nil { self.fetchCover(for: track) }
                self.sendState()
            }
            startHeartbeat()
        } else {
            // Queue cleared: fall back now, not at the timeout.
            sendBye()
        }
    }

    private func progressSampled(_ value: TimeInterval) {
        guard enabled, let player, let track = player.currentTrack else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let rate = player.isPlaying ? 1.0 : 0.0
        defer { lastProgressSample = (value, now, track.id, rate) }
        guard let last = lastProgressSample, last.trackID == track.id else { return }
        let predicted = last.value + max(0, now - last.uptime) * last.rate
        guard abs(value - predicted) > 1.2, now - lastSeekSendUptime > 0.5 else { return }
        lastSeekSendUptime = now
        sendState()
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let playing = self?.player?.isPlaying ?? false
                try? await Task.sleep(for: .seconds(playing ? 2 : 5))
                guard !Task.isCancelled, let self, enabled,
                      player?.currentTrack != nil else { continue }
                sendState()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    // MARK: - Cover

    private func fetchCover(for track: Track) {
        coverTask?.cancel()
        // attach/开关路径不经 trackChanged，coverTrackID 可能是旧值，
        // setCover 的 guard 会把封面丢掉。先对齐当前曲目。
        coverTrackID = track.id
        lastCoverFetchUptime = ProcessInfo.processInfo.systemUptime
        // 仪表热点无网：先同步取内存缓存里播放页/锁屏已加载的封面
        // （各尺寸都探，命中即发），没有才走 ImageCache 磁盘/网络。
        for size in [1024, 512, 384, 256, 128] {
            if let candidate = track.album.picUrl?.resizedImageURL(size),
               let cached = ImageCache.shared.cachedImage(for: candidate) {
                setCover(cached, for: track.id)
                break
            }
        }
        guard let url = track.album.picUrl?.resizedImageURL(256) else { return }
        let trackID = track.id
        coverTask = Task { [weak self] in
            // The cached-variant preview arrives without waiting on
            // the network (the dashboard hotspot has none); the
            // awaited image replaces it only if it is larger.
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                self?.setCover(image, for: trackID)
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                guard !Task.isCancelled else { return }
                self?.setCover(image, for: trackID)
            }
        }
    }

    private func setCover(_ image: UIImage, for trackID: Int) {
        guard coverTrackID == trackID else { return }
        let longest = max(image.size.width, image.size.height) * image.scale
        guard longest > coverLongestSide || coverBase64 == nil else { return }
        let target = min(64, longest)
        guard target > 0 else { return }
        let scale = target / longest
        let size = CGSize(width: image.size.width * image.scale * scale,
                          height: image.size.height * image.scale * scale)
        // Scale 1: the size above is already in pixels, and the
        // renderer's default screen scale would triple it.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = rendered.jpegData(compressionQuality: 0.72) else { return }
        coverLongestSide = longest
        coverBase64 = data.base64EncodedString()
        // A few immediate sends (one datagram can still be lost),
        // then the ~10s heartbeat refresh takes over.
        coverSendsRemaining = 3
        sendState()
    }

    // MARK: - Sending

    private func sendState() {
        guard enabled, let player, let track = player.currentTrack else { return }
        let now = ProcessInfo.processInfo.systemUptime
        seq += 1
        var packet: [String: Any] = [
            "magic": "coda-yadaflow",
            "v": 1,
            "session": session,
            "seq": seq,
            "type": "state",
            "trackID": track.id,
            "title": track.name,
            "artist": track.artistNames,
            "album": track.album.name,
            // Finite-guarded: one NaN would fail the whole JSON
            // encoding and silently drop the packet.
            "duration": (player.duration > 0 ? player.duration : track.duration).finiteOrZero,
            "elapsed": player.livePlaybackTime.finiteOrZero,
            "rate": player.isPlaying ? 1.0 : 0.0,
            "ts": now,
            "playing": player.isPlaying,
        ]
        packet["lyric"] = currentLyricLine ?? NSNull()
        // Every packet carries the current cover: ~9KB at 2s cadence
        // is cheap on loopback, and a receiver that started mid-song
        // or missed the first sends still gets artwork. The old
        // first-3-then-10s gate lost covers when the async fetch
        // landed after a track change had already consumed the sends.
        if let coverBase64, coverTrackID == track.id {
            packet["cover"] = coverBase64
            lastCoverSentUptime = now
        } else if now - lastCoverFetchUptime > 5 {
            // Cover still missing (hotspot fetch timed out / cache
            // miss at track change): retry throttled, the memory
            // cache may have filled since (playback page loaded it).
            lastCoverFetchUptime = now
            fetchCover(for: track)
        }
        send(packet)
    }

    /// Sent even when the setting was just turned off — that is the
    /// point — but only if a state packet may have preceded it.
    private func sendBye() {
        seq += 1
        let packet: [String: Any] = [
            "magic": "coda-yadaflow",
            "v": 1,
            "session": session,
            "seq": seq,
            "type": "bye",
            "ts": ProcessInfo.processInfo.systemUptime,
        ]
        // Loopback loss is rare but free to insure against.
        send(packet)
        send(packet)
        send(packet)
    }

    private func send(_ packet: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: packet) else { return }
        if socketFD < 0 {
            socketFD = socket(AF_INET, SOCK_DGRAM, 0)
            guard socketFD >= 0 else { return }
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Self.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let sent = data.withUnsafeBytes { buffer in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    sendto(socketFD, buffer.baseAddress, data.count, 0,
                           sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 {
            // Nobody listening is the normal case when YadaFlow is
            // closed; drop the socket and recreate on the next send
            // rather than surfacing an error nobody can act on.
            closeSocket()
        }
    }

    private func closeSocket() {
        if socketFD >= 0 { close(socketFD) }
        socketFD = -1
    }

    private static func lyricLineText(activeIndex: Int?, lyrics: ParsedLyrics?) -> String? {
        guard let lyrics, !lyrics.isEmpty, !lyrics.isInstrumental,
              let index = activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

private extension TimeInterval {
    var finiteOrZero: TimeInterval { isFinite ? self : 0 }
}
#endif
