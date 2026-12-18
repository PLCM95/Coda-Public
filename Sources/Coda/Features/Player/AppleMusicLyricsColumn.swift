import Combine
import SwiftUI

private struct NowPlayingLyricsPresentedKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var nowPlayingLyricsPresented: Bool {
        get { self[NowPlayingLyricsPresentedKey.self] }
        set { self[NowPlayingLyricsPresentedKey.self] = newValue }
    }
}

#if os(iOS)
import UIKit

struct NowPlayingLyricsInterface {
    let isVisible: Bool
    let bottomOverlayHeight: CGFloat
    let onVisibilityChange: (Bool) -> Void
    let onInteraction: () -> Void
}

private struct NowPlayingLyricsInitialFocusPreparedKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

private struct NowPlayingLyricsInterfaceKey: EnvironmentKey {
    static let defaultValue: NowPlayingLyricsInterface? = nil
}

extension EnvironmentValues {
    var nowPlayingLyricsInitialFocusPrepared: (() -> Void)? {
        get { self[NowPlayingLyricsInitialFocusPreparedKey.self] }
        set { self[NowPlayingLyricsInitialFocusPreparedKey.self] = newValue }
    }

    var nowPlayingLyricsInterface: NowPlayingLyricsInterface? {
        get { self[NowPlayingLyricsInterfaceKey.self] }
        set { self[NowPlayingLyricsInterfaceKey.self] = newValue }
    }
}
#endif

/// Playback following uses the MeloX line-position cascade. The native scroll
/// view still owns browsing, hit testing and accessibility.
struct AppleMusicLyricsColumn: View {
    let lyrics: ParsedLyrics

