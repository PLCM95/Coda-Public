import Foundation

/// The user's imported custom sources, as one unblock source. Each enabled
/// script is tried in list order; within a script, the track's own platform
/// goes first (with its own song ID), then NetEase, QQ Music and KuGou, whose
/// song IDs Coda can find by search.
struct CustomUnblockSource: UnblockSource {
    let id = AudioSourceID.custom

    /// Platforms Coda can supply a song ID for, in fallback order.
    static let searchablePlatforms = ["wy", "tx", "kg"]
    /// LX quality tokens from lowest to highest.
    static let tokenOrder = ["128k", "320k", "flac", "flac24bit"]
    /// Streams below this are previews or placeholders, not the track.
    static let minimumBitrate: Double = 96_000

    func isAvailable() async -> Bool {
        await CustomSourceStore.shared.hasEnabledSources
    }

    func isSignedIn() async -> Bool { false }

    /// What went wrong, per script: the first platform tried is the track's own
    /// (or the closest to it), so its answer says the most.
    struct Failure: LocalizedError {
        var reasons: [(script: String, reason: String)]
        var errorDescription: String? {
            reasons.prefix(3).map { "「\($0.script)」\($0.reason)" }.joined(separator: "；")
        }
    }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        try await resolve(query, quality: quality, store: .shared)
    }

    /// How long an earlier script in the list may keep a later script's
    /// ready stream waiting. Shorter than the resolver's own window, so a
    /// script that answers still beats the built-in platforms.
    static let preferenceWindow: TimeInterval = 8

    private enum Outcome: Sendable {
        case found(UnblockStream)
        case failed(String)
    }

    private enum Event: Sendable {
        case finished(Int, Outcome)
        case preferenceWindowEnded
    }

    /// Every enabled script looks at once, each in its own runtime. The
    /// earliest script in the list that finds the song wins once every
    /// script before it has failed or had its window, so the answer does
    /// not depend on which server happens to be faster.
    func resolve(_ query: UnblockQuery, quality: AudioQuality, store: CustomSourceStore,
                 preferenceWindow: TimeInterval = CustomUnblockSource.preferenceWindow) async throws -> UnblockStream? {
        let scripts = await store.enabledSources.map { (id: $0.id, name: $0.name) }
        guard !scripts.isEmpty else { return nil }
        let (stream, outcomes) = await withTaskGroup(of: Event.self) { group in
            for (index, script) in scripts.enumerated() {
                group.addTask {
                    do {
                        let (runtime, capabilities) = try await store.runtime(for: script.id)
                        var stream = try await Self.resolve(
                            query, quality: quality, runtime: runtime, capabilities: capabilities)
                        stream.sourceName = script.name
                        return .finished(index, .found(stream))
                    } catch {
                        return .finished(index, .failed(PlaybackFailure.describe(error)))
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(preferenceWindow * 1_000_000_000))
                return .preferenceWindowEnded
            }
            defer { group.cancelAll() }

            var outcomes: [Outcome?] = Array(repeating: nil, count: scripts.count)
            var takesAny = false
            for await event in group {
                switch event {
                case .finished(let index, let outcome): outcomes[index] = outcome
                case .preferenceWindowEnded: takesAny = true
                }
                for outcome in outcomes {
                    if case .found(let stream)? = outcome { return (stream as UnblockStream?, outcomes) }
                    if outcome == nil, !takesAny { break }
                }
                if !outcomes.contains(where: { $0 == nil }) { break }
            }
            return (nil, outcomes)
        }
        try Task.checkCancellation()
        if let stream { return stream }
        var failure = Failure(reasons: [])
        for (index, outcome) in outcomes.enumerated() {
            if case .failed(let reason)? = outcome { failure.reasons.append((scripts[index].name, reason)) }
        }
        throw failure
    }

    /// One script: every platform it declares, each from the wanted tier down.
    private static func resolve(_ query: UnblockQuery, quality: AudioQuality, runtime: LXScriptRuntime,
                                capabilities: LXScriptRuntime.Capabilities) async throws -> UnblockStream {
        let platforms = platforms(for: query.origin, declared: capabilities)
        guard !platforms.isEmpty else {
            throw UnblockMiss.noStream(String(localized: "脚本不支持可匹配的平台"))
        }
        var firstError: Error?
        for platform in platforms {
            let info: [String: Any]
            do {
                guard let found = try await musicInfo(platform: platform, query: query) else {
                    firstError = firstError ?? UnblockMiss.noStream("\(platformName(platform)) \(PlaybackFailure.describe(UnblockMiss.noMatch))")
                    continue
                }
                info = found
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstError = firstError ?? UnblockMiss.noStream("\(platformName(platform)) \(PlaybackFailure.describe(error))")
                continue
            }
            // Many scripts fail, rather than step down, when a song lacks the tier.
            for token in tokens(for: quality, declared: capabilities[platform] ?? []) {
                try Task.checkCancellation()
                do {
                    let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                    return try await stream(address, durationMS: query.durationMS)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    firstError = firstError ?? UnblockMiss.noStream("\(platformName(platform)) \(PlaybackFailure.describe(error))")
                    // A server that does not answer will not answer for a lower tier.
                    if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
                }
            }
        }
        throw firstError ?? UnblockMiss.noMatch
    }

    private static func platformName(_ platform: String) -> String {
        switch platform {
        case "wy": return MusicProvider.netease.name
        case "tx": return MusicProvider.qq.name
        case "kg": return MusicProvider.kugou.name
        case "kw": return String(localized: "酷我音乐")
        default: return platform
        }
    }

    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        var options: [AudioQualityOption] = []
        for tier: AudioQuality in [.standard, .exhigh, .lossless, .hires] {
            guard let stream = try? await resolve(query, quality: tier), let served = stream.quality,
                  !options.contains(where: { $0.quality == served }) else { continue }
            options.append(.init(quality: served, title: stream.title ?? AudioQualityOption.unifiedTitle(quality: served)))
        }
        return options
    }

    // MARK: - Platforms and tiers

    static func platforms(for origin: MusicProvider, declared: LXScriptRuntime.Capabilities) -> [String] {
        let own: String? = switch origin {
        case .netease: "wy"
        case .qq: "tx"
        case .kugou: "kg"
        case .bodian: "kw"
        case .qishui: nil
        }
        let order = (own.map { [$0] } ?? []) + searchablePlatforms.filter { $0 != own }
        return order.filter { declared[$0] != nil }
    }

    /// The highest declared token not above the wanted tier; the lowest when
    /// all are above it; the wanted token when the script lists none.
    static func token(for quality: AudioQuality, declared: [String]) -> String {
        let wanted: String
        switch quality {
        case .standard: wanted = "128k"
        case .higher, .exhigh: wanted = "320k"
        case .lossless: wanted = "flac"
        case .hires, .jyeffect, .sky, .jymaster: wanted = "flac24bit"
        }
        let known = tokenOrder.filter(declared.contains)
        guard !known.isEmpty, let limit = tokenOrder.firstIndex(of: wanted) else { return wanted }
        return known.last { tokenOrder.firstIndex(of: $0)! <= limit } ?? known[0]
    }

    /// The tier from `token`, then each basic tier below it.
    static func tokens(for quality: AudioQuality, declared: [String]) -> [String] {
        let first = token(for: quality, declared: declared)
        let available = tokenOrder.filter { declared.isEmpty || declared.contains($0) }
        guard let limit = tokenOrder.firstIndex(of: first) else { return [first] }
        return [first] + available.filter { tokenOrder.firstIndex(of: $0)! < limit }.reversed()
    }

    // MARK: - Song IDs

    /// The LX `musicInfo` for one platform, or nil when Coda cannot find the song there.
    static func musicInfo(platform: String, query: UnblockQuery) async throws -> [String: Any]? {
        var info: [String: Any] = [
            "name": query.title,
            "singer": query.artists.joined(separator: "、"),
            "albumName": query.album,
            "interval": interval(query.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
        switch platform {
        case "wy":
            guard let id = try await NeteaseSongLookup.shared.songID(for: query) else { return nil }
            info["songmid"] = String(id)
        case "tx":
            var mid = query.origin == .qq ? query.qqMid : nil
            var mediaMid = query.origin == .qq ? query.qqMediaMid : nil
            var songID = query.origin == .qq ? query.platformSongID : nil
            if mid == nil {
                let api = await UnblockSessionPool.shared.qqAPI()
                let song = try await UnblockMatchCache.shared.song(.qq, query) {
                    try await api.searchSongs(keyword: query.keyword, limit: 10)
                }
                mid = song?.qqMid
                mediaMid = song?.qqMediaMid
                songID = song?.id
            }
            guard let mid else { return nil }
            info["songmid"] = mid
            info["strMediaMid"] = mediaMid ?? mid
            info["songId"] = songID ?? 0
        case "kg":
            var hash = query.origin == .kugou ? query.kugouHash : nil
            var albumAudioID = query.origin == .kugou ? query.kugouAlbumAudioID : nil
            if hash == nil {
                let api = await UnblockSessionPool.shared.kugouAPI()
                let song = try await UnblockMatchCache.shared.song(.kugou, query) {
                    try await api.searchSongs(keyword: query.keyword, limit: 10)
                }
                hash = song?.kugouHash
                albumAudioID = song?.kugouAlbumAudioId
            }
            guard let hash else { return nil }
            info["hash"] = hash.uppercased()
            info["songmid"] = albumAudioID ?? hash.uppercased()
            info["albumAudioId"] = albumAudioID ?? ""
        case "kw":
            guard let id = query.kuwoID else { return nil }
            info["songmid"] = id
        default:
            return nil
        }
        return info
    }

    private static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: - Stream check

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// Reads the first bytes of the address to learn its format and size, and
    /// drops previews: a short file over a full-length track reads as a very
    /// low bitrate. Only a definite refusal rejects the address; a probe that
    /// cannot connect or times out leaves the verdict to the player.
    static func stream(_ address: String, durationMS: Int) async throws -> UnblockStream {
        guard let url = LXScriptRuntime.url(address), url.host != nil else {
            throw UnblockMiss.noStream(String(localized: "返回的播放地址无效"))
        }
        guard let (file, bitrate) = try await audioFile(at: url, durationMS: durationMS) else {
            return UnblockStream(url: url, quality: nil)
        }
        let seconds = Double(durationMS) / 1000
        let served = AudioQualityCheck.flacTier(header: file.header)
            ?? AudioQualityCheck.lossyTier(bitrate: bitrate.map { $0 * 0.95 })
        let title = served.map {
            AudioQualityOption.unifiedTitle(quality: $0, reportedBitrate: nil,
                                            byteCount: file.byteCount, durationSeconds: seconds)
        }
        return UnblockStream(url: url, quality: served, bitrate: bitrate.map { Int($0) }, title: title)
    }

    /// The probed file, or nil when the probe could not connect.
    private static func audioFile(at url: URL, durationMS: Int) async throws -> (file: Probe, bitrate: Double?)? {
        var probe = await probe(url, ranged: true)
        // Some servers refuse a range but serve the file.
        if case .refused = probe { probe = await Self.probe(url, ranged: false) }
        let file: Probe
        switch probe {
        case .file(let found): file = found
        case .refused(let status):
            throw UnblockMiss.noStream(String(localized: "播放地址已失效（HTTP \(status)）"))
        case .notAudio: throw UnblockMiss.noStream(String(localized: "返回的不是音频文件"))
        case .unknown: return nil
        }
        let seconds = Double(durationMS) / 1000
        let bitrate = AudioQualityOption.estimatedBitrate(byteCount: file.byteCount, durationSeconds: seconds)
        // AAC in MP4 sounds full at rates where an MP3 could only be a preview.
        let minimum = file.isMP4 ? minimumBitrate / 2 : minimumBitrate
        if let bitrate, bitrate < minimum { throw UnblockMiss.noStream(String(localized: "仅提供试听片段")) }
        return (file, bitrate)
    }

    // MARK: - Latency

    /// A long-standing song on every platform, asked for when measuring latency.
    static let latencyQuery: UnblockQuery = {
        var query = UnblockQuery(origin: .netease, title: "海阔天空", artists: ["Beyond"], album: "海阔天空",
                                 durationMS: 326_000, neteaseID: 347_230)
        query.kuwoID = "5886682"
        return query
    }()

    /// Milliseconds from asking the script for an address to the first audio
    /// bytes, on the first platform that answers. Includes the audio server
    /// because some scripts build the address without any request of their own.
    static func measureLatency(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async throws -> Int {
        let platforms = (searchablePlatforms + ["kw"]).filter { capabilities[$0] != nil }
        guard !platforms.isEmpty else {
            throw UnblockMiss.noStream(String(localized: "脚本不支持可匹配的平台"))
        }
        var firstError: Error?
        for platform in platforms {
            try Task.checkCancellation()
            do {
                // Finding the song is Coda's own request, so it is not timed.
                guard let info = try await musicInfo(platform: platform, query: latencyQuery) else {
                    throw UnblockMiss.noMatch
                }
                let token = token(for: .standard, declared: capabilities[platform] ?? [])
                let clock = ContinuousClock()
                let start = clock.now
                let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                guard let url = LXScriptRuntime.url(address), url.host != nil else {
                    throw UnblockMiss.noStream(String(localized: "返回的播放地址无效"))
                }
                guard try await audioFile(at: url, durationMS: latencyQuery.durationMS) != nil else {
                    throw UnblockMiss.noStream(String(localized: "音频服务器没有返回数据"))
                }
                let elapsed = (clock.now - start).components
                return max(1, Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstError = firstError ?? UnblockMiss.noStream("\(platformName(platform)) \(PlaybackFailure.describe(error))")
                // A server that does not answer will not answer for another platform.
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
            }
        }
        throw firstError ?? UnblockMiss.noMatch
    }

    /// The first bytes and total size of a resolved address, for a download
    /// that has to know both before the transfer starts.
    static func downloadProbe(_ url: URL) async throws -> (header: Data, byteCount: Int64) {
        var result = await probe(url, ranged: true)
        if case .refused = result { result = await probe(url, ranged: false) }
        switch result {
        case .file(let file):
            guard let size = file.byteCount, size > 0 else { throw UnblockMiss.noStream(String(localized: "音源未提供文件大小")) }
            return (file.header, Int64(size))
        case .refused(let status): throw UnblockMiss.noStream(String(localized: "播放地址已失效（HTTP \(status)）"))
        case .notAudio: throw UnblockMiss.noStream(String(localized: "返回的不是音频文件"))
        case .unknown: throw URLError(.cannotConnectToHost)
        }
    }

    private enum ProbeResult { case file(Probe), refused(Int), notAudio, unknown }

    private struct Probe {
        let header: Data
        let byteCount: Double?
        var isMP4: Bool { header.count >= 8 && header.dropFirst(4).prefix(4).elementsEqual(Data("ftyp".utf8)) }
    }

    private static func probe(_ url: URL, ranged: Bool) async -> ProbeResult {
        var request = URLRequest(url: url, timeoutInterval: 4)
        if ranged { request.setValue("bytes=0-41", forHTTPHeaderField: "Range") }
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              let http = response as? HTTPURLResponse else { return .unknown }
        guard (200...299).contains(http.statusCode) else {
            return (400...499).contains(http.statusCode) ? .refused(http.statusCode) : .unknown
        }
        let type = http.mimeType?.lowercased() ?? ""
        if type == "text/html" || type == "application/json" { return .notAudio }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch { return .unknown }
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        return .file(Probe(header: header, byteCount: total))
    }
}
