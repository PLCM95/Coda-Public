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
/// Scheme C (2026-12-29): event-driven only, NO heartbeat. The old
/// 2s/5s MainActor heartbeat Task was proven (push off = 20min
/// background foreground-return fine; push on = process death between
/// willEnterForeground and didBecomeActive) to kill Coda on
/// foreground return after a long paused background. Sends happen
/// only on track change, play/pause, seek, lyric line change, cover
/// arrival, setting on, and didBecomeActive full sync. Progress is
/// interpolated receiver-side from elapsed/ts/rate. Paused +
/// background closes the socket and suspends sending until
/// didBecomeActive; playing in background still sends events (audio
/// keeps the process alive). Every state is also written as an App
/// Group snapshot (group.wow.caicai.coda, same Apple ID signs both
/// apps) + Darwin notification, so YadaFlow can read the last state
/// even while Coda is suspended; if the group container is
/// unavailable (signing without the entitlement) this silently
/// no-ops and UDP events remain the channel. Cover travels only
/// when its coverId changed (or on foreground full sync), never in
/// every packet. Turning the setting off, clearing the track, or
/// terminating sends "bye". Nothing here touches playback; with the
/// setting off the pusher sends nothing and holds no socket.
@MainActor
final class YadaFlowPusher {
    static let shared = YadaFlowPusher()

    nonisolated private static let port: UInt16 = 48271
    private let session = UUID().uuidString
    private var seq = 0
    private weak var player: PlayerService?
    private var cancellables: Set<AnyCancellable> = []
    private var coverTask: Task<Void, Never>?
    /// Socket + snapshot file I/O live in Transport on its own
    /// serial queue, never on MainActor.
    private let transport = Transport()
    /// Paused in background: socket closed, sends suspended until
    /// didBecomeActive. Playing again (remote/lock screen) clears it.
    private var suspendedPaused = false
    private var forceCoverNextSend = true
    private var lastSentCoverID: String?
    private var coverID: String?
    private var coverJPEGData: Data?