    /// Only tap-to-seek needs the player. Observing it would re-run this body
    /// (and diff every row) on unrelated updates such as volume or buffering.
    private var player: PlayerService { .shared }
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var blurGate = LyricBlurGate.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.nowPlayingLyricsPresented) private var isPresented
    #if os(iOS)
    @Environment(\.nowPlayingLyricsInterface) private var lyricsInterface
    @Environment(\.nowPlayingLyricsInitialFocusPrepared) private var onInitialFocusPrepared
    #endif
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @State private var activeIndex: Int?
    @State private var displayedActiveIndices: Set<Int> = []

    /// The column's single decision point. Every scroll decision is made by
    /// `handle(_:proxy:height:)` arbitrating on this mode; no other code
    /// path may scroll, settle or reveal:
    /// - `hidden`: behind the artwork / another panel / player closed.
    ///   Bookkeeping and silent pre-centring only; never reports prepared,
    ///   so a stale position can never be revealed on return.
    /// - `entering`: presented but not yet confirmed centred. The column
    ///   hides itself until the settle confirms the current line is on the
    ///   anchor (or a short fallback deadline passes), then reveals once —
    ///   no dim, off-centre interval.
    /// - `following`: centred and tracking playback line changes.
    /// - `browsing`: the person is dragging (plus the 3s hold after). All
    ///   follow/settle/seek resyncs stand down until the hold expires or a
    ///   line is tapped, matching Apple Music.
    private enum Mode: Equatable {
        case hidden, entering, following, browsing
    }
    @State private var mode: Mode = .hidden
    private var isUserScrolling: Bool { mode == .browsing }
    /// Distinguishes successive entries so an earlier entry's reveal
    /// fallback cannot reveal a later one early.
    @State private var entryGeneration = 0
    @State private var scrollGeometry = LyricScrollGeometry()
    #if os(macOS)
    @State private var movement: DesktopLyricScrollTransition?
    #else
    @State private var movement: LyricScrollMovement?
    #endif
    @State private var seekFeedback: LyricSeekFeedback?
    /// Bumped whenever an anchor settle is superseded (leaving the page,
    /// manual scrolling, a newer trigger) so its deferred passes stand down.
    @State private var anchorSettleGeneration = 0
    /// Entry completion waiting for the settle to confirm the current line
    /// is actually centred. Reporting prepared right after the first
    /// `scrollTo` revealed lyrics that had landed rows short of the anchor
    /// (all dim, no highlight) until the next line change jumped them into
    /// place. Kept across superseding settles (overlay-height changes
    /// restart the passes mid-entry) so the report is not lost. Every exit
    /// from `entering` disposes of it explicitly: fired on reveal, browsing
    /// takeover or tap; dropped on leaving — never left as an orphan.
    @State private var pendingPrepared: (() -> Void)?

    /// Current line sits at about 57% of the *visible* lyrics region
    /// (mid-lower screen, per user screenshot 2026-12-18). The column extends under
    /// the playback controls, so the fraction applies to the height above
    /// that overlay, and rows align by their centre so wrapped lines sit
    /// at the same place.
    private let anchorFraction: CGFloat = 0.57
    @State private var currentViewportHeight: CGFloat = 0

    private var bottomOverlayHeight: CGFloat {
        #if os(iOS)
        lyricsInterface?.bottomOverlayHeight ?? 0
        #else
        0
        #endif
    }

    /// Screen Y the current row's centre should land on.
    private func anchorY(height: CGFloat) -> CGFloat {
        max(0, height - bottomOverlayHeight) * anchorFraction
    }

    /// The Mac jumps the scroll view and slides the rows from their old places.
    /// The lazy stack unmounts whatever leaves the scroll view, so departing
    /// lines vanished at once. Extend it above the visible column instead; the
    /// surrounding clip and content shape keep the extra area inert.
    private var overscan: CGFloat {
        #if os(macOS)
        320
        #else
        0
        #endif
    }

    /// `scrollTo` aligns one unit point of the row with the same point of the
    /// (extended) scroll view; solve for the one that lands on `anchor`.
    private func scrollAnchor(for index: Int, height: CGFloat) -> UnitPoint {
        let row = scrollGeometry.measured[index]?.height ?? 60
        let free = height + overscan - row
        guard free > 1 else { return UnitPoint(x: 0.5, y: anchorFraction) }
        // scrollTo aligns unit point `a` of the row with `a` of the scroll
        // view, landing the row's top at a * free. Solve for the row centre
        // on anchorY (plus the Mac overscan shift).
        let a = (overscan + anchorY(height: height) - row / 2) / free
        return UnitPoint(x: 0.5, y: min(max(a, 0), 1))
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int, height: CGFloat, transaction: Transaction) {
        let measured = overscan == 0 || scrollGeometry.mounted.contains(index)
        withTransaction(transaction) {
            proxy.scrollTo(lyrics.lines[index].id, anchor: scrollAnchor(for: index, height: height))
        }
        guard !measured else { return }
        // The row only got its height by scrolling there; settle on it.
        DispatchQueue.main.async {
            guard scrollGeometry.followedIndex == index, lyrics.lines.indices.contains(index) else { return }
            withTransaction(transaction) {
                proxy.scrollTo(lyrics.lines[index].id, anchor: scrollAnchor(for: index, height: height))
            }
        }
    }

    private func primaryFontSize(width: CGFloat) -> CGFloat {
        // Whole points: a live resize must not retypeset every row each frame.
        min(48, max(36, 36 + (width - 600) * 0.035)).rounded()
    }

    var body: some View {
        GeometryReader { viewport in
            let fontSize = primaryFontSize(width: viewport.size.width)
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 25 * fontSize / 36) {
                        Color.clear.frame(height: anchorY(height: viewport.size.height) + overscan)
                        ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { index, line in
                            AppleMusicLyricRow(
                                line: line,
                                isActive: (mode == .hidden ? displayedActiveIndices : cursor.activeIndices).contains(index),
                                distance: index - (activeIndex ?? 0),
                                isBrowsing: isUserScrolling,
                                isSeekTarget: seekFeedback?.index == index,
                                fontSize: fontSize,
                                viewportHeight: viewport.size.height
                            ) {
                                handle(.rowTapped(index), proxy: proxy, height: viewport.size.height)
                            }
                            // Rows only re-render when their own visual inputs
                            // change; a line change touches a handful of rows.
                            .equatable()
                            #if os(macOS)
                            .modifier(DesktopLyricScrollPosition(phase: movement?.position(for: index) ?? .idle))
                            #else
                            .modifier(LyricScrollPosition(index: index, movement: movement, geometry: scrollGeometry))
                            #endif
                            // Measure outside the follow offset: a frame read
                            // inside it includes the animated displacement, and
                            // the next line change would start from that error.
                            // Writing frames directly avoids merging a
                            // preference dictionary across every visible row.
                            .onGeometryChange(for: CGRect.self) { row in
                                row.frame(in: .named("appleMusicLyricContent"))
                            } action: { frame in
                                let previous = scrollGeometry.measured[index]
                                scrollGeometry.measured[index] = frame
                                let changed = previous == nil
                                    || abs(previous!.height - frame.height) > 1
                                    || abs(previous!.minY - frame.minY) > 2
                                if changed {
                                    scrollGeometry.geometryRevision &+= 1
                                    handle(.followedRowRemeasured(index),
                                           proxy: proxy, height: viewport.size.height)
                                }
                            }
                            // A retained row can reappear with an unchanged
                            // frame, which reports no new geometry.
                            .onAppear {
                                if scrollGeometry.mounted.insert(index).inserted {
                                    scrollGeometry.geometryRevision &+= 1
                                }
                            }
                            .onDisappear {
                                if scrollGeometry.mounted.remove(index) != nil {
                                    scrollGeometry.geometryRevision &+= 1
                                }
                            }
                            .id(line.id)
                            .accessibilityIdentifier("syncedLyricLine-\(index)")
                        }
                        Color.clear.frame(height: max(0, viewport.size.height - anchorY(height: viewport.size.height)))
                    }
                    .padding(.horizontal, flushPanelEdges ? 24 : 28)
                    .coordinateSpace(name: "appleMusicLyricContent")
                    .background {
                        GeometryReader { content in
                            Color.clear.preference(
                                key: LyricsScrollOffset.self,
                                value: content.frame(in: .named("appleMusicLyricViewport")).minY
                            )
                        }
                    }
                    #if os(iOS)
                    .background {
                        // A background receives only unclaimed taps, which
                        // toggle the controls. Lyric buttons only seek.
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { lyricsInterface?.onInteraction() }
                            .accessibilityHidden(true)
                    }
                    .background {
                        if let lyricsInterface, isPresented {
                            LyricsInterfaceScrollObserver(interface: lyricsInterface)
                        }
                    }
                    #endif
                }
                #if os(macOS)
                .scrollClipDisabled()
                .padding(.top, -overscan)
                #endif
                .coordinateSpace(name: "appleMusicLyricViewport")
                // Scroll masks only affect drawing. Keep offscreen lyric-row
                // buttons from receiving taps outside the visible column.
                .contentShape(Rectangle())
                .clipped()
                // Reveal only once centred (see `Mode.entering`). The
                // portrait entrance gate fades on top of this; panel
                // switches, rotation and track-change remounts, which have
                // no parent gate, are covered by this one.
                .opacity(mode == .entering ? 0 : 1)
                .accessibilityIdentifier("syncedLyricsScroll")
                .mask {
                    lyricsViewportMask(height: viewport.size.height)
                }
                .padding(.horizontal, flushPanelEdges ? -24 : 0)
                .task(id: movement?.id) {
                    #if os(macOS)
                    await runDesktopMovement(proxy: proxy, height: viewport.size.height)
                    #else
                    // A revised lazy height can end the native scroll short of
                    // the destination; never leave rows displaced afterwards.
                    guard let current = movement else { return }
                    if current.isFrozen {
                        // Browsing froze the wave mid-flight; its offsets
                        // decay by time, but a finger held still produces no
                        // scroll frames to re-render them. Tick the observed
                        // offset so the decay is drawn, then clear at zero.
                        let ticks = Int(current.duration / 0.016) + 2
                        for _ in 0..<ticks {
                            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                            guard movement?.id == current.id else { return }
                            scrollGeometry.movingOffset = scrollGeometry.offset
                        }
                        if movement?.id == current.id { movement = nil }
                        return
                    }
                    do { try await Task.sleep(for: .seconds(current.duration + 0.4)) } catch { return }
                    guard movement?.id == current.id else { return }
                    // The native spring can outlast the computed duration
                    // (or a correction interrupted it): clearing here
                    // snapped any residual row offset to zero in one
                    // frame. Decay the remainder like a browsing freeze
                    // instead; the frozen branch above ticks it to zero.
                    let residual = current.maximumResidualOffset(at: scrollGeometry.offset)
                    movement = residual > 0.5 ? current.frozen(at: scrollGeometry.offset) : nil
                    #endif
                }
                .onPreferenceChange(LyricsScrollOffset.self) { offset in
                    // Record every real movement, however slow: the old
                    // 0.5pt-per-sample gate missed the spring's tail and
                    // small animated corrections (each frame <0.5pt), so
                    // the settle judged a still-moving column and issued
                    // corrections that fought the motion — the occasional
                    // up-down jump on entry and on browsing return.
                    scrollGeometry.recordOffset(offset)
                    #if os(iOS)
                    if movement != nil {
                        scrollGeometry.movingOffset = offset
                        // Do not clear the movement when the offset first
                        // crosses the destination: the native spring is
                        // still rebounding then, and clearing here let the
                        // settle judge that rebound. The movement task
                        // owns the lifecycle (duration + decay of any
                        // residual), aligned with the native spring.
                    }
                    #endif
                }
                .task(id: seekFeedback?.id) {
                    guard let feedback = seekFeedback else { return }
                    // Keep confirmation through the scroll spring, including
                    // tapping the current line. A new tap cancels this task.
                    do {
                        try await Task.sleep(for: .milliseconds(reduceMotion ? 150 : 380))
                        for _ in 0..<40 {
                            try Task.checkCancellation()
                            guard seekFeedback?.id == feedback.id else { return }
                            if !isDesktopAnimating,
                               let frame = scrollGeometry.frames[feedback.index], let offset = scrollGeometry.offset,
                               cursor.activeIndex == feedback.index,
                               abs(frame.minY + frame.height / 2 + offset
                                   - anchorY(height: viewport.size.height)) <= 2 {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(50))
                        }
                    } catch { return }
                    guard seekFeedback?.id == feedback.id else { return }
                    seekFeedback = nil
                }
                .onChange(of: cursor.activeIndices) { indices in
                    if mode != .hidden {
                        displayedActiveIndices = indices
                    }
                }
                .onChange(of: reduceMotion) { reduced in
                    if reduced { movement = nil }
                }
                .onAppear { handle(.appeared, proxy: proxy, height: viewport.size.height) }
                .onDisappear { handle(.disappeared, proxy: proxy, height: viewport.size.height) }
                .onChange(of: isPresented) { visible in
                    handle(.presentedChanged(visible), proxy: proxy, height: viewport.size.height)
                }
                .onChange(of: cursor.activeIndex) { index in
                    handle(.lineChanged(index), proxy: proxy, height: viewport.size.height)
                }
                .onChange(of: cursor.seekRevision) { _ in
                    handle(.seekRevisionChanged, proxy: proxy, height: viewport.size.height)
                }
                .onChange(of: lyrics) { _ in
                    handle(.lyricsChanged, proxy: proxy, height: viewport.size.height)
                }
                .onChange(of: bottomOverlayHeight) { _ in
                    handle(.overlayChanged, proxy: proxy, height: viewport.size.height)
                }
                .onChange(of: dynamicTypeSize) { _ in
                    handle(.dynamicTypeChanged, proxy: proxy, height: viewport.size.height)
                }
                #if os(macOS)
                .onChange(of: viewport.size) { size in
                    handle(.viewportChanged(size), proxy: proxy, height: size.height)
                }
                .task(id: viewport.size) {
                    // Live resize can deliver a new size each frame. Only the
                    // final layout needs to restore the current lyric's anchor.
                    do {
                        try await Task.sleep(nanoseconds: 120_000_000)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    handle(.viewportSettled, proxy: proxy, height: viewport.size.height)
                }
                #else
                .onChange(of: viewport.size) { size in
                    handle(.viewportChanged(size), proxy: proxy, height: size.height)
                }
                #endif
                .lyricsScrollTracking(isUserScrolling: Binding(
                    get: { mode == .browsing },
                    set: { browsing in
                        // Only the start of a manual scroll is taken from
                        // the tracker. Clearing is owned by the resume
                        // callback / entry / tap events, so the mode can
                        // never be cleared without its scroll decision.
                        if browsing {
                            handle(.browsingBegan, proxy: proxy, height: viewport.size.height)
                        }
                    }
                )) {
                    handle(.browsingEnded, proxy: proxy, height: viewport.size.height)
                }
            }
        }
    }

    private func lyricsViewportMask(height: CGFloat) -> some View {
        #if os(iOS)
        let overlay = lyricsInterface.map { $0.isVisible ? $0.bottomOverlayHeight : 0 } ?? 0
        #else
        let overlay: CGFloat = 0
        #endif
        let bottom = min(1, max(0.12, (height - overlay) / max(height, 1)))
        return LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: min(0.10, bottom * 0.2)),
            .init(color: .black, location: max(0.10, bottom - 0.10)),
            .init(color: .clear, location: bottom),
            .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.34), value: bottom)
    }

    // MARK: - State machine

    /// Every event that can move the column. `handle` is the only place
    /// that arbitrates them against `mode`; view modifiers merely forward.
    private enum Event {
        case appeared
        case disappeared
        case presentedChanged(Bool)
        case lineChanged(Int?)
        case seekRevisionChanged
        case lyricsChanged
        case viewportChanged(CGSize)
        case viewportSettled
        case overlayChanged
        case dynamicTypeChanged
        case browsingBegan
        case browsingEnded
        case rowTapped(Int)
        case followedRowRemeasured(Int)
    }

    /// Whether a position-affecting event must merge into the running
    /// entry/return transaction (or an in-flight correction) instead of
    /// issuing its own scroll: the settle reads live target/geometry on
    /// its next still pass and applies everything at once.
    private var shouldMergeIntoTransaction: Bool {
        scrollGeometry.returnTransactionActive
            || Date() < scrollGeometry.correctionInFlightUntil
            || (scrollGeometry.anchorSettleActive && movement != nil)
    }

    private func mergeIntoTransaction(proxy: ScrollViewProxy, height: CGFloat) {
        scrollGeometry.pendingMergedEvent = true
        if !scrollGeometry.anchorSettleActive {
            startAnchorSettle(proxy: proxy, height: height,
                              animatedCorrection: scrollGeometry.returnTransactionActive)
        }
    }

    private func handle(_ event: Event, proxy: ScrollViewProxy, height: CGFloat) {
        switch event {
        case .appeared:
            // A fresh mount starts `hidden`. Re-appearing in place (same
            // instance) keeps its mode and position instead of re-entering.
            guard mode == .hidden else { return }
            if isPresented {
                enter(proxy: proxy, height: height)
            } else {
                centreSilently(proxy: proxy, height: height)
            }

        case .disappeared:
            leave()

        case .presentedChanged(let visible):
            if visible {
                enter(proxy: proxy, height: height)
            } else {
                leave()
            }

        case .lineChanged(let index):
            // A seek publishes its new line together with a revision:
            // restore the position instead of animating across the song.
            let seeked = scrollGeometry.handledRevision.map { $0 != cursor.seekRevision } ?? false
            scrollGeometry.handledRevision = cursor.seekRevision
            switch mode {
            case .hidden, .browsing:
                // Bookkeeping only. Behind the artwork the next entry
                // re-centres; while browsing the reader owns the position
                // and the resume (hold expiry or tap) returns to the line
                // that is current then, however many lines passed.
                activeIndex = index
                scrollGeometry.followedIndex = index
            case .entering:
                if let feedback = seekFeedback {
                    if index == feedback.index { return }
                    seekFeedback = nil
                }
                if scrollGeometry.returnTransactionActive {
                    // Entry transaction owns the position: bookkeep only,
                    // the settle retargets to the new line on its next
                    // still pass instead of stacking a second scroll.
                    activeIndex = index
                    scrollGeometry.followedIndex = index
                    scrollGeometry.pendingMergedEvent = true
                    return
                }
                // Invisible until centred: jump, never wave, and let the
                // running settle retarget (a seek restarts it).
                follow(index, proxy: proxy, height: height, animated: false)
                if seeked {
                    startAnchorSettle(proxy: proxy, height: height, correctionDelay: 0.1)
                }
            case .following:
                if scrollGeometry.returnTransactionActive, seekFeedback == nil {
                    // Browsing-return transaction in flight: a line change
                    // only retargets the settle. Issuing a wave here
                    // stacked two springs on one position (occasional
                    // jump, worse on fast timed-word lines).
                    activeIndex = index
                    scrollGeometry.followedIndex = index
                    scrollGeometry.pendingMergedEvent = true
                    return
                }
                // The tap already requested its scroll. Do not restart
                // that animation when the playback cursor catches up.
                if let feedback = seekFeedback {
                    if index == feedback.index { return }
                    seekFeedback = nil
                }
                if seeked {
                    follow(index, proxy: proxy, height: height, animated: false)
                    // A far seek lands on estimated row heights;
                    // verify the anchor once the target is measured.
                    startAnchorSettle(proxy: proxy, height: height,
                                      correctionDelay: 0.25, extendGrace: false)
                } else if index != scrollGeometry.followedIndex {
                    follow(index, proxy: proxy, height: height, animated: !blurGate.suppressed)
                }
            }

        case .seekRevisionChanged:
            scrollGeometry.handledRevision = cursor.seekRevision
            switch mode {
            case .hidden, .browsing:
                // Bookkeeping only: a resync/seek must not pull a hidden
                // column's prepared state or a browsing reader anywhere.
                return
            case .entering, .following:
                if let feedback = seekFeedback,
                   feedback.revision == cursor.seekRevision || feedback.index == cursor.activeIndex { return }
                if shouldMergeIntoTransaction {
                    // The settle retargets to the seeked line once still;
                    // an unanimated follow here cut the return spring.
                    mergeIntoTransaction(proxy: proxy, height: height)
                    return
                }
                // Resyncs after playback starts keep the same line. Do not
                // cut its running scroll.
                if mode == .following, cursor.activeIndex == scrollGeometry.followedIndex,
                   movement != nil { return }
                seekFeedback = nil
                follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
                startAnchorSettle(proxy: proxy, height: height,
                                  correctionDelay: 0.25, extendGrace: false)
            }

        case .lyricsChanged:
            // Lyrics arriving (or being replaced by a better
            // source/translation): every row height is an estimate again,
            // so one scrollTo lands short. Re-verify against the new
            // geometry — silently while hidden, so the next entry confirms
            // immediately; not at all while browsing.
            seekFeedback = nil
            switch mode {
            case .hidden:
                centreSilently(proxy: proxy, height: height)
            case .browsing:
                activeIndex = cursor.activeIndex
                scrollGeometry.followedIndex = cursor.activeIndex
            case .entering, .following:
                if shouldMergeIntoTransaction {
                    activeIndex = cursor.activeIndex
                    scrollGeometry.followedIndex = cursor.activeIndex
                    mergeIntoTransaction(proxy: proxy, height: height)
                    return
                }
                follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
                startAnchorSettle(proxy: proxy, height: height)
            }

        case .viewportChanged(let size):
            currentViewportHeight = size.height
            #if os(iOS)
            // Entry transitions resize the column over several frames; each
            // change restarts the settle, so it can only confirm once the
            // height has stopped moving. Follow the cursor's line, not the
            // possibly stale `activeIndex` state.
            guard mode == .entering || mode == .following, seekFeedback == nil else { return }
            if shouldMergeIntoTransaction {
                // Height is already recorded; the settle judges against
                // the live height once still. Following on every resize
                // frame restarted the scroll mid-return.
                mergeIntoTransaction(proxy: proxy, height: size.height)
                return
            }
            DispatchQueue.main.async {
                guard mode == .entering || mode == .following, seekFeedback == nil else { return }
                follow(cursor.activeIndex, proxy: proxy, height: size.height, animated: false)
                startAnchorSettle(proxy: proxy, height: size.height)
            }
            #endif

        case .viewportSettled:
            // macOS live-resize debounce landed (see the task in `body`).
            guard mode == .following else { return }
            follow(activeIndex, proxy: proxy, height: height, animated: false)

        case .overlayChanged, .dynamicTypeChanged:
            // The controls' measured height / annotation typesetting can
            // land after the entry sync, shifting anchorY with no viewport
            // resize to notice it.
            guard mode == .entering || mode == .following, seekFeedback == nil else { return }
            if shouldMergeIntoTransaction {
                // Controls auto-hiding mid-return shifted anchorY and the
                // unanimated follow here was a visible jump; merge it —
                // the settle reads the live overlay height when still.
                mergeIntoTransaction(proxy: proxy, height: height)
                return
            }
            if case .overlayChanged = event {
                follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
                startAnchorSettle(proxy: proxy, height: height)
            } else {
                startAnchorSettle(proxy: proxy, height: height, correctionDelay: 0.1)
            }

        case .browsingBegan:
            guard mode == .entering || mode == .following else { return }
            // Taking over mid-entry reveals at once: the reader asked for
            // the lyrics, and the prepared report is fired, not orphaned.
            revealIfEntering()
            mode = .browsing
            // Manual scrolling owns the position from here; no settle pass
            // may pull it back.
            cancelAnchorSettle(clearGrace: true)
            seekFeedback = nil
            #if os(macOS)
            // A started desktop transition decays by time and does not
            // fight the drag; an unstarted one would still issue its
            // scrollTo, so drop only that.
            if movement?.startedAt == nil { movement = nil }
            #else
            // Freeze the wave instead of clearing it: clearing snapped
            // every displaced row back at once (the drag-start jump /
            // double-line ghost). Frozen offsets decay to zero smoothly.
            if let movement, !movement.isFrozen {
                self.movement = movement.frozen(at: scrollGeometry.offset)
            }
            #endif

        case .browsingEnded:
            // The 3s hold expired. Return to the current line animated,
            // then verify with animated corrections — the old unanimated
            // settle correction was the visible jump after the return.
            guard mode == .browsing else { return }
            mode = .following
            scrollGeometry.returnTransactionActive = true
            follow(cursor.activeIndex, proxy: proxy, height: height,
                   animated: true, isBrowsingReturn: true)
            startAnchorSettle(proxy: proxy, height: height,
                              correctionDelay: 0.45, animatedCorrection: true)

        case .rowTapped(let index):
            guard mode != .hidden, lyrics.lines.indices.contains(index) else { return }
            // A tap takes ownership of the position and resumes following;
            // an entry settle must not correct after it.
            revealIfEntering()
            mode = .following
            cancelAnchorSettle(clearGrace: true)
            seekFeedback = LyricSeekFeedback(
                index: index, revision: cursor.seekRevision &+ 1
            )
            player.seek(to: lyrics.lines[index].time - player.lyricsTimeOffset)
            follow(index, proxy: proxy, height: height, animated: true, isManualSeek: true)

        case .followedRowRemeasured(let index):
            // The followed row's real height (or a shift from rows mounting
            // above it) can arrive after the settle passes stood down,
            // moving it off the anchor with nothing left to correct it.
            // Within the grace window after an entry/lyrics/layout trigger,
            // re-check once the new geometry is in. Browsing, a tap seek
            // or a running wave own the position instead.
            guard mode == .entering || mode == .following, seekFeedback == nil,
                  movement == nil, !scrollGeometry.anchorSettleActive,
                  Date() < scrollGeometry.anchorGraceUntil,
                  index == scrollGeometry.followedIndex
            else { return }
            DispatchQueue.main.async {
                guard mode == .entering || mode == .following, seekFeedback == nil,
                      movement == nil, !scrollGeometry.anchorSettleActive,
                      Date() < scrollGeometry.anchorGraceUntil,
                      scrollGeometry.followedIndex == index,
                      let frame = scrollGeometry.frames[index],
                      let offset = scrollGeometry.offset
                else { return }
                let liveHeight = currentViewportHeight > 0 ? currentViewportHeight : height
                guard abs(frame.minY + frame.height / 2 + offset
                          - anchorY(height: liveHeight)) > 2 else { return }
                if !scrollGeometry.isStill {
                    // Geometry is still settling; let the settle judge
                    // once still instead of jumping now.
                    startAnchorSettle(proxy: proxy, height: liveHeight,
                                      extendGrace: false, animatedCorrection: true)
                    return
                }
                // Animated: the unanimated jump here was visible after
                // far browsing returns (rows mounting above revised minY).
                follow(cursor.activeIndex, proxy: proxy, height: liveHeight, animated: true)
                startAnchorSettle(proxy: proxy, height: liveHeight,
                                  extendGrace: false, animatedCorrection: true)
            }
        }
    }

    /// Presented entry: centre the current line, reveal only once the
    /// settle confirms it is on the anchor. Always re-centres, even when
    /// the same line is still playing: the scroll offset may be stale
    /// (manual browsing before leaving, a lazy-stack estimate that landed
    /// short), and no line change may come for a while.
    private func enter(proxy: ScrollViewProxy, height: CGFloat) {
        mode = .entering
        entryGeneration &+= 1
        let entry = entryGeneration
        cancelAnchorSettle()
        scrollGeometry.returnTransactionActive = true
        let generation = anchorSettleGeneration
        #if os(iOS)
        pendingPrepared = onInitialFocusPrepared
        #else
        pendingPrepared = nil
        #endif
        seekFeedback = nil
        movement = nil
        // Entry is an explicit request to see the current line; a browsing
        // hold left over from before leaving must not block the sync. The
        // tracking modifier's pending resume sees the mode has moved on
        // and stands down instead of scrolling a second time.
        displayedActiveIndices = cursor.activeIndices
        activeIndex = cursor.activeIndex
        scrollGeometry.followedIndex = cursor.activeIndex
        scrollGeometry.handledRevision = cursor.seekRevision
        if height > 0 { currentViewportHeight = height }
        // Defer one tick so the scroll view has laid out (and frame 1 of the
        // artwork shrink animation stays free of synchronous list layout).
        DispatchQueue.main.async {
            guard generation == anchorSettleGeneration, mode == .entering else { return }
            // Read the target now, not at entry: lyrics/cursor may only
            // have caught up during the deferred tick.
            follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
            // Reveal fires from the settle once the row is confirmed
            // centred (or the passes run out).
            startAnchorSettle(proxy: proxy, height: height)
        }
        // Fallback reveal, matching the portrait entrance's unprepared
        // deadline: never hold the lyrics blank past it, even if centring
        // could not be confirmed (late geometry, empty column). The settle
        // keeps correcting afterwards in `following`.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard entry == entryGeneration else { return }
            revealIfEntering()
        }
    }

    /// Hidden pre-centring (behind the artwork, preload, track-change
    /// remount, late lyrics): position the current line so the next entry
    /// confirms immediately, but never report prepared and never reveal —
    /// the marker must not survive leaving, or the return would reveal a
    /// stale position.
    private func centreSilently(proxy: ScrollViewProxy, height: CGFloat) {
        mode = .hidden
        cancelAnchorSettle()
        let generation = anchorSettleGeneration
        pendingPrepared = nil
        seekFeedback = nil
        movement = nil
        displayedActiveIndices = cursor.activeIndices
        activeIndex = cursor.activeIndex
        scrollGeometry.followedIndex = cursor.activeIndex
        scrollGeometry.handledRevision = cursor.seekRevision
        if height > 0 { currentViewportHeight = height }
        DispatchQueue.main.async {
            guard generation == anchorSettleGeneration, mode == .hidden else { return }
            follow(cursor.activeIndex, proxy: proxy, height: height, animated: false)
            startAnchorSettle(proxy: proxy, height: height, silent: true)
        }
    }

    /// Leaving the lyrics (artwork, another panel, player closed, column
    /// unmounted) invalidates entry state outright: the next return is a
    /// fresh `entering`, however it happens.
    private func leave() {
        mode = .hidden
        entryGeneration &+= 1
        cancelAnchorSettle(clearGrace: true)
        pendingPrepared = nil
        seekFeedback = nil
        movement = nil
    }

    /// The one exit from `entering` to visible: fires the prepared report
    /// exactly once. Callers that take over (browsing, tap) reveal first,
    /// then set their own mode.
    private func revealIfEntering() {
        guard mode == .entering else {
            pendingPrepared = nil
            return
        }
        mode = .following
        let prepared = pendingPrepared
        pendingPrepared = nil
        prepared?()
    }

    /// Verify-and-correct passes that land the current row's centre on
    /// `anchorY`. One `scrollTo` is not enough on entry: the lazy stack
    /// only estimates unmounted row heights, lyrics may arrive or be
    /// replaced after entry, the entry transition keeps resizing the
    /// column, and the controls' overlay height lands late — each shifts
    /// the landing spot after the first jump. The state machine (re)starts
    /// these passes for each such trigger, and only in modes that own the
    /// position (`entering`/`following`, or `silent` hidden pre-centring).
    ///
    /// Standing down requires two consecutive centred checks with the
    /// same viewport/overlay geometry, at least 0.5s in, so a centred
    /// reading taken mid-transition or against a stale overlay height
    /// cannot end the settle early. A line change during the window does
    /// not kill the settle (that left fast first lines off-anchor): it
    /// retargets, and corrections wait out the line-change wave, so
    /// normal following is never cut. Browsing, a tap seek, leaving or a
    /// newer trigger supersede the passes via the generation guard.
    private func startAnchorSettle(
        proxy: ScrollViewProxy, height: CGFloat, silent: Bool = false,
        correctionDelay: TimeInterval = 0, extendGrace: Bool = true,
        animatedCorrection: Bool = false
    ) {
        anchorSettleGeneration &+= 1
        scrollGeometry.anchorSettleActive = true
        if extendGrace {
            scrollGeometry.anchorGraceUntil = Date().addingTimeInterval(6)
        }
        settleAnchor(
            generation: anchorSettleGeneration, target: cursor.activeIndex,
            proxy: proxy, height: height, silent: silent,
            delays: [0.05, 0.10, 0.15, 0.20, 0.30, 0.40, 0.60, 0.80],
            elapsed: 0, confirmedPasses: 0, stableHeight: nil, stableOverlay: nil,
            stableRevision: nil,
            correctionNotBefore: correctionDelay, extensionsRemaining: 2,
            animatedCorrection: animatedCorrection
        )
    }

    private func cancelAnchorSettle(clearGrace: Bool = false) {
        anchorSettleGeneration &+= 1
        scrollGeometry.anchorSettleActive = false
        scrollGeometry.returnTransactionActive = false
        scrollGeometry.pendingMergedEvent = false
        scrollGeometry.correctionInFlightUntil = .distantPast
        if clearGrace { scrollGeometry.anchorGraceUntil = .distantPast }
    }

    /// Settle stand-down: the transaction is complete, normal following
    /// owns the position again.
    private func finishAnchorSettle() {
        scrollGeometry.anchorSettleActive = false
        scrollGeometry.returnTransactionActive = false
        scrollGeometry.pendingMergedEvent = false
    }

    /// Correct an off-anchor landing by the measured error. Repeating the
    /// identical `scrollTo` is a no-op once the lazy stack believes its
    /// estimated destination is already reached — the row can sit rows
    /// short of the anchor for seconds. Shifting the anchor unit point by
    /// error/free forces a genuinely different destination each pass, so
    /// the passes converge on the measured centre instead.
    private func correctAnchor(
        index: Int, error: CGFloat, proxy: ScrollViewProxy, height: CGFloat,
        animated: Bool = false
    ) {
        guard lyrics.lines.indices.contains(index) else { return }
        let row = scrollGeometry.measured[index]?.height ?? 60
        let free = height + overscan - row
        guard free > 1 else { return }
        let base = scrollAnchor(for: index, height: height)
        let anchor = UnitPoint(x: 0.5, y: min(max(base.y - error / free, 0), 1))
        var transaction = Transaction(animation: nil)
        if animated && !reduceMotion {
            transaction.animation = .easeInOut(duration: 0.3)
        } else {
            transaction.disablesAnimations = true
        }
        withTransaction(transaction) {
            proxy.scrollTo(lyrics.lines[index].id, anchor: anchor)
        }
    }

    private func settleAnchor(
        generation: Int, target: Int?, proxy: ScrollViewProxy, height: CGFloat,
        silent: Bool, delays: [TimeInterval], elapsed: TimeInterval,
        confirmedPasses: Int, stableHeight: CGFloat?, stableOverlay: CGFloat?,
        stableRevision: Int?, correctionNotBefore: TimeInterval,
        extensionsRemaining: Int, animatedCorrection: Bool,
        correctionsIssued: Int = 0, deferralsRemaining: Int = 80
    ) {
        guard let delay = delays.first else {
            // Still unconfirmed (target row never measured, geometry kept
            // moving): keep verifying a while longer instead of giving up
            // off-anchor. A later trigger restarts this anyway.
            if extensionsRemaining > 0 {
                settleAnchor(
                    generation: generation, target: target, proxy: proxy,
                    height: height, silent: silent,
                    delays: [0.6, 1.0], elapsed: elapsed,
                    confirmedPasses: confirmedPasses, stableHeight: stableHeight,
                    stableOverlay: stableOverlay, stableRevision: stableRevision,
                    correctionNotBefore: correctionNotBefore,
                    extensionsRemaining: extensionsRemaining - 1,
                    animatedCorrection: animatedCorrection,
                    correctionsIssued: correctionsIssued,
                    deferralsRemaining: deferralsRemaining
                )
            } else if generation == anchorSettleGeneration {
                finishAnchorSettle()
                // Never confirmed centred; reveal anyway rather than hold
                // the entrance past its own fallback.
                revealIfEntering()
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard generation == anchorSettleGeneration else { return }
            let ownsPosition = silent
                ? mode == .hidden
                : (mode == .entering || mode == .following)
            guard ownsPosition, seekFeedback == nil else {
                finishAnchorSettle()
                return
            }
            // Only judge a truly still column: no wave/frozen decay, no
            // offset movement (however slow — every sample counts now)
            // for 120ms, and no correction scroll still in flight.
            // Judging mid-motion issued a correction one way, then the
            // next pass saw the overshoot and corrected back: the
            // frame-tracked up-down oscillation on entry (paused, no
            // touch) and on browsing return. Deferrals do not consume
            // the pass schedule; a wave always ends first.
            if movement != nil || !scrollGeometry.isStill {
                guard deferralsRemaining > 0 else {
                    finishAnchorSettle()
                    revealIfEntering()
                    return
                }
                settleAnchor(
                    generation: generation, target: target, proxy: proxy,
                    height: height, silent: silent,
                    delays: delays, elapsed: elapsed + delay,
                    confirmedPasses: 0, stableHeight: nil, stableOverlay: nil,
                    stableRevision: nil,
                    correctionNotBefore: correctionNotBefore,
                    extensionsRemaining: extensionsRemaining,
                    animatedCorrection: animatedCorrection,
                    correctionsIssued: correctionsIssued,
                    deferralsRemaining: deferralsRemaining - 1
                )
                return
            }
            let now = elapsed + delay
            var target = target
            var confirmedPasses = confirmedPasses
            var stableHeight = stableHeight
            var stableOverlay = stableOverlay
            var stableRevision = stableRevision
            var correctionNotBefore = correctionNotBefore
            var correctionsIssued = correctionsIssued
            var deferralsRemaining = deferralsRemaining
            if cursor.activeIndex != target {
                // Retarget only: during a transaction no new follow was
                // issued for this line, so the settle itself moves to it
                // (animated on browsing return). Outside a transaction a
                // wave may be running — but movement != nil deferred
                // above, so by here it has finished.
                target = cursor.activeIndex
                // Retarget starts a fresh motion to wait out; a wave
                // already waited through must not eat this budget or
                // the transaction ends mid-wave and oscillation returns.
                deferralsRemaining = 80
                confirmedPasses = 0
                stableHeight = nil
                stableOverlay = nil
                stableRevision = nil
            }
            // This still judgement applies any merged layout/seek/lyrics
            // event: live target, height and overlay are read below.
            scrollGeometry.pendingMergedEvent = false
            let liveHeight = currentViewportHeight > 0 ? currentViewportHeight : height
            let liveOverlay = bottomOverlayHeight
            let liveRevision = scrollGeometry.geometryRevision
            let checkIndex = target ?? 0
            // Mounted frame only. A stale measured frame of an unmounted
            // row (far return landing on estimated heights) produced
            // corrections in the wrong direction, then reverse
            // corrections once the row mounted.
            let anchorError = scrollGeometry.frames[checkIndex].flatMap { frame in
                scrollGeometry.offset.map {
                    frame.minY + frame.height / 2 + $0 - anchorY(height: liveHeight)
                }
            }
            // Dead zone after the first correction: chasing the last few
            // points is what oscillated (each correction overshot by a
            // similar amount). The next line change carries it exact.
            let tolerance: CGFloat = correctionsIssued > 0 ? 6 : 2
            let centred = anchorError.map { abs($0) <= tolerance } == true
            if centred {
                revealIfEntering()
                if stableHeight == liveHeight, stableOverlay == liveOverlay,
                   stableRevision == liveRevision {
                    confirmedPasses += 1
                } else {
                    confirmedPasses = 1
                    stableHeight = liveHeight
                    stableOverlay = liveOverlay
                    stableRevision = liveRevision
                }
                if confirmedPasses >= 2, now >= 0.5, now >= correctionNotBefore {
                    finishAnchorSettle()
                    return
                }
            } else {
                confirmedPasses = 0
                stableHeight = nil
                stableOverlay = nil
                stableRevision = nil
                if now >= correctionNotBefore, correctionsIssued < 3 {
                    // One correction at a time, then wait for it to land
                    // and the column to go still before judging again.
                    if let anchorError {
                        correctAnchor(index: checkIndex, error: anchorError,
                                      proxy: proxy, height: liveHeight,
                                      animated: animatedCorrection)
                    } else {
                        // Target not mounted yet: scroll it into the
                        // mounted set; never correct from stale geometry.
                        follow(target, proxy: proxy, height: liveHeight,
                               animated: animatedCorrection)
                    }
                    correctionsIssued += 1
                    deferralsRemaining = 80
                    let flight: TimeInterval = animatedCorrection && !reduceMotion ? 0.45 : 0.25
                    scrollGeometry.correctionInFlightUntil = Date().addingTimeInterval(flight)
                    correctionNotBefore = now + flight
                } else if correctionsIssued >= 3, now >= correctionNotBefore {
                    // Correction budget spent and still off-anchor:
                    // geometry is fighting us; stop rather than oscillate.
                    // The next trigger (line change, entry, layout)
                    // re-verifies from scratch.
                    finishAnchorSettle()
                    revealIfEntering()
                    return
                }
            }
            settleAnchor(
                generation: generation, target: target, proxy: proxy,
                height: liveHeight, silent: silent,
                delays: Array(delays.dropFirst()), elapsed: now,
                confirmedPasses: confirmedPasses, stableHeight: stableHeight,
                stableOverlay: stableOverlay, stableRevision: stableRevision,
                correctionNotBefore: correctionNotBefore,
                extensionsRemaining: extensionsRemaining,
                animatedCorrection: animatedCorrection,
                correctionsIssued: correctionsIssued,
                deferralsRemaining: deferralsRemaining
            )
        }
    }

    private func follow(
        _ index: Int?, proxy: ScrollViewProxy, height: CGFloat, animated: Bool,
        isManualSeek: Bool = false, isBrowsingReturn: Bool = false
    ) {
        // Final arbitration: browsing owns the position, whatever called.
        guard mode != .browsing else {
            activeIndex = index
            scrollGeometry.followedIndex = index
            return
        }
        scrollGeometry.followedIndex = index
        guard let index, lyrics.lines.indices.contains(index) else {
            activeIndex = nil
            movement = nil
            if !lyrics.lines.isEmpty {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = !animated
                withTransaction(transaction) {
                    proxy.scrollTo(lyrics.lines[0].id, anchor: scrollAnchor(for: 0, height: height))
                }
            }
            return
        }
        let previous = activeIndex
        let allowsMotion = animated && !reduceMotion
        let next = index + 1
        let remaining = !isManualSeek && lyrics.lines.indices.contains(next)
            ? cursor.timeUntilFocus(at: lyrics.lines[next].time) : nil
        let hasTime = remaining.map { $0 >= 0.12 } ?? true
        #if os(macOS)
        let nextMovement = allowsMotion && hasTime
            ? makeDesktopMovement(to: index, from: previous, height: height, remaining: remaining,
                                  forced: isManualSeek || isBrowsingReturn)
            : nil
        activeIndex = index
        movement = nextMovement
        if nextMovement != nil { return }
        var transaction = Transaction(animation: nil)
        if allowsMotion {
            transaction.animation = .easeInOut(duration: min(0.35, max(0.10, remaining ?? 0.35)))
        } else {
            transaction.disablesAnimations = true
        }
        #else
        let nextMovement = allowsMotion && hasTime
            ? makeMovement(to: index, from: previous, height: height, remaining: remaining,
                           forced: isManualSeek || isBrowsingReturn)
            : nil
        var transaction = Transaction(animation: nil)
        if let nextMovement {
            transaction.animation = nextMovement.animation
        } else if allowsMotion {
            // Even without mounted geometry, let the native scroll view
            // move continuously during playback and lyric taps.
            transaction.animation = .easeInOut(duration: min(0.35, max(0.10, remaining ?? 0.35)))
        } else {
            transaction.disablesAnimations = true
        }
        activeIndex = index
        if nextMovement != nil { scrollGeometry.movingOffset = scrollGeometry.offset }
        movement = nextMovement
        #endif
        scroll(proxy, to: index, height: height, transaction: transaction)
    }

    private var isDesktopAnimating: Bool {
        #if os(macOS)
        return movement != nil
        #else
        return false
        #endif
    }

    #if os(macOS)
    private func makeDesktopMovement(
        to index: Int, from previous: Int?, height: CGFloat, remaining: TimeInterval?, forced: Bool
    ) -> DesktopLyricScrollTransition? {
        guard height > 0, let offset = scrollGeometry.offset, let target = scrollGeometry.frames[index] else {
            return nil
        }
        let distance = target.minY + target.height / 2 + offset - anchorY(height: height)
        guard abs(distance) >= 1, abs(distance) < height * 0.75 else { return nil }
        return DesktopLyricScrollTransition(
            targetIndex: index, originIndex: previous, originOffset: offset, frames: scrollGeometry.frames,
            viewportHeight: height, timedWordGap: timedWordGap(from: previous, to: index, forced: forced),
            maximumDuration: remaining.map { $0 * 0.8 }, carrying: movement
        )
    }

    private func runDesktopMovement(proxy: ScrollViewProxy, height: CGFloat) async {
        guard var current = movement, current.startedAt == nil else { return }
        let index = current.targetIndex
        guard lyrics.lines.indices.contains(index) else { return }
        // Install the preparation phase before issuing the one-way scroll
        // request. The visual effect keeps each row at its current screen Y.
        await Task.yield()
        // Browsing/leave during preparation must not receive this scroll.
        guard !Task.isCancelled, movement?.id == current.id, mode == .following else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        scroll(proxy, to: index, height: height, transaction: transaction)
        do {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(8))
                guard movement?.id == current.id else { return }
                if let offset = scrollGeometry.offset, let frame = scrollGeometry.frames[index],
                   abs(frame.minY + frame.height / 2 + offset - anchorY(height: height)) <= 1 {
                    break
                }
            }
            guard let offset = scrollGeometry.offset else {
                withTransaction(transaction) { movement = nil }
                return
            }
            // If the lazy stack revised its estimated heights, settle at
            // the measured positions instead of dropping the prepared offset.
            current.start(at: .now, frames: scrollGeometry.frames, scrollOffset: offset, viewportHeight: height)
            withTransaction(transaction) { movement = current }
            try await Task.sleep(for: .seconds(current.duration + 0.05))
        } catch { return }
        guard !Task.isCancelled, movement?.id == current.id else { return }
        withTransaction(transaction) { movement = nil }
    }
    #else
    private func makeMovement(
        to index: Int, from previous: Int?, height: CGFloat, remaining: TimeInterval?, forced: Bool
    ) -> LyricScrollMovement? {
        guard height > 0, let offset = scrollGeometry.offset, let target = scrollGeometry.frames[index] else {
            return nil
        }
        let destination = anchorY(height: height) - target.height / 2 - target.minY
        let distance = offset - destination
        // Distant targets use the native animation without per-row lag.
        guard abs(distance) >= 1, abs(distance) < height * 0.75 else { return nil }

        let frames = scrollGeometry.frames
        let visible = frames.keys.filter { row in
            guard let frame = frames[row] else { return false }
            let carried = movement?.offset(for: row, scrollOffset: offset) ?? 0
            let currentY = frame.minY + offset + carried
            let targetY = frame.minY + destination
            return (currentY < height && currentY + frame.height > 0)
                || (targetY < height && targetY + frame.height > 0)
        }
        guard let first = visible.min(), let last = visible.max() else { return nil }
        let rows = frames.keys.filter { (first...last).contains($0) }
        // Cascade wave: the new current row moves first, neighbours follow
        // by distance from it, like Apple Music.
        let orderedRows = rows.sorted { abs($0 - index) < abs($1 - index) }
        let spring = timedWordGap(from: previous, to: index, forced: forced).map(LyricScrollSpring.timedWord)
            ?? .lineChange
        return LyricScrollMovement(
            origin: offset,
            destination: destination,
            rows: orderedRows,
            delayStep: 0.04,
            spring: spring,
            maximumDuration: remaining.map { $0 * 0.8 }
        ) { row in
            movement?.offset(for: row, scrollOffset: offset) ?? 0
        }
    }
    #endif

    private func timedWordGap(from previous: Int?, to index: Int, forced: Bool) -> TimeInterval? {
        guard !forced, let previous, let timeline = lyrics.timeline,
              timeline.indices.contains(previous), timeline.indices.contains(index),
              timeline[previous].timingKind == .precise, timeline[index].timingKind == .precise,
              lyrics.lines[previous].words?.isEmpty == false, lyrics.lines[index].words?.isEmpty == false,
              let duration = timeline[previous].duration, duration.isFinite, duration >= 0 else {
            return nil
        }
        let gap = timeline[index].time - (timeline[previous].time + duration)
        return gap.isFinite ? gap : nil
    }
}

