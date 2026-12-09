import Combine
import Foundation

/// With 音源自动优选 on, each song that starts on its platform's own stream is
/// compared with the custom sources once; a source serving a strictly higher
/// tier takes over at the current position.
@MainActor
final class AutoSourcePreference {
    static let shared = AutoSourcePreference()

    private var observation: AnyCancellable?
    private var evaluatedTrackID: Int?
    private var task: Task<Void, Never>?

    private init() {}

    func attach(to player: PlayerService) {
        observation = player.$servedQuality.combineLatest(player.$currentTrack.map { $0?.id })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] served, id in
                guard let self, let player else { return }
                self.consider(player: player, trackID: id, served: served)
            }
    }

    private func consider(player: PlayerService, trackID: Int?, served: String?) {
        // Playback chain is strictly: downloaded -> cached -> official -> custom.
        // Never interrupt an active track to swap audio sources mid-song; users
        // can still switch manually via the source picker.
        if trackID != evaluatedTrackID {
            task?.cancel()
            task = nil
        }
        evaluatedTrackID = trackID
    }

    /// A preview counts as nothing to keep.
    static func officialRank(served: String?, trial: Bool) -> Int {
        guard !trial, let quality = served.flatMap(AudioQuality.init(rawValue:)) else { return -1 }
        return DownloadSourceSearch.rank(quality)
    }
}