    nonisolated static let appGroupID = "group.wow.caicai.coda"
    nonisolated static let darwinNotificationName = "wow.caicai.coda.yadaflow.state" 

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
            .sink { [weak self] playing in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // @Published willSet: player.isPlaying is still
                    // the OLD value here. Carry the sink's new value
                    // explicitly, and clear the paused suspension
                    // BEFORE sending a play edge or the guard in
                    // sendState drops the very packet that resumes.
                    if playing { self.suspendedPaused = false }
                    self.sendState(playingOverride: playing, keyEdge: true)
                    // Paused while backgrounded: deliver the pause
                    // state, then go fully quiet (scheme C).
                    if !playing, UIApplication.shared.applicationState == .background {
                        self.suspendedPaused = true
                        self.closeSocket()
                    }
                }
            }
            .store(in: &cancellables)

        // Duration often lands after the track does (stream resolve);
        // the card's progress bar needs the real value.
        player.$duration
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] duration in
                // willSet again: player.duration still reads old in
                // the sink, so carry the publisher's new value.
                MainActor.assumeIsolated { self?.sendState(durationOverride: duration) }
            }
            .store(in: &cancellables)

        // Same payload discipline as the lock-screen lyric: values
        // come from the subscription, never re-read from the cursor
        // inside the callback (@Published notifies in willSet).
        Publishers.CombineLatest3(player.surfaceLyricsCursor.$activeIndex.removeDuplicates(),
                                  player.$lyrics,
                                  SettingsManager.shared.$lyricsToSimplified)
            .sink { [weak self] activeIndex, lyrics, simplified in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let line = Self.lyricLineText(activeIndex: activeIndex, lyrics: lyrics,
                                                  simplified: simplified)
                    guard line != self.currentLyricLine else { return }
                    self.currentLyricLine = line
                    self.sendState()
                }
            }
            .store(in: &cancellables)

        // Seek has no event of its own; a progress jump against the
        // predicted position is one. Throttled so scrubbing does not
        // flood, and didBecomeActive full sync heals anything missed.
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
                        self.suspendedPaused = false
                        self.forceCoverNextSend = true
                        if let track = self.player?.currentTrack { self.fetchCover(for: track) }
                        self.sendState()
                    } else {
                        self.sendBye()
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
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.enabled else { return }
                // Snapshot the latest elapsed before going quiet,
                // even if already suspended-paused.
                self.sendState(forceSend: true)
                if self.player?.isPlaying != true {
                    self.suspendedPaused = true
                    self.closeSocket()
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.enabled else { return }
                // Full sync after foreground return; nothing heavy in
                // willEnterForeground (the proven death window).
                // Clear suspension explicitly here: returning still
                // paused fires no $isPlaying edge to clear it, and a
                // foreground paused track change would stay blocked.
                self.suspendedPaused = false
                self.forceCoverNextSend = true
                if self.coverBase64 == nil, let track = self.player?.currentTrack {
                    self.fetchCover(for: track)
                }
                self.sendState()
            }
        }

        if enabled {
            if let track = player.currentTrack { fetchCover(for: track) }
            // Paused-open fills the dashboard card at once (sun usage).
            sendState()
        }
    }

    // MARK: - Events

    private func trackChanged(to track: Track?) {
        currentLyricLine = nil
        coverTask?.cancel()
        coverTrackID = track?.id
        coverBase64 = nil
        coverID = nil
        coverJPEGData = nil
        coverLongestSide = 0
        coverSendsRemaining = 0
        lastProgressSample = nil
        guard enabled else { return }
        if let track {
            fetchCover(for: track)
            // sendState reads player.currentTrack, still the old track
            // during willSet; the cover send + didBecomeActive sync heal it, and
            // fetchCover's sync cache hit already sends the new cover
            // only if currentTrack matches — defer one runloop so the
            // new track is installed before sending.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player?.currentTrack?.id == track.id else { return }
                if self.coverBase64 == nil { self.fetchCover(for: track) }
                // Paused track change is a state change: the card
                // must refresh even while suspended-paused.
                self.sendState(forceSend: true, keyEdge: true)
            }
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
        // Paused seek likewise: progress anchor changed, send it.
        sendState(elapsedOverride: value, forceSend: true, keyEdge: true)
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
        coverJPEGData = data
        coverID = Self.coverIdentifier(trackID: trackID, data: data)
        coverSendsRemaining = 3
        // Cover for a paused track change must reach the card too.
        // But a synchronous cache hit inside trackChanged runs in
        // $currentTrack's willSet, where sendState would still read
        // the OLD track and emit a stale packet; the deferred
        // track-change send carries this cover instead.
        if player?.currentTrack?.id == trackID {
            sendState(forceSend: true)
        }
    }

    // MARK: - Sending

    /// playingOverride: the sink's new value during @Published
    /// willSet, when player.isPlaying still reads old. Paused
    /// packets force rate 0 so receiver extrapolation freezes.
    /// forceSend: paused track/seek/cover edges send one
    /// packet and re-close the socket, staying suspended. It is a
    /// per-call parameter, never a shared flag another event could
    /// consume. durationOverride/elapsedOverride likewise carry a
    /// sink's new value past willSet readback.
    /// keyEdge: resend the same seq once after 60ms (receiver drops
    /// duplicates by seq) so one lost datagram cannot lose a
    /// play/pause/track/seek transition; no heartbeat returns.
    private func sendState(playingOverride: Bool? = nil,
                           durationOverride: TimeInterval? = nil,
                           elapsedOverride: TimeInterval? = nil,
                           forceSend: Bool = false,
                           keyEdge: Bool = false) {
        guard enabled, let player, let track = player.currentTrack else { return }
        let playing = playingOverride ?? player.isPlaying
        let wasSuspended = suspendedPaused
        if suspendedPaused {
            if playing {
                // Remote/lock-screen play resumes event sending.
                suspendedPaused = false
            } else if !forceSend {
                return
            }
        }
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
            "duration": ((durationOverride ?? player.duration) > 0 ? (durationOverride ?? player.duration) : track.duration).finiteOrZero,
            "elapsed": (elapsedOverride ?? player.livePlaybackTime).finiteOrZero,
            "rate": playing ? 1.0 : 0.0,
            "ts": now,
            "playing": playing,
        ]
        packet["lyric"] = currentLyricLine ?? NSNull()
        if let coverID, coverTrackID == track.id {
            packet["coverId"] = coverID
        }
        // Cover bytes only when coverId changed, on foreground full
        // sync, or for the first few sends after arrival (one lost
        // datagram must not lose artwork; no heartbeat heals it now).
        if let coverBase64, coverTrackID == track.id,
           forceCoverNextSend || coverSendsRemaining > 0 || coverID != lastSentCoverID {
            packet["cover"] = coverBase64
            lastSentCoverID = coverID
            forceCoverNextSend = false
            if coverSendsRemaining > 0 { coverSendsRemaining -= 1 }
            lastCoverSentUptime = now
        }
        send(packet)
        if coverBase64 == nil, now - lastCoverFetchUptime > 5 {
            // Cover still missing (hotspot fetch timed out / cache
            // miss at track change): retry throttled, the memory
            // cache may have filled since (playback page loaded it).
            // After send(): a synchronous cache hit re-enters
            // sendState via setCover, and that newer packet must
            // not be overwritten by this one in the snapshot.
            lastCoverFetchUptime = now
            fetchCover(for: track)
        }
        if wasSuspended, !playing {
            // One allowed packet while suspended-paused; restore
            // the fully-quiet state (transport queue keeps order).
            closeSocket()
        }
        if keyEdge {
            let sentSeq = seq
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self, self.enabled, self.seq == sentSeq else { return }
                self.send(packet)
                if self.suspendedPaused { self.closeSocket() }
            }
        }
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
        let isBye = (packet["type"] as? String) == "bye"
        // Snapshot cover must belong to the packet's track; a nil
        // cover clears the snapshot image rather than leaving the
        // previous song's artwork beside the new title.
        let packetTrackID = packet["trackID"] as? Int
        let coverData = (!isBye && packetTrackID != nil && packetTrackID == coverTrackID)
            ? coverJPEGData : nil
        transport.send(data: data, coverData: coverData, isBye: isBye)
    }

    private func closeSocket() {
        transport.closeSocket()
    }

    /// UDP socket + App Group snapshot writer on a serial utility
    /// queue. @unchecked Sendable: all mutable state (socketFD) is
    /// touched only on `queue`.
    private final class Transport: @unchecked Sendable {
        private let queue = DispatchQueue(label: "coda.yadaflow.send", qos: .utility)
        private var socketFD: Int32 = -1

        func send(data: Data, coverData: Data?, isBye: Bool) {
            queue.async { [self] in
                // Snapshot first: it updates even if the socket is
                // closed/fails, so a suspended Coda still leaves the
                // latest state for YadaFlow to read.
                writeSnapshotLocked(data: data, coverData: coverData, isBye: isBye)
                // Lazy rebuild: paused-background closeSocket only
                // drops the fd; the next event send recreates it
                // here (also after a sendto failure closed it).
                if socketFD < 0 {
                    socketFD = socket(AF_INET, SOCK_DGRAM, 0)
                    guard socketFD >= 0 else { return }
                }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = YadaFlowPusher.port.bigEndian
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                let fd = socketFD
                let sent = data.withUnsafeBytes { buffer in
                    withUnsafePointer(to: &address) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                            sendto(fd, buffer.baseAddress, data.count, 0,
                                   sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if sent < 0 {
                    // Nobody listening is normal when YadaFlow is
                    // closed; drop the socket, recreate on next event.
                    closeSocketLocked()
                }
            }
        }

        func closeSocket() {
            queue.async { [self] in closeSocketLocked() }
        }

        private func closeSocketLocked() {
            if socketFD >= 0 { close(socketFD) }
            socketFD = -1
        }

        /// App Group snapshot: same JSON packet + cover.jpg, atomic
        /// replace, Darwin notification. No container (signing
        /// without the entitlement) = silent no-op; UDP events
        /// still work. Called only on `queue`.
        private func writeSnapshotLocked(data: Data, coverData: Data?, isBye: Bool) {
            guard let container = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: YadaFlowPusher.appGroupID) else { return }
            let stateURL = container.appendingPathComponent("yadaflow-state.json")
            try? data.write(to: stateURL, options: .atomic)
            let coverURL = container.appendingPathComponent("yadaflow-cover.jpg")
            if let coverData, !isBye {
                try? coverData.write(to: coverURL, options: .atomic)
            } else {
                // Bye, or a track whose cover has not arrived:
                // never leave stale artwork in the snapshot.
                try? FileManager.default.removeItem(at: coverURL)
            }
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(rawValue: YadaFlowPusher.darwinNotificationName as CFString),
                nil, nil, true)
        }
    }

    private static func coverIdentifier(trackID: Int, data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "\(trackID)-\(data.count)-\(String(hash, radix: 16))"
    }

    private static func lyricLineText(activeIndex: Int?, lyrics: ParsedLyrics?,
                                      simplified: Bool) -> String? {
        guard let lyrics, !lyrics.isEmpty, !lyrics.isInstrumental,
              let index = activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return LyricSimplifiedDisplay.text(text, enabled: simplified)
    }
}

private extension TimeInterval {
    var finiteOrZero: TimeInterval { isFinite ? self : 0 }
}
#endif