private final class LyricScrollGeometry: ObservableObject {
    var measured: [Int: CGRect] = [:]
    var mounted: Set<Int> = []
    var frames: [Int: CGRect] { measured.filter { mounted.contains($0.key) } }
    /// The line the column last moved to, and the seek revision it has applied.
    /// Read back within one update, where `@State` may still hold the old value.
    var followedIndex: Int?
    var handledRevision: UInt?
    /// Anchor-settle bookkeeping, kept off `@State` so geometry callbacks
    /// read it live and toggling it does not re-render the column.
    var anchorSettleActive = false
    var anchorGraceUntil = Date.distantPast
    var offset: CGFloat?
    /// Last time the scroll offset actually moved (any delta >0.01pt);
    /// the settle only judges a still column (see `settleAnchor`).
    var lastOffsetChangeAt = Date.distantPast
    private var lastOffsetSampleAt: Date?
    /// Smoothed scroll velocity in pt/s, for the stillness judgement.
    var offsetVelocity: CGFloat = 0
    /// A settle correction scroll is in flight until this date; no new
    /// correction (and no layout-event scroll) may stack on it.
    var correctionInFlightUntil = Date.distantPast
    /// Entry / browsing-return transaction: from the initial follow until
    /// the settle stands down, line changes only retarget the settle and
    /// layout events only bookkeep — one owner of the position at a time.
    var returnTransactionActive = false
    /// A layout/seek/lyrics event arrived mid-transaction and is waiting
    /// for the settle's next still judgement to apply it (live geometry
    /// is read then, so nothing is lost by merging).
    var pendingMergedEvent = false
    /// Bumped whenever row geometry or the mounted set changes; the
    /// settle only stands down on geometrically stable passes.
    var geometryRevision = 0

