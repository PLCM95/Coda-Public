import SwiftUI

/// Scroll target for the currently playing row. Only the first occurrence of
/// the current track in a list carries this identity (on an invisible
/// background layer, so the row's own identity never churns), which keeps
/// duplicate track IDs in a playlist from producing duplicate scroll targets.
struct CurrentTrackAnchorID: Hashable {
    let trackID: Int
}

/// Per-page state for "locate current track". Held by the detail page and
/// observed only by the floating button and the anchor row's background, so
/// visibility changes during scrolling never re-render the page or the list.
@MainActor
final class CurrentTrackLocateState: ObservableObject {
    /// The current track while its row is at least half on screen.
    @Published private(set) var visibleTrackID: Int?
    /// The track briefly highlighted after a locate scroll lands.
    @Published private(set) var highlightedTrackID: Int?
    private var highlightTask: Task<Void, Never>?

    func rowVisibilityChanged(trackID: Int, isVisible: Bool) {
        if isVisible {
            if visibleTrackID != trackID { visibleTrackID = trackID }
        } else if visibleTrackID == trackID {
            visibleTrackID = nil
        }
    }

    /// A visible marker for any other track is stale by definition: the
    /// anchor only ever sits on the current track's row. Clearing it on
    /// track change keeps a missed visibility callback from hiding the
    /// button for the next song.
    func clearStaleVisible(currentTrackID: Int?) {
        if let visibleTrackID, visibleTrackID != currentTrackID { self.visibleTrackID = nil }
    }

    func flashHighlight(trackID: Int) {
        highlightTask?.cancel()
        withAnimation(.easeIn(duration: 0.2)) { highlightedTrackID = trackID }
        highlightTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, highlightedTrackID == trackID else { return }
            withAnimation(.easeOut(duration: 0.6)) { highlightedTrackID = nil }
        }
    }
}

