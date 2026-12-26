import SwiftUI

/// Stable identity of one song row, shared by the list's `ForEach` and by
/// `ScrollViewProxy.scrollTo`. The explicit `.id` must sit on the row's root
/// view: an ID nested in a row background only exists once a lazy stack has
/// materialized that row, so scrolling to a far-off current track silently
/// did nothing. Every row of a locating list carries its own ID (the same
/// value the `ForEach` already diffs by), so identities never churn when
/// the current track changes. Locating lists must not use custom row IDs,
/// whose scroll target the button cannot reconstruct from the track ID.
struct TrackRowScrollID: Hashable {
    let custom: String?
    let trackID: Int

    init(custom: String?, trackID: Int) {
        self.custom = custom
        self.trackID = trackID
    }

    init(trackID: Int) {
        self.init(custom: nil, trackID: trackID)
    }
}

/// Applies a row's scroll ID at its root, when the list opted into locating.
struct TrackRowScrollIDModifier: ViewModifier {
    let id: TrackRowScrollID?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id {
            content.id(id)
        } else {
            content
        }
    }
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

/// Transient highlight behind the current track's row, plus its on-screen
/// visibility report. Living in the row's background keeps the row graph
/// (hover, tap highlight, download state) untouched when the current track
/// moves to another song. The scroll ID itself lives on the row root
/// (`TrackRowScrollID`); an ID here would not exist until the lazy stack
/// materializes the row.
struct CurrentTrackAnchorBackground: View {
    @ObservedObject var state: CurrentTrackLocateState
    let trackID: Int

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
            .fill(Theme.accent.opacity(state.highlightedTrackID == trackID ? 0.16 : 0))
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

/// Floating icon-only "定位当前" button for playlist/album detail pages.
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
    /// Track whose post-change grace period has provably expired. The
    /// button is suppressed by default for a `.ready` row and only
    /// shows once this equals the current track: the anchor's
    /// visibility callback lands a layout pass after the track change,
    /// and until it does "not yet known on screen" reads as "off
    /// screen". Setting the hold after the fact (onAppear/onChange)
    /// still flashed, because SwiftUI could recompute the body with
    /// the old state first; inverting the default removes that frame.
    /// A row genuinely off screen never calls back, so the button
    /// simply appears ~350ms later.
    @State private var graceExpiredTrackID: Int?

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
        // Default-suppressed grace (see `graceExpiredTrackID`): only a
        // row among the displayed rows can call back, so filtered-out
        // and not-loaded tracks show immediately as before.
        if availability == .ready, graceExpiredTrackID != currentTrackID { return false }
        // Already on screen: nothing to locate. A pending locate whose row
        // the user scrolled to manually is resolved (cancelled) instead.
        return state.visibleTrackID != currentTrackID
    }

    /// Key for the grace timer: restarting it whenever the current
    /// track changes or the row becomes `.ready` (list finished
    /// loading) keeps the suppression window anchored to the moment
    /// the visibility callback could first arrive.
    private struct GraceKey: Equatable {
        let trackID: Int?
        let isReady: Bool
    }

    var body: some View {
        Group {
            if showsButton {
                Button(action: tap) {
                    Group {
                        if isPending {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "scope")
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    // Same diameter as the native tab bar's library
                    // circle below it, so the two stack as one column;
                    // call sites pad the trailing edge to that circle's
                    // centre line. 48pt is inferred from the diameter
                    // ratio in a device screenshot (the old 56pt button
                    // measured about 56:48 against the library circle),
                    // not a published system size — confirm on device.
                    .frame(width: 48, height: 48)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(isPending ? "正在等待当前歌曲载入，点按取消定位" : "定位到当前播放歌曲")
                .accessibilityIdentifier("locateCurrentTrack")
                .padding(.bottom, chromeClearance)
                // Call sites pad to the page edge (24pt); the extra 6pt
                // puts this circle's centre on the native tab library
                // circle's centre line below it (24 + 6 + 24 = 54pt from
                // the edge, as with the old 56pt button at 24 + 2 + 28).
                .padding(.trailing, 6)
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottomTrailing)))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showsButton)
        .animation(.easeInOut(duration: 0.25), value: isPending)
        .task(id: GraceKey(trackID: currentTrackID, isReady: availability == .ready)) {
            guard let currentTrackID, availability == .ready else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            graceExpiredTrackID = currentTrackID
        }
        .onDisappear { graceExpiredTrackID = nil }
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
        Haptics.fire(.locate)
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
        let anchor = TrackRowScrollID(trackID: trackID)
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