    func recordOffset(_ newOffset: CGFloat?) {
        let now = Date()
        if let newOffset, let previous = offset, let sampledAt = lastOffsetSampleAt {
            let delta = newOffset - previous
            let dt = now.timeIntervalSince(sampledAt)
            if abs(delta) > 0.01 {
                lastOffsetChangeAt = now
                if dt > 0.001 {
                    let instant = delta / CGFloat(dt)
                    offsetVelocity = offsetVelocity * 0.5 + instant * 0.5
                }
            } else if dt > 0.05 {
                offsetVelocity = 0
            }
        }
        if newOffset != nil { lastOffsetSampleAt = now }
        offset = newOffset
    }

    /// Truly still: no offset movement for 120ms, velocity decayed, and
    /// no settle correction still animating.
    var isStill: Bool {
        // The timestamp is the primary gate (any slow-tail sample keeps
        // refreshing it); velocity only vetoes the first moments after a
        // fast movement stops reporting samples.
        let quietFor = Date().timeIntervalSince(lastOffsetChangeAt)
        return quietFor >= 0.12
            && (abs(offsetVelocity) < 5 || quietFor >= 0.25)
            && Date() >= correctionInFlightUntil
    }
    #if os(iOS)
    @Published var movingOffset: CGFloat?
    #endif
}