/// Invisible anchor + transient highlight behind the current track's row.
/// Living in the row's background keeps the row graph (hover, tap highlight,
/// download state) untouched when the anchor moves to another song.
struct CurrentTrackAnchorBackground: View {
    @ObservedObject var state: CurrentTrackLocateState
    let trackID: Int

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
            .fill(Theme.accent.opacity(state.highlightedTrackID == trackID ? 0.16 : 0))
            .id(CurrentTrackAnchorID(trackID: trackID))
            .onScrollVisibilityChange(threshold: 0.5) { isVisible in
                state.rowVisibilityChanged(trackID: trackID, isVisible: isVisible)
            }
            // A lazy row can be torn down without a final visibility
            // callback (fast scroll, search filter, track change moving
            // the anchor). Without this the marker sticks at "on screen"
            // and the locate button never comes back.
            .onDisappear {
                state.rowVisibilityChanged(trackID: trackID, isVisible: false)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Feeds the narrow playback snapshot's track ID into a list that opted into
/// locating, without the page or panel observing playback themselves.
struct LocateTrackIDReader<Content: View>: View {
    @ObservedObject private var playback = TrackRowPlaybackState.shared
    @ViewBuilder var content: (Int?) -> Content

    var body: some View {
        content(playback.snapshot.trackID)
    }
}

/// Floating "定位当前" button for playlist/album detail pages.
///
/// Hidden when there is no current track, when the current track does not
/// belong to this collection, or while its row is already on screen. When
/// the track belongs to the collection but is filtered out by search, tapping
/// clears the filter first; when it has not paginated in yet, tapping arms a
/// pending locate (spinner in the button, tap again to cancel) that scrolls
/// as soon as the chunk containing it lands.
struct LocateCurrentTrackButton: View {
    /// Rows currently shown (after search filtering).
    let displayedTracks: [Track]
    /// Rows loaded so far, before search filtering.
    let loadedTracks: [Track]
    /// Whether a track belongs to the collection at all, including pages
    /// that have not loaded yet (playlist membership IDs).
    let isInCollection: (Int) -> Bool
    let isLoading: Bool
    let isLoadingMore: Bool
    @ObservedObject var state: CurrentTrackLocateState
    let proxy: ScrollViewProxy
    var clearFilter: () -> Void

    @ObservedObject private var playback = TrackRowPlaybackState.shared
    @Environment(\.phoneLandscapeChrome) private var phoneLandscapeChrome
    @State private var pendingTrackID: Int?
    @State private var pendingTimeoutTask: Task<Void, Never>?
    @State private var scrollGeneration = 0

    private enum Availability {
        case hidden
        case ready
        case filteredOut
        case notLoadedYet
    }

    private var currentTrackID: Int? { playback.snapshot.trackID }

    private var availability: Availability {
        guard let currentTrackID else { return .hidden }
        if displayedTracks.contains(where: { $0.id == currentTrackID }) { return .ready }
        if loadedTracks.contains(where: { $0.id == currentTrackID }) { return .filteredOut }
        if isInCollection(currentTrackID) { return .notLoadedYet }
        return .hidden
    }

    private var isPending: Bool {
        pendingTrackID != nil && pendingTrackID == currentTrackID
    }

    /// The floating chrome bar (Mac, turned iPhone) is not in the safe area,
    /// unlike the iPhone tab accessory and iPad player inset.
    private var chromeClearance: CGFloat {
        #if os(macOS)
        return LandscapeChromeBar.clearance
        #else
        return phoneLandscapeChrome ? LandscapeChromeBar.clearance : 0
        #endif
    }

    private var showsButton: Bool {
        guard availability != .hidden, let currentTrackID else { return false }
        // Already on screen: nothing to locate. A pending locate whose row
        // the user scrolled to manually is resolved (cancelled) instead.
        return state.visibleTrackID != currentTrackID
    }

    var body: some View {
        Group {
            if showsButton {
                Button(action: tap) {
                    HStack(spacing: 6) {
                        if isPending {
                            ProgressView()
                                .controlSize(.small)
                            Text("载入中")
                        } else {
                            Image(systemName: "scope")
                                .foregroundStyle(Theme.accent)
                            Text("定位当前")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .compatGlass(interactive: true, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(isPending ? "正在等待当前歌曲载入，点按取消定位" : "定位到当前播放歌曲")
                .accessibilityIdentifier("locateCurrentTrack")
                .padding(.bottom, chromeClearance)
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottomTrailing)))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showsButton)
        .animation(.easeInOut(duration: 0.25), value: isPending)
        .onChange(of: currentTrackID) { newTrackID in
            // A locate intent belongs to the song it was armed for.
            cancelPending()
            scrollGeneration += 1
            state.clearStaleVisible(currentTrackID: newTrackID)
        }
        .onChange(of: displayedTracks.map(\.id)) { _ in resolvePending() }
        .onChange(of: loadedTracks.count) { _ in resolvePending() }
        .onChange(of: isLoading) { _ in resolvePending() }
        .onChange(of: isLoadingMore) { _ in resolvePending() }
        .onChange(of: state.visibleTrackID) { _ in resolvePending() }
    }

    private func tap() {
        guard let currentTrackID else { return }
        if isPending {
            cancelPending()
            return
        }
        switch availability {
        case .hidden:
            break
        case .ready:
            scroll(to: currentTrackID)
        case .filteredOut:
            armPending(currentTrackID)
            clearFilter()
        case .notLoadedYet:
            armPending(currentTrackID)
            if isLoading || isLoadingMore {
                ToastCenter.shared.show(String(localized: "当前歌曲还在载入中，载入后自动定位"))
            }
            resolvePending()
        }
    }

    private func armPending(_ trackID: Int) {
        pendingTrackID = trackID
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, pendingTrackID == trackID else { return }
            cancelPending()
            ToastCenter.shared.show(String(localized: "当前歌曲还没载入完成，稍后再试"))
        }
    }

    private func cancelPending() {
        pendingTrackID = nil
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
    }

    /// Runs whenever the list, loading state, or row visibility changes while
    /// a locate is armed: scroll once the row exists, drop the intent if the
    /// user reached it manually, or give up once loading settles without it.
    private func resolvePending() {
        guard let pendingTrackID, pendingTrackID == currentTrackID else { return }
        if state.visibleTrackID == pendingTrackID {
            cancelPending()
            return
        }
        switch availability {
        case .ready:
            cancelPending()
            // Let the just-updated list lay out before scrolling into it.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                guard currentTrackID == pendingTrackID else { return }
                scroll(to: pendingTrackID)
            }
        case .filteredOut:
            // The chunk landed but the search filter hides the row.
            clearFilter()
        case .notLoadedYet:
            if !isLoading && !isLoadingMore {
                cancelPending()
                ToastCenter.shared.show(String(localized: "当前歌曲还没载入完成，稍后再试"))
            }
        case .hidden:
            cancelPending()
        }
    }

    private func scroll(to trackID: Int) {
        scrollGeneration += 1
        let generation = scrollGeneration
        let anchor = CurrentTrackAnchorID(trackID: trackID)
        state.flashHighlight(trackID: trackID)
        withAnimation(.easeInOut(duration: 0.45)) {
            proxy.scrollTo(anchor, anchor: .center)
        }
        // Lazy stacks estimate off-screen row positions; a short second
        // scroll once the target has materialized corrects any drift.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard generation == scrollGeneration, currentTrackID == trackID else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(anchor, anchor: .center)
            }
        }
    }
}
