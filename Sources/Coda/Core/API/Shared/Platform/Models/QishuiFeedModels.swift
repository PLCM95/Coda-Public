import Foundation

struct QishuiListeningScene: Identifiable, Codable, Hashable {
    let title: String
    let mode: String
    let sceneID: Int?

    var id: String { mode }

    static let defaultRecommendation = Self(title: String(localized: "默认推荐"), mode: "default", sceneID: nil)

    static let preferences = [
        defaultRecommendation,
        Self(title: String(localized: "熟悉模式"), mode: "familiar", sceneID: nil),
        Self(title: String(localized: "新鲜模式"), mode: "fresh", sceneID: nil)
    ]
}

/// The last known modes, shown at once while fresh ones load.
enum QishuiSceneCache {
    private static func key(_ userID: String) -> String { "qishui.scenes.v1.\(userID)" }

    static func load(userID: String, defaults: UserDefaults = .standard) -> [QishuiListeningScene] {
        guard let data = defaults.data(forKey: key(userID)) else { return [] }
        return (try? JSONDecoder().decode([QishuiListeningScene].self, from: data)) ?? []
    }

    static func save(_ scenes: [QishuiListeningScene], userID: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(scenes) else { return }
        defaults.set(data, forKey: key(userID))
    }
}

struct QishuiFeedState: Codable, Hashable {
    enum Kind: Codable, Hashable {
        case scene(QishuiListeningScene)
        case radio(id: String, QishuiRadioReference)
    }

    let kind: Kind
    let startedAt: Int64
    var requestCount = 0
    var cursor = ""
    var hasMore = true
}

struct QishuiFeedPage {
    let songs: [ProviderSong]
    let state: QishuiFeedState
}

struct QishuiPlayedMedia {
    let id: String
    let duration: Int
    let milliseconds: Int

    init?(track: Track?, position: TimeInterval) {
        guard let track, let song = track.platformSong, song.source == .qishui else { return nil }
        let id = song.qishui?.trackID ?? song.platformHandle
        guard !id.isEmpty, track.duration.isFinite, position.isFinite, position > 0 else { return nil }
        self.id = id
        duration = Int(max(0, track.duration))
        milliseconds = Int(min(position, max(0, track.duration)) * 1000)
    }

    var json: JSONValue {
        ["media_id": .string(id), "type": "track",
         "duration": .number(Double(duration)), "played_mills": .number(Double(milliseconds))]
    }
}

/// Listening scenes and continuous scene/radio feeds (Qishui's home modes).
@MainActor
protocol PlatformQishuiFeed: MusicPlatform {
    func listeningScenes() async throws -> [QishuiListeningScene]
    /// `timeout` bounds the plugin call itself, well under the host's
    /// general 20 s: a hung feed must not hold the queue hostage.
    func continueQishuiFeed(_ state: QishuiFeedState, excluding ids: Set<String>,
                            played: [QishuiPlayedMedia], timeout: TimeInterval) async throws -> QishuiFeedPage
}

/// Transport for one feed request at a time, plus the played history each
/// request reports. The loader (`QishuiFeedLoader`) owns all policy —
/// retries, fallback, waiting, cooldown; this only runs a call, bounds it
/// by a deadline, and delivers its result exactly once.
@MainActor
final class QishuiQueueContinuation {
    private var task: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    /// Identifies the live request; a superseded or timed-out worker that
    /// finishes late finds a different token and stays silent.
    private var token: UUID?
    private var history: [QishuiPlayedMedia] = []

    func cancel() {
        token = nil
        task?.cancel()
        task = nil
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    func reset() {
        cancel()
        history.removeAll()
    }

    func record(_ track: Track?, position: TimeInterval) {
        guard let media = QishuiPlayedMedia(track: track, position: position) else { return }
        history.removeAll { $0.id == media.id }
        history.insert(media, at: 0)
        if history.count > 20 { history.removeLast() }
    }

    /// Runs one feed request, superseding any still in flight (the loader's
    /// generation check makes the old result stale). `timeout` is a hard
    /// deadline for the whole call — plugin round-trip and catalog decode —
    /// after which the worker is cancelled and failure is delivered, so a
    /// retry can start at once instead of waiting out the plugin host.
    func load(_ state: QishuiFeedState, excluding tracks: [Track], played: [QishuiPlayedMedia]? = nil,
              timeout: TimeInterval,
              completion: @escaping (Result<(tracks: [Track], state: QishuiFeedState), Error>) -> Void) {
        guard let feed = MusicProvider.qishui.platform as? any PlatformQishuiFeed else {
            completion(.failure(MusicProviderError.unsupported))
            return
        }
        cancel()
        let ids = Set(tracks.compactMap { track -> String? in
            guard let song = track.platformSong, song.source == .qishui else { return nil }
            return song.qishui?.trackID ?? song.platformHandle
        })
        let played = played ?? history
        let token = UUID()
        self.token = token
        // Clear before completing: the completion may immediately start the
        // next batch (retry, fallback, prefetch).
        let deliver: @MainActor (Result<(tracks: [Track], state: QishuiFeedState), Error>) -> Void = { [weak self] result in
            guard let self, self.token == token else { return }
            self.token = nil
            self.task = nil
            self.deadlineTask?.cancel()
            self.deadlineTask = nil
            completion(result)
        }
        task = Task {
            do {
                let page = try await MusicProviderContext.scope(.qishui) {
                    try await feed.continueQishuiFeed(state, excluding: ids, played: played,
                                                      timeout: timeout)
                }
                try Task.checkCancellation()
                let tracks = try PlatformCatalogStore.shared.tracks(page.songs)
                deliver(.success((tracks, page.state)))
            } catch {
                guard !Task.isCancelled else { return }
                deliver(.failure(error))
            }
        }
        deadlineTask = Task {
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, self.token == token else { return }
            self.task?.cancel()
            deliver(.failure(URLError(.timedOut)))
        }
    }
}