#if os(iOS)
private struct LyricScrollMovement {
    var id = UUID()
    var duration: TimeInterval
    /// Browsing takeover snapshot: row offsets at freeze time, decaying to
    /// zero over `duration` instead of snapping when the drag begins.
    private var frozenOffsets: [Int: CGFloat]?
    private var frozenAt: Date?
    var isFrozen: Bool { frozenOffsets != nil }

    func frozen(at scrollOffset: CGFloat?) -> LyricScrollMovement {
        var copy = self
        copy.id = UUID()
        copy.duration = 0.35
        copy.frozenOffsets = Dictionary(uniqueKeysWithValues: rows.keys.map {
            ($0, offset(for: $0, scrollOffset: scrollOffset))
        })
        copy.frozenAt = Date()
        return copy
    }
    private struct Row {
        let initialOffset: CGFloat
        let lag: CGFloat
    }

    func containsRow(_ index: Int) -> Bool {
        rows[index] != nil
    }

    /// Largest row displacement still applied at this scroll offset.
    func maximumResidualOffset(at scrollOffset: CGFloat?) -> CGFloat {
        rows.keys.map { abs(offset(for: $0, scrollOffset: scrollOffset)) }.max() ?? 0
    }

    private let origin: CGFloat
    private let destination: CGFloat
    private let rows: [Int: Row]
    let animation: Animation

    init(
        origin: CGFloat, destination: CGFloat, rows: [Int], delayStep: TimeInterval, spring: LyricScrollSpring,
        maximumDuration: TimeInterval?, initialOffset: (Int) -> CGFloat
    ) {
        self.origin = origin
        self.destination = destination
        self.rows = Dictionary(uniqueKeysWithValues: rows.enumerated().map { order, index in
            let delay = Double(max(order - 1, 0)) * delayStep
            return (index, Row(initialOffset: initialOffset(index), lag: min(delay / spring.duration, 0.8)))
        })
        let fullDuration = spring.duration + Double(max(rows.count - 2, 0)) * delayStep
        let duration = min(fullDuration, maximumDuration ?? fullDuration)
        self.duration = duration
        animation = spring.animation(duration: duration)
    }

    func offset(for index: Int, scrollOffset: CGFloat?) -> CGFloat {
        if let frozenOffsets, let frozenAt {
            guard let frozen = frozenOffsets[index] else { return 0 }
            let progress = min(max(Date().timeIntervalSince(frozenAt) / duration, 0), 1)
            // Ease-out cubic to exactly zero at the deadline.
            let remaining = 1 - progress
            return frozen * remaining * remaining * remaining
        }
        guard let row = rows[index], let scrollOffset else { return 0 }
        let distance = origin - destination
        let progress = min(max((origin - scrollOffset) / distance, 0), 1)
        guard progress > 0 else { return row.initialOffset }
        guard progress < 1 else { return 0 }
        // Remap native progress so trailing rows start slower and catch up.
        // The correction is zero at the destination, even when the platform
        // applies its own scroll curve or finishes early.
        let rowProgress = progress * progress / (progress + row.lag * (1 - progress))
        return distance * (progress - rowProgress) + row.initialOffset * (1 - rowProgress)
    }
}

/// MeloX's line-change and timed-word spring parameters, used by the native
/// scroll animation on both platforms.
private struct LyricScrollSpring {
    static let lineChange = Self(frequency: 10, dampingRatio: 0.82)

    private let attenuation: Double
    private let frequency: Double
    let duration: TimeInterval

    private init(frequency: Double, dampingRatio: Double) {
        self.frequency = frequency
        attenuation = frequency * dampingRatio
        let oscillation = frequency * sqrt(1 - dampingRatio * dampingRatio)
        let envelope = hypot(1, attenuation / oscillation)
        duration = log(envelope / 0.005) / attenuation
    }

    static func timedWord(gap: TimeInterval) -> Self {
        guard gap.isFinite else { return .lineChange }
        let progress = min(max((gap - 0.20) / 0.55, 0), 1)
        let period = 0.48 + progress * 0.27
        return Self(frequency: 2 * .pi / period, dampingRatio: 0.90 - progress * 0.12)
    }

    func animation(duration: TimeInterval) -> Animation {
        let speed = self.duration / duration
        let scaledFrequency = frequency * speed
        return .interpolatingSpring(
            mass: 1, stiffness: scaledFrequency * scaledFrequency, damping: 2 * attenuation * speed
        )
    }
}

private struct LyricScrollPosition: ViewModifier {
    let index: Int
    let movement: LyricScrollMovement?
    let geometry: LyricScrollGeometry

    func body(content: Content) -> some View {
        if let movement, movement.containsRow(index) {
            content.modifier(ActiveLyricScrollPosition(index: index, movement: movement, geometry: geometry))
        } else {
            content
        }
    }
}

private struct ActiveLyricScrollPosition: ViewModifier {
    let index: Int
    let movement: LyricScrollMovement
    @ObservedObject var geometry: LyricScrollGeometry

    func body(content: Content) -> some View {
        let offset = movement.offset(for: index, scrollOffset: geometry.movingOffset)
        content
            .offset(y: offset)
            .animation(nil, value: offset)
    }
}
#endif

private struct LyricSeekFeedback {
    let id = UUID()
    let index: Int
    let revision: UInt
}

#if os(iOS)
/// Bridges normalized scroll-offset tracking to iOS 16. Observing the
/// existing scroll view avoids an extra recognizer competing with lyric taps.
private struct LyricsInterfaceScrollObserver: UIViewRepresentable {
    let interface: NowPlayingLyricsInterface

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.interface = interface
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        if view.interface?.isVisible != interface.isVisible {
            view.tracker.begin(isInterfaceVisible: interface.isVisible)
        }
        view.interface = interface
        view.connect()
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.disconnect()
    }

    final class Probe: UIView {
        var interface: NowPlayingLyricsInterface?
        private var lastViewportSize = CGSize.zero
        var tracker = LyricsScrollInterfaceVisibilityTracker()
        private weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?
        private var lastOffset: CGFloat = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { disconnect() } else { connect() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            connect()
        }

        func connect() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    guard scrollView !== scroll else { return }
                    disconnect()
                    scrollView = scroll
                    lastOffset = normalizedOffset(scroll)
                    lastViewportSize = scroll.bounds.size
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(didPan(_:)))
                    observation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                        self?.didScroll(scroll)
                    }
                    return
                }
                ancestor = view.superview
            }
        }

        func disconnect() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(didPan(_:)))
            observation = nil
            scrollView = nil
            tracker.end()
        }

        private func normalizedOffset(_ scroll: UIScrollView) -> CGFloat {
            let insets = scroll.adjustedContentInset
            let maximum = max(scroll.contentSize.height + insets.top + insets.bottom - scroll.bounds.height, 0)
            return min(max(scroll.contentOffset.y + insets.top, 0), maximum)
        }

        @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began, let scrollView {
                lastOffset = normalizedOffset(scrollView)
                tracker.begin(isInterfaceVisible: interface?.isVisible ?? true)
            } else if gesture.state == .cancelled || gesture.state == .failed {
                tracker.end()
            }
        }

        private func didScroll(_ scroll: UIScrollView) {
            let offset = normalizedOffset(scroll)
            guard lastViewportSize == scroll.bounds.size else {
                lastViewportSize = scroll.bounds.size
                lastOffset = offset
                return
            }
            let delta = offset - lastOffset
            lastOffset = offset
            // Retain manual browsing through inertia. Automatic
            // following and edge rubber-banding cannot hide or reveal controls.
            guard scroll.isDragging || scroll.isDecelerating else {
                tracker.end()
                return
            }
            if let visible = tracker.update(offsetDelta: delta, hideThreshold: 200) {
                interface?.onVisibilityChange(visible)
            }
        }
    }
}
#endif

/// Each blurred row is its own offscreen pass. While the player zooms in or
/// out, or the system scales the window for the app switcher, every one of
/// them is re-rendered each frame in the compositor; the transition stutters
/// even with an idle main thread. Rows render sharp until the motion settles.
@MainActor
final class LyricBlurGate: ObservableObject {
    static let shared = LyricBlurGate()
    @Published private(set) var suppressed = false
    /// True while an interactive dismissal drag (or its settle) is held:
    /// lyric blur, the fluid background and the motion cover all rest, so
    /// the compositor only transforms layers. The lyric clock keeps running.
    @Published private(set) var held = false

    private var transitioning = false
    private var transitionDeadline: ContinuousClock.Instant?
    private var inactive = false
    private var settle: Task<Void, Never>?
    private var holds: Set<String> = []
    private var holdDeadlines: [String: ContinuousClock.Instant] = [:]
    private var releaseTasks: [String: Task<Void, Never>] = [:]
    private var watchdog: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    private init() {
        PlayerService.shared.$showNowPlaying
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.beginTransition() }
            .store(in: &subscriptions)
        // Blur yields as soon as the app resigns (the switcher scales the window
        // then), even though the karaoke wipe keeps running until background.
        MainWindowVisibility.shared.$isActive
            .removeDuplicates()
            .sink { [weak self] active in
                self?.inactive = !active
                self?.refresh()
            }
            .store(in: &subscriptions)
    }

    func beginArtworkTransition(duration: TimeInterval = 0.45) {
        // Hold only: `held` already suppresses blur, and also rests the
        // fluid background and motion cover while the artwork scales —
        // the compositor then transforms layers over no live GPU streams.
        // A separate transitioning timer for the same travel was redundant
        // and could cut an overlapping presentation transition short.
        hold("artwork-transition")
        release("artwork-transition", after: duration)
    }

    private func beginTransition(duration: TimeInterval = 0.70) {
        // Overlapping transitions extend the deadline monotonically; an
        // earlier, shorter transition must never clear a later one's
        // suppression mid-flight.
        let deadline = ContinuousClock.now + .seconds(duration)
        if let existing = transitionDeadline, existing > deadline {
            // Already covered past this transition's end.
        } else {
            transitionDeadline = deadline
        }
        transitioning = true
        refresh()
        settle?.cancel()
        settle = Task { [weak self] in
            while let self, let deadline = self.transitionDeadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining <= .zero { break }
                do { try await Task.sleep(for: remaining) } catch { return }
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.transitionDeadline = nil
            self.transitioning = false
            self.refresh()
        }
    }

    /// Hold load-shedding for one source (coordinator probe, transform
    /// polling, legacy pan, artwork travel). Sources are independent: the
    /// gate lifts only when every source has released. Each hold carries
    /// its own watchdog deadline, refreshed by re-holding.
    func hold(_ source: String) {
        releaseTasks[source]?.cancel()
        releaseTasks[source] = nil
        holdDeadlines[source] = ContinuousClock.now + .seconds(6)
        if holds.insert(source).inserted {
            RunLog.info(.performance, "[下滑降载] hold \(source) 活跃源 \(holds.sorted().joined(separator: ","))")
        }
        armWatchdog()
        refresh()
    }

    /// Release one source after a delay, so the settle animation lands
    /// before blur/background work resumes (cancel ~0.5s, commit ~0.15s).
    func release(_ source: String, after delay: TimeInterval = 0.5) {
        guard holds.contains(source) else { return }
        releaseTasks[source]?.cancel()
        releaseTasks[source] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.releaseTasks[source] = nil
            self.holds.remove(source)
            self.holdDeadlines[source] = nil
            RunLog.info(.performance, "[下滑降载] release \(source) 活跃源 \(self.holds.sorted().joined(separator: ","))")
            self.armWatchdog()
            self.refresh()
        }
    }

    /// A stuck probe must never freeze the page for good. Polling refreshes
    /// its hold every frame while the surface is displaced, so a genuine
    /// long drag keeps extending its own deadline; only a dead source
    /// times out, and expiring one source never clears another's hold.
    private func armWatchdog() {
        watchdog?.cancel()
        guard let earliest = holdDeadlines.values.min() else {
            watchdog = nil
            return
        }
        watchdog = Task { [weak self] in
            let remaining = ContinuousClock.now.duration(to: earliest)
            if remaining > .zero {
                do { try await Task.sleep(for: remaining) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            let now = ContinuousClock.now
            let expired = self.holdDeadlines.filter { $0.value <= now }.map(\.key)
            if !expired.isEmpty {
                RunLog.warning(.performance, "[下滑降载] 超时兜底释放 \(expired.sorted().joined(separator: ","))")
                for source in expired {
                    self.holds.remove(source)
                    self.holdDeadlines[source] = nil
                    self.releaseTasks[source]?.cancel()
                    self.releaseTasks[source] = nil
                }
                self.refresh()
            }
            self.armWatchdog()
        }
    }

    private func refresh() {
        let nextHeld = !holds.isEmpty
        if nextHeld != held { held = nextHeld }
        let next = transitioning || inactive || nextHeld
        if next != suppressed { suppressed = next }
    }
}

private struct AppleMusicLyricRow: View, Equatable {
    let line: LyricLine
    let isActive: Bool
    let distance: Int
    let isBrowsing: Bool
    let isSeekTarget: Bool
    let fontSize: CGFloat
    let viewportHeight: CGFloat
    let seek: () -> Void

    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var blurGate = LyricBlurGate.shared

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.isActive == rhs.isActive
            && lhs.visualDistance == rhs.visualDistance && lhs.isBrowsing == rhs.isBrowsing
            && lhs.isSeekTarget == rhs.isSeekTarget && lhs.fontSize == rhs.fontSize
            && lhs.viewportHeight == rhs.viewportHeight
    }

    // Both blur and opacity have reached their limits by six rows away.
    private nonisolated var visualDistance: Int { min(max(distance, -6), 6) }

    private var opacity: Double {
        if isActive || isSeekTarget { return 1 }
        if isBrowsing || contrast == .increased { return 0.72 }
        return distance < 0 ? 0.30 : max(0.30, 0.58 - Double(abs(distance)) * 0.055)
    }

    private var blur: CGFloat {
        guard !isActive, !isSeekTarget, !isBrowsing, contrast != .increased,
              !blurGate.suppressed else { return 0 }
        return min(3.5, CGFloat(abs(distance)) * 0.65)
    }

    private var glows: Bool {
        isActive && !(settings.verbatimLyrics && line.words?.isEmpty == false)
    }

    private var annotationFont: Font {
        let showsRomanization = settings.lyricsAnnotation == .romaji && line.romaji != nil
        #if os(iOS)
        let size = UIFont.preferredFont(forTextStyle: showsRomanization ? .callout : .title3).pointSize
        #else
        // Match iOS Callout and Title 3 at the default text size.
        let size: CGFloat = showsRomanization ? 16 : 20
        #endif
        return .system(size: size, weight: .bold)
    }

    private var annotationColor: Color {
        .white.opacity(isActive ? 0.76 : 0.25)
    }

    @ViewBuilder
    private var romanization: some View {
        if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
            Text(romaji)
                .font(annotationFont)
                .foregroundStyle(annotationColor)
                .padding(.bottom, 5)
        }
    }

    private var isTrailing: Bool { line.isTrailingAligned }
    private var horizontalAlignment: HorizontalAlignment { isTrailing ? .trailing : .leading }
    private var frameAlignment: Alignment { isTrailing ? .trailing : .leading }
    private var textAlignment: TextAlignment { isTrailing ? .trailing : .leading }
    private var nsTextAlignment: NSTextAlignment { isTrailing ? .right : .left }
    private var scaleAnchor: UnitPoint { isTrailing ? .trailing : .leading }

    /// TTML background vocals: the same karaoke renderer at a smaller size,
    /// dimmer than the lead so the two parts read apart.
    @ViewBuilder
    private var backgroundVocal: some View {
        if let background = line.background {
            VStack(alignment: horizontalAlignment, spacing: 0) {
                LyricMainText(
                    line: background.line(id: line.id, time: line.time, agent: line.agent), isActive: isActive,
                    size: fontSize * 0.62, weight: .semibold,
                    verbatim: settings.verbatimLyrics, alignment: nsTextAlignment, inactiveOpacity: 1
                )
                .opacity(0.78)
                if settings.showLyricsTranslation, let translation = background.translation {
                    Text(translation)
                        .font(annotationFont)
                        .padding(.top, 4)
                        .foregroundStyle(annotationColor)
                }
            }
            .padding(.top, 8)
        }
    }

    var body: some View {
        Button(action: seek) {
            VStack(alignment: horizontalAlignment, spacing: 0) {
                romanization
                // Keep the typesetting constant and animate a transform instead
                // of changing the font size: wrapping stays stable on line changes.
                LyricMainText(
                    line: line, isActive: isActive, size: fontSize, weight: .bold,
                    verbatim: settings.verbatimLyrics, alignment: nsTextAlignment, inactiveOpacity: 1
                )
                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(annotationFont)
                        .padding(.top, 7)
                        .padding(.bottom, 4)
                        .foregroundStyle(annotationColor)
                }
                backgroundVocal
            }
            .foregroundStyle(.white)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .opacity(opacity)
            .scaleEffect(isActive || isBrowsing || isSeekTarget ? 1 : 0.98, anchor: scaleAnchor)
            // A transparent shadow still costs an offscreen pass per visible row.
            // Karaoke glyphs carry their own glow; blurring the whole row again
            // on every wipe frame drops frames.
            .shadow(color: .white.opacity(glows ? 0.14 : 0), radius: glows ? 12 : 0)
            // Style changes are immediate, with no per-distance delay: the
            // cascade lives in the row offsets alone (as in the original
            // implementation). Delaying opacity/blur/scale by distance made
            // the old line linger as a pale ghost next to the new one, and
            // re-armed those delays when browsing ended, so the return
            // showed two differently-styled copies of the transition.
            .animation(reduceMotion ? nil : .interpolatingSpring(mass: 1, stiffness: 100, damping: 18),
                       value: opacity)
            .animation(reduceMotion ? nil : .interpolatingSpring(mass: 1, stiffness: 100, damping: 16),
                       value: isActive)
            .blur(radius: blur)
            // Drop blur instantly when a transition starts; ease it back afterwards.
            .animation(reduceMotion || blurGate.suppressed ? nil : .timingCurve(0.33, 0, 0.2, 0.1, duration: 0.12),
                       value: blur)
            .contentShape(Rectangle())
        }
        .buttonStyle(LyricPressButtonStyle(isSeekTarget: isSeekTarget))
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityHint("跳转到这句歌词")
        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: isBrowsing)
    }
}

/// Button's native pressed state yields to scroll gestures and supports
/// keyboard/VoiceOver activation without a competing drag recognizer.
private struct LyricPressButtonStyle: ButtonStyle {
    let isSeekTarget: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed || isSeekTarget ? 0.12 : 0))
                    // Flush columns have no horizontal gutter: expanding the
                    // background there cuts its rounded corners off at the viewport.
                    .padding(.horizontal, flushPanelEdges ? 0 : -8)
                    .padding(.vertical, -8)
                    .allowsHitTesting(false)
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: configuration.isPressed ? 0.10 : 0.38),
                       value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: isSeekTarget)
    }
}


