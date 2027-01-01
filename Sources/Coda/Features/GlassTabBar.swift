import QuartzCore
import SwiftUI

enum IOSTab: Hashable {
    case home, explore, library, search
}

extension IOSTab {
    /// Bottom navigation order shared by iPhone and compact windows.
    static let barItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "探索", icon: "safari"),
        .init(tab: .search, title: "搜索", icon: "magnifyingglass"),
        .init(tab: .library, title: "音乐库", icon: NavigationSymbol.library),
    ]
}

private struct CompactWindowLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var compactWindowLayout: Bool {
        get { self[CompactWindowLayoutKey.self] }
        set { self[CompactWindowLayoutKey.self] = newValue }
    }
}

/// The phone presentation is shared by iPhone and every compact app window.
struct PhonePageLayout: DynamicProperty {
    var contentInset: CGFloat { isEnabled ? Theme.Spacing.phonePage : Theme.Layout.contentInset }
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    var isEnabled: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone || compactWindowLayout
        #else
        compactWindowLayout
        #endif
    }
}

enum WindowLayout {
    static let compactWidth: CGFloat = 760
    /// Hysteresis band around `compactWidth` to prevent rapid layout flipping during window drag.
    static let compactHysteresis: CGFloat = 16
    /// Width at which the center player capsule expands to full desktop/iPad controls.
    static let expandedChromeWidth: CGFloat = 1080
    /// Maximum width of the floating three-segment landscape bar on very wide screens.
    static let landscapeBarMaxWidth: CGFloat = 1360
    #if os(macOS)
    // Playback needs more room for two columns than browsing with a sidebar.
    static let singleColumnPlayerWidth: CGFloat = 1180
    #endif
    static let minimumWidth: CGFloat = 360

    static func resolveCompact(width: CGFloat, current: Bool) -> Bool {
        guard width > 0 else { return current }
        if current {
            return width < compactWidth + compactHysteresis
        } else {
            return width < compactWidth - compactHysteresis
        }
    }
}


/// The navigation capsule stays fully expanded; every tab, search included,
/// is a regular item in it.
struct GlassTabBar: View {
    struct Item: Identifiable {
        let tab: IOSTab
        let title: LocalizedStringKey
        let icon: String
        var id: IOSTab { tab }
    }

    let items: [Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Finger x (in content space) while actively dragging the pill; nil at rest.
    @State private var dragX: CGFloat?
    @State private var isDragging = false
    /// Pill edges in content space, seeded on appear and driven by
    /// separate springs on selection change so the capsule stretches
    /// in the direction of travel instead of translating rigidly.
    /// Nil until first layout; the rest frame shows meanwhile.
    @State private var pillLeadingX: CGFloat?
    @State private var pillTrailingX: CGFloat?

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 56
    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.82)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = max(geo.size.width, 1) / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX
            // While dragging the pill tracks the finger rigidly; at
            // rest its edges ride their own springs (drivePillEdges).
            let leadingX = isDragging ? pillX - cellW / 2 : (pillLeadingX ?? restX - cellW / 2)
            let trailingX = isDragging ? pillX + cellW / 2 : (pillTrailingX ?? restX + cellW / 2)

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: max(trailingX - leadingX, 0), height: contentHeight)
                    .position(x: (leadingX + trailingX) / 2, y: geo.size.height / 2)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection == item.tab {
                            onReselect(item.tab)
                        } else {
                            // A real tap that switches; re-taps above and
                            // programmatic selection changes stay silent,
                            // as does dragging the pill across tabs.
                            Haptics.fire(.tabSwitch)
                            selection = item.tab
                        }
                    } label: {
                        itemLabel(item)
                            .animation(isDragging ? nil : settle, value: selection == item.tab)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == item.tab ? .isSelected : [])
                    .frame(width: cellW, height: contentHeight)
                    .position(x: cellW * (CGFloat(index) + 0.5), y: contentHeight / 2)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dragGesture(cellW: cellW, count: count))
            .onAppear {
                if pillLeadingX == nil {
                    pillLeadingX = restX - cellW / 2
                    pillTrailingX = restX + cellW / 2
                }
            }
            .onChange(of: selection) { newSelection in
                // Dragging switches selection live under the finger;
                // the edges settle once, on release. Index comes from
                // the delivered value, never a captured body local.
                guard !isDragging else { return }
                let index = items.firstIndex { $0.tab == newSelection } ?? 0
                drivePillEdges(toIndex: index, cellW: cellW)
            }
            .onChange(of: geo.size.width) { newWidth in
                // Rotation/resize: edge coordinates are in the old
                // width's space, snap to the rest frame.
                guard !isDragging else { return }
                let newCellW = max(newWidth, 1) / CGFloat(count)
                let index = items.firstIndex { $0.tab == selection } ?? 0
                pillLeadingX = newCellW * CGFloat(index)
                pillTrailingX = newCellW * CGFloat(index + 1)
            }
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .blocksTouchPassThrough(in: Capsule())
        .modifier(LegacyTabSurface())
    }

    private func itemLabel(_ item: GlassTabBar.Item) -> some View {
        TabBarItemLabel(title: Text(item.title), icon: item.icon, isSelected: selection == item.tab)
    }

    private var selectionPill: some View { TabSelectionPill() }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func dragGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                // Wait for a clear horizontal intent before "lifting" the pill,
                // so a plain tap slides rather than teleporting to the finger.
                guard abs(value.translation.width) > abs(value.translation.height), !items.isEmpty else { return }
                if !isDragging && abs(value.translation.width) < 8 { return }
                isDragging = true
                dragX = value.location.x
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if tab != selection { selection = tab }   // live switch, pill tracks finger
            }
            .onEnded { value in
                guard isDragging, !items.isEmpty else { return }
                let targetIndex = index(for: value.location.x, cellW: cellW, count: count)
                let tab = items[targetIndex].tab
                if selection != tab { selection = tab }
                // Seed the edges at the finger frame, then let the
                // edge springs settle them into the target cell.
                let centerX = min(max(value.location.x, cellW / 2),
                                  cellW * CGFloat(count) - cellW / 2)
                pillLeadingX = centerX - cellW / 2
                pillTrailingX = centerX + cellW / 2
                dragX = nil
                isDragging = false
                drivePillEdges(toIndex: targetIndex, cellW: cellW)
            }
    }

    /// Settle the pill into a cell with the front edge on a quicker
    /// spring than the back edge, so the capsule stretches along the
    /// travel and relaxes to cell width on arrival (beta3's liquid
    /// deformation). Damping matches the verified settle spring
    /// (0.35 response, 0.82); the 0.32/0.38 split around it is an
    /// estimate, not reverse-engineered. Reduce Motion keeps the
    /// beta3 easeOut 0.15 on both edges (rigid slide).
    private func drivePillEdges(toIndex: Int, cellW: CGFloat) {
        let targetLeading = cellW * CGFloat(toIndex)
        let targetTrailing = targetLeading + cellW
        guard let leading = pillLeadingX, let trailing = pillTrailingX else {
            pillLeadingX = targetLeading
            pillTrailingX = targetTrailing
            return
        }
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.15)) {
                pillLeadingX = targetLeading
                pillTrailingX = targetTrailing
            }
            return
        }
        let forward = (targetLeading + targetTrailing) >= (leading + trailing)
        withAnimation(.spring(response: forward ? 0.38 : 0.32, dampingFraction: 0.82)) {
            pillLeadingX = targetLeading
        }
        withAnimation(.spring(response: forward ? 0.32 : 0.38, dampingFraction: 0.82)) {
            pillTrailingX = targetTrailing
        }
    }
}

/// One tab bar item: icon over title, tinted when selected.
struct TabBarItemLabel: View {
    struct Metrics {
        var iconSize: CGFloat = 23
        var libraryIconSize: CGFloat = 26
        var titleSize: CGFloat = 10
        var spacing: CGFloat = 3

        static let regular = Metrics()
    }

    /// Nil shows the icon alone; give the item an accessibility label then.
    let title: Text?
    let icon: String
    let isSelected: Bool
    var metrics: Metrics = .regular

    var body: some View {
        VStack(spacing: metrics.spacing) {
            Group {
                if icon == NavigationSymbol.library {
                    LibraryStackIcon().frame(width: metrics.libraryIconSize, height: metrics.libraryIconSize)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: metrics.iconSize, weight: .semibold))
                        .symbolVariant(.fill)
                }
            }
            if let title {
                title
                    .font(.system(size: metrics.titleSize, weight: .semibold))
                    .lineLimit(1)
            }
        }
        // Direct Color, not AnyShapeStyle: the type-erased switch is
        // discrete, so the tint snapped instead of cross-fading on
        // the settle spring.
        .foregroundStyle(isSelected ? Theme.accent : Color.primary.opacity(0.8))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

/// The sliding indicator — a bar-height capsule with Telegram's faint tint.
struct TabSelectionPill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule()
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.10)
                  : Color.black.opacity(0.075))
    }
}

/// Shared floating glass material for the tab capsule.
struct LegacyTabSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FloatingGlassSurface(shape: Capsule(), interactive: true))
    }
}

/// Renders mini-player content inside either a system-owned tab accessory or
/// the material-backed compatibility overlay used before iOS 26.
///
/// Do not add a background for `bottomAccessory` or `inlineAccessory`: the
/// tab view owns their Liquid Glass surface and adding another material creates
/// a visibly nested card.
struct IOSMiniPlayerBar: View {
    enum Presentation {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay
        case compactOverlay

        var isInline: Bool { self == .inlineAccessory || self == .compactOverlay }
        var drawsBackground: Bool { self == .legacyOverlay || self == .compactOverlay }
    }

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.surfaceLyricsCursor
    let presentation: Presentation
    /// Marks the bar as the Now Playing zoom source (bars that draw their own glass).
    var transitionNamespace: Namespace.ID? = nil
    /// Type and control color; nil follows the surrounding color scheme.
    var ink: Color? = nil

    var body: some View {
        playerBarSurface
            .simultaneousGesture(verticalExpandGesture)
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            // The zoom source wraps the glass, so the surface travels with the content. Keep
            // this out of a GlassEffectContainer: that lifts the glass into the container's
            // own views, and the zoom then flies a bare bar on an opaque white backing.
            content
                .blocksTouchPassThrough(in: Capsule())
                .modifier(FloatingGlassSurface(shape: Capsule(), interactive: true, isZoomSource: transitionNamespace != nil))
                .modifier(MiniPlayerZoomSource(namespace: transitionNamespace))
        } else {
            content
        }
    }

    // Cover, type, control sizes and spacing: expanded keeps MeloX's iOS bar;
    // collapsed inline (`⭕️播放栏⭕️`) mirrors Apple Music's full-height inline pill.
    private var content: some View {
        HStack(spacing: presentation.isInline ? 8 : 6) {
            MiniPlayerSwipeCarousel(
                current: currentTrackSnapshot,
                previous: presentation.isInline ? previousTrackSnapshot : nil,
                next: presentation.isInline ? nextPrediction.snapshot : nil,
                nextNeedsTrigger: presentation.isInline && nextPrediction.needsTrigger,
                isInline: presentation.isInline,
                hasCurrentTrack: player.hasCurrentTrack,
                artworkSize: artworkSize,
                accessibilityLabel: nowPlayingAccessibilityLabel,
                onTap: showNowPlaying,
                onNext: player.next,
                onPrevious: player.previous,
                onSwipeUp: showNowPlaying
            )

            if !presentation.isInline {
                PlayerTransportButton(icon: "backward.fill", label: "上一首", size: controlIconSize,
                                      width: controlSize, tint: ink ?? PlayerControlAppearance.barTint, height: controlSize, disabled: player.isFMMode,
                                      action: player.previous)
                    .transition(.identity)
            }

            PlayerPlayPauseButton(isPlaying: player.isPlaying, isLoading: player.showsPlaybackLoading,
                                  size: controlIconSize, width: controlSize, tint: ink ?? PlayerControlAppearance.barTint,
                                  height: controlSize, action: player.togglePlayPause)

            if !presentation.isInline {
                PlayerTransportButton(icon: "forward.fill", label: "下一首", size: controlIconSize,
                                      width: controlSize, tint: ink ?? PlayerControlAppearance.barTint, height: controlSize, action: player.next)
                    .transition(presentation.drawsBackground ? .identity : .opacity)
            }
        }
        .padding(.leading, presentation.isInline ? 15 : 16)
        .padding(.trailing, presentation.isInline ? 10 : 20)
        .padding(.vertical, presentation.isInline ? 5 : 6)
        .frame(maxWidth: .infinity, maxHeight: presentation.drawsBackground ? .infinity : nil)
        .animation(nil, value: presentation.isInline)
    }

    private var currentTrackSnapshot: MiniPlayerTrackSnapshot {
        let lyric = player.currentLyricLineText
        return MiniPlayerTrackSnapshot(
            id: player.currentTrack?.id ?? 0,
            name: player.currentTrack?.name ?? String(localized: "未在播放"),
            artistNames: player.currentTrack?.artistNames ?? "Coda",
            picUrl: player.currentTrack?.album.picUrl,
            lyricText: lyric,
            showsNameInSubtitle: MiniPlayerSubtitleLatch.showsName(
                trackID: player.currentTrack?.id ?? 0, hasLyric: lyric != nil)
        )
    }

    private var previousTrackSnapshot: MiniPlayerTrackSnapshot? {
        guard let idx = PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count,
            currentIndex: player.currentIndex,
            isFM: player.isFMMode,
            repeatMode: player.repeatMode
        ), player.activeQueue.indices.contains(idx) else { return nil }
        return MiniPlayerTrackSnapshot(track: player.activeQueue[idx])
    }

    /// What a left swipe on the capsule will do, predicted by the same
    /// `PlaybackAdvancePlan` the player itself follows, so the preview can
    /// never disagree with the actual advance: FM outranks the queue,
    /// offline picks the first stored song (unknowable synchronously), and
    /// a Qishui tail loads more instead of wrapping. Steps whose track is
    /// not known yet carry no preview slot; the swipe still triggers
    /// `player.next` and the carousel reconciles when the track lands.
    private enum NextPrediction {
        case track(MiniPlayerTrackSnapshot)
        case triggerOnly
        case none

        var snapshot: MiniPlayerTrackSnapshot? {
            if case .track(let snapshot) = self { return snapshot }
            return nil
        }
        var needsTrigger: Bool {
            if case .triggerOnly = self { return true }
            return false
        }
    }

    private var nextPrediction: NextPrediction {
        let network = DownloadManager.shared.network
        let offline = network.isKnown && !network.connected
        let offlineHasCandidates = offline && !PlaybackQueuePlan.next(
            queue: player.activeQueue, currentIndex: player.currentIndex,
            inserted: player.playNextList, fm: player.fmUpcoming,
            isFM: player.isFMMode,
            repeatAll: player.repeatMode == .all && player.source.qishuiFeed == nil,
            limit: 1).isEmpty
        // `isLoadingQishuiFeed` only splits load-more from wait-for-batch;
        // both are trigger-only here, so it need not be exact.
        let step = PlaybackAdvancePlan.next(
            queueCount: player.activeQueue.count, currentIndex: player.currentIndex,
            hasPlayNext: !player.playNextList.isEmpty, isFM: player.isFMMode,
            offlineHasCandidates: offlineHasCandidates,
            repeatMode: player.repeatMode, qishuiFeed: player.source.qishuiFeed,
            isLoadingQishuiFeed: false)
        switch step {
        case .offline, .loadMoreQishui, .waitForQishui:
            return .triggerOnly
        case .personalFM:
            return player.fmUpcoming.first.map { .track(MiniPlayerTrackSnapshot(track: $0)) } ?? .triggerOnly
        case .playNext:
            return player.playNextList.first.map { .track(MiniPlayerTrackSnapshot(track: $0)) } ?? .none
        case .queue(let index):
            guard player.activeQueue.indices.contains(index) else { return .none }
            return .track(MiniPlayerTrackSnapshot(track: player.activeQueue[index]))
        case .endOfQueue, .idle:
            return .none
        }
    }

    private var artworkSize: CGFloat {
        presentation.isInline ? 30 : 32
    }

    private var controlSize: CGFloat { presentation.isInline ? 34 : 32 }
    private var controlIconSize: CGFloat { presentation.isInline ? 18 : 17 }

    private var nowPlayingAccessibilityLabel: String {
        let title = player.currentTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.currentTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    private var verticalExpandGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onEnded { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                #if os(iOS)
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                #else
                guard value.translation.height < -24 || value.predictedEndTranslation.height < -60 else { return }
                #endif
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        // The bar stays visible while idle; there is no player page to open yet.
        guard player.hasCurrentTrack else { return }
        #if os(iOS)
        player.showNowPlaying = true
        #else
        withAnimation(AppAnimation.smooth) { player.showNowPlaying = true }
        #endif
    }
}

private struct MiniPlayerTrackSnapshot: Equatable {
    let id: Int
    let name: String
    let artistNames: String
    let picUrl: String?
    /// Current lyric line; only the playing track's snapshot carries one.
    let lyricText: String?
    /// Subtitle carries "name - artist" (latched once the track has shown
    /// a lyric) instead of the artist alone.
    let showsNameInSubtitle: Bool

    init(id: Int, name: String, artistNames: String, picUrl: String?, lyricText: String? = nil,
         showsNameInSubtitle: Bool = false) {
        self.id = id
        self.name = name
        self.artistNames = artistNames
        self.picUrl = picUrl
        self.lyricText = lyricText
        self.showsNameInSubtitle = showsNameInSubtitle
    }

    init(track: Track) {
        self.id = track.id
        self.name = track.name
        self.artistNames = track.artistNames
        self.picUrl = track.album.picUrl
        self.lyricText = nil
        self.showsNameInSubtitle = false
    }
}

/// The subtitle latch, shared by both mini-player forms: once the current
/// track has shown a lyric, its subtitle stays "name - artist" through
/// empty/interlude lines instead of flipping back to artist-only (which
/// also restarted the subtitle marquee). It lives above the forms — in
/// snapshot construction — because switching presentation can rebuild the
/// bar, and a per-form `@State` latch would reset mid-track. Only ever
/// touched from view updates on the main actor; resolving is idempotent
/// for a given current track, so several mounted bars agree.
@MainActor
private enum MiniPlayerSubtitleLatch {
    private static var latchedTrackID: Int?
    private static var lastCurrentTrackID: Int?

    static func showsName(trackID: Int, hasLyric: Bool) -> Bool {
        if trackID != lastCurrentTrackID {
            lastCurrentTrackID = trackID
            latchedTrackID = hasLyric ? trackID : nil
        } else if hasLyric {
            latchedTrackID = trackID
        }
        return latchedTrackID == trackID
    }
}

/// Isolated swipe carousel. On iOS inline mode, uses a native UIKit
/// `UIPanGestureRecognizer` + `CGAffineTransform` carousel so dragging runs at
/// locked 120Hz with zero SwiftUI or Liquid Glass re-evaluations per frame.
private struct MiniPlayerSwipeCarousel: View {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    /// Next exists but has no preview track yet (FM refill, Qishui tail,
    /// offline pick): a left swipe triggers the advance without a slot.
    let nextNeedsTrigger: Bool
    let isInline: Bool
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    let accessibilityLabel: String
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        #if os(iOS)
        if isInline {
            IOSInlineMiniPlayerCarousel(
                current: current,
                previous: previous,
                next: next,
                nextNeedsTrigger: nextNeedsTrigger,
                reduceMotion: reduceMotion,
                hasCurrentTrack: hasCurrentTrack,
                artworkSize: artworkSize,
                onTap: onTap,
                onNext: onNext,
                onPrevious: onPrevious,
                onSwipeUp: onSwipeUp
            )
            .frame(maxWidth: .infinity)
            .frame(height: max(artworkSize, 34))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("点按打开正在播放，左右滑动切歌")
            .accessibilityAddTraits(.isButton)
        } else {
            expandedSummaryButton
        }
        #else
        expandedSummaryButton
        #endif
    }

    private var expandedSummaryButton: some View {
        Button(action: onTap) {
            MiniPlayerCurrentRow(track: current, artworkSize: artworkSize)
                .equatable()
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .clipped()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("打开正在播放")
    }
}

#if os(iOS)
private struct IOSInlineMiniPlayerCarousel: UIViewRepresentable {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let nextNeedsTrigger: Bool
    let reduceMotion: Bool
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    func makeUIView(context: Context) -> CarouselView {
        CarouselView()
    }

    func updateUIView(_ view: CarouselView, context: Context) {
        view.onTap = onTap
        view.onNext = onNext
        view.onPrevious = onPrevious
        view.onSwipeUp = onSwipeUp
        view.hasCurrentTrack = hasCurrentTrack
        view.reduceMotion = reduceMotion
        view.update(current: current, previous: previous, next: next,
                    nextNeedsTrigger: nextNeedsTrigger, artworkSize: artworkSize)
    }

    final class CarouselView: UIView, UIGestureRecognizerDelegate {
        var onTap: (() -> Void)?
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onSwipeUp: (() -> Void)?
        var hasCurrentTrack = false
        var reduceMotion = false {
            didSet {
                guard reduceMotion != oldValue else { return }
                currentSlot.reduceMotion = reduceMotion
                // Turning it off re-arms the marquee; on halts it (via the
                // slot's refresh). Never fight an active drag or commit.
                if !reduceMotion, dragAxis == nil, pendingCommit == nil {
                    currentSlot.restartMarquee()
                }
            }
        }

        private let trackStrip = UIView()
        private let prevSlot = SlotView(allowsMarquee: false)
        private let currentSlot = SlotView(allowsMarquee: true)
        private let nextSlot = SlotView(allowsMarquee: false)

        private var hasPrev = false
        private var hasNext = false
        private var canTriggerNext = false
        private var currentSnapshot: MiniPlayerTrackSnapshot?
        private var previousSnapshot: MiniPlayerTrackSnapshot?
        private var nextSnapshot: MiniPlayerTrackSnapshot?
        private var dragAxis: Axis?
        private var isPanActive = false
        private var springGeneration = 0
        private let gap: CGFloat = 12
        private var foregroundObserver: NSObjectProtocol?

        private enum Axis { case horizontal, vertical }
        private enum Direction { case next, previous }

        /// A swipe the user committed to, from the slide animation until
        /// SwiftUI's next update reconciles it with what actually plays.
        /// While one is pending, further pans/taps are ignored, so a rapid
        /// second swipe can never act on the pre-swipe slots; and an
        /// external track change mid-commit abandons the commit instead of
        /// adopting a stale preview and skipping a second track.
        private struct PendingCommit {
            enum Phase { case animating, awaitingUpdate }
            let generation: Int
            let direction: Direction
            let fromID: Int
            /// Preview track being adopted; nil when the advance has no
            /// known track yet (FM refill / Qishui tail / offline pick).
            let expectedID: Int?
            /// Slots as they were when the swipe committed, to spot the
            /// reconciling update even when the incoming track shares the
            /// outgoing track's id (adjacent duplicates).
            let previousAtCommit: MiniPlayerTrackSnapshot?
            let nextAtCommit: MiniPlayerTrackSnapshot?
            var phase: Phase
        }
        private var pendingCommit: PendingCommit?
        private var commitGeneration = 0
        private var reconcileTimeout: DispatchWorkItem?
        /// Latest state SwiftUI handed us, kept even while a commit is
        /// pending so reconciliation/timeout can apply the truth.
        private var latest: (current: MiniPlayerTrackSnapshot, previous: MiniPlayerTrackSnapshot?,
                             next: MiniPlayerTrackSnapshot?, nextNeedsTrigger: Bool,
                             artworkSize: CGFloat)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            clipsToBounds = true

            trackStrip.backgroundColor = .clear
            addSubview(trackStrip)
            trackStrip.addSubview(prevSlot)
            trackStrip.addSubview(currentSlot)
            trackStrip.addSubview(nextSlot)

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.cancelsTouchesInView = false
            addGestureRecognizer(pan)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.require(toFail: pan)
            addGestureRecognizer(tap)

            // CA marquee animations do not survive backgrounding; re-arm on
            // return instead of leaving the lines frozen mid-scroll.
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.dragAxis == nil, !self.isPanActive,
                      self.pendingCommit == nil else { return }
                self.currentSlot.restartMarquee()
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit {
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
            reconcileTimeout?.cancel()
        }

        private var pageWidth: CGFloat {
            max(bounds.width, 120) + gap
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Freeze slot geometry only while the slide animation runs;
            // once awaiting reconciliation the strip is back at identity
            // and may relayout (e.g. rotation) freely.
            guard pendingCommit?.phase != .animating else { return }
            let w = bounds.width
            let h = bounds.height
            let pw = pageWidth
            trackStrip.bounds = CGRect(x: 0, y: 0, width: w, height: h)
            trackStrip.center = CGPoint(x: w / 2, y: h / 2)
            prevSlot.frame = CGRect(x: -pw, y: 0, width: w, height: h)
            currentSlot.frame = CGRect(x: 0, y: 0, width: w, height: h)
            nextSlot.frame = CGRect(x: pw, y: 0, width: w, height: h)
        }

        func update(
            current: MiniPlayerTrackSnapshot,
            previous: MiniPlayerTrackSnapshot?,
            next: MiniPlayerTrackSnapshot?,
            nextNeedsTrigger: Bool,
            artworkSize: CGFloat
        ) {
            latest = (current, previous, next, nextNeedsTrigger, artworkSize)

            if let pending = pendingCommit {
                switch pending.phase {
                case .animating:
                    // The track changed under the slide (lock-screen skip,
                    // auto-advance, …): abandon the commit — adopting the
                    // preview and firing onNext/onPrevious now would skip
                    // past whatever just started.
                    if current.id != pending.fromID {
                        abandonCommit()
                        currentSlot.unpauseMarquee()
                        applyLatest()
                    }
                    // Same track: lyric/queue updates wait for the commit
                    // to finish; the captured preview is what slides in.
                    return
                case .awaitingUpdate:
                    // Normally the landing track itself is the signal; the
                    // slot comparison only covers an incoming track that
                    // shares the outgoing id, where the id never changes.
                    // (A queue edit changing a slot mid-advance must not
                    // release the carousel early.)
                    let landed = current.id != pending.fromID
                        || (pending.expectedID == pending.fromID
                            && (previous != pending.previousAtCommit
                                || next != pending.nextAtCommit))
                    if landed {
                        finishCommit()
                        currentSlot.unpauseMarquee()
                        applyLatest()
                    }
                    // Otherwise the advance is still resolving (or was a
                    // no-op); keep the adopted preview until it lands or
                    // the reconcile timeout reverts to the truth.
                    return
                }
            }
            applyLatest()
        }

        private func applyLatest() {
            guard let latest else { return }
            hasPrev = latest.previous != nil
            hasNext = latest.next != nil
            canTriggerNext = latest.next != nil || latest.nextNeedsTrigger

            if currentSnapshot != latest.current {
                currentSnapshot = latest.current
                currentSlot.configure(track: latest.current, artworkSize: latest.artworkSize)
            }
            if previousSnapshot != latest.previous {
                previousSnapshot = latest.previous
                prevSlot.isHidden = latest.previous == nil
                if let previous = latest.previous {
                    prevSlot.configure(track: previous, artworkSize: latest.artworkSize)
                }
            }
            if nextSnapshot != latest.next {
                nextSnapshot = latest.next
                nextSlot.isHidden = latest.next == nil
                if let next = latest.next {
                    nextSlot.configure(track: next, artworkSize: latest.artworkSize)
                }
            }
        }

        /// Drops the pending commit without firing its advance, snapping
        /// the strip back so `applyLatest` can show the actual track.
        private func abandonCommit() {
            commitGeneration += 1
            pendingCommit = nil
            reconcileTimeout?.cancel()
            reconcileTimeout = nil
            trackStrip.layer.removeAllAnimations()
            trackStrip.transform = .identity
            setNeedsLayout()
        }

        private func finishCommit() {
            pendingCommit = nil
            reconcileTimeout?.cancel()
            reconcileTimeout = nil
            trackStrip.transform = .identity
            setNeedsLayout()
        }

        /// If the advance never lands (end of queue, failed refill/load,
        /// offline scan found nothing) the adopted preview would show the
        /// wrong song forever; revert to the latest actual state and
        /// release the carousel. A load that lands later still arrives
        /// through `update` and applies then.
        private func scheduleReconcileTimeout(generation: Int) {
            reconcileTimeout?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.pendingCommit,
                      pending.generation == generation,
                      pending.phase == .awaitingUpdate else { return }
                self.finishCommit()
                if self.dragAxis == nil, !self.isPanActive {
                    self.currentSlot.unpauseMarquee()
                }
                self.applyLatest()
            }
            reconcileTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }

        @objc private func handleTap() {
            guard pendingCommit == nil else { return }
            onTap?()
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: self)
            return abs(v.x) > 10 || v.y < -10
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard pendingCommit == nil, hasCurrentTrack else { return }
            let translation = pan.translation(in: self)
            let velocity = pan.velocity(in: self)

            switch pan.state {
            case .began:
                isPanActive = true
                springGeneration += 1
                dragAxis = nil
                MainActor.assumeIsolated { Haptics.prepare() }
                currentSlot.pauseMarquee()

            case .changed:
                if dragAxis == nil {
                    guard abs(translation.x) >= 6 || abs(translation.y) >= 6 else { return }
                    dragAxis = abs(translation.x) >= abs(translation.y) ? .horizontal : .vertical
                }
                guard dragAxis == .horizontal else { return }
                let pw = pageWidth
                let dx: CGFloat
                if translation.x < 0 {
                    dx = hasNext ? max(-pw, translation.x) : rubberBand(translation.x, limit: 18)
                } else {
                    dx = hasPrev ? min(pw, translation.x) : rubberBand(translation.x, limit: 14)
                }
                trackStrip.transform = CGAffineTransform(translationX: dx, y: 0)

            case .ended:
                isPanActive = false
                let axis = dragAxis
                dragAxis = nil

                if axis == .vertical {
                    if translation.y < -24 || velocity.y < -360 {
                        onSwipeUp?()
                    }
                    currentSlot.resumeMarquee()
                    return
                }

                guard axis == .horizontal else {
                    currentSlot.resumeMarquee()
                    return
                }

                let pw = pageWidth
                let dx = translation.x
                let vx = velocity.x
                let threshold = pw * 0.28
                let velocityThreshold: CGFloat = 320

                // Velocity triggers all require a minimum displacement, so
                // a fast flick that barely moved cannot skip a track.
                let triggeredNext = canTriggerNext && (hasNext
                    ? (dx <= -threshold || (dx < -16 && vx <= -velocityThreshold))
                    : (dx <= -36 || (dx < -16 && vx <= -360)))
                let triggeredPrev = hasPrev && (dx >= threshold || (dx > 16 && vx >= velocityThreshold))

                if (triggeredNext && hasNext) || (triggeredPrev && hasPrev) {
                    commit(direction: triggeredNext ? .next : .previous)
                } else if triggeredNext {
                    // No preview slot (FM refill / Qishui tail / offline):
                    // fire the advance and hold the carousel until the
                    // landing track reconciles through `update`.
                    MainActor.assumeIsolated { Haptics.fire(.skip) }
                    beginAwaitingCommit(direction: .next, expectedID: nil)
                    springBack()
                } else {
                    springBack()
                }

            case .cancelled, .failed:
                // An interrupted gesture never changes tracks.
                isPanActive = false
                dragAxis = nil
                springBack()

            default:
                break
            }
        }

        private func commit(direction: Direction) {
            guard let from = currentSnapshot else { return }
            let incomingSlot = direction == .next ? nextSlot : prevSlot
            let incomingSnapshot = direction == .next ? nextSnapshot : previousSnapshot
            guard let incomingSnapshot else { return }

            commitGeneration += 1
            let generation = commitGeneration
            pendingCommit = PendingCommit(
                generation: generation, direction: direction, fromID: from.id,
                expectedID: incomingSnapshot.id,
                previousAtCommit: previousSnapshot, nextAtCommit: nextSnapshot,
                phase: .animating)
            MainActor.assumeIsolated { Haptics.fire(.skip) }
            let pw = pageWidth
            let targetX: CGFloat = direction == .next ? -pw : pw
            UIView.animate(
                withDuration: reduceMotion ? 0 : 0.20,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                self.trackStrip.transform = CGAffineTransform(translationX: targetX, y: 0)
            } completion: { [weak self] finished in
                guard let self, let pending = self.pendingCommit,
                      pending.generation == generation else { return }
                guard finished else {
                    // Interrupted (e.g. the animation was torn down): do
                    // not adopt and do not advance.
                    self.abandonCommit()
                    self.currentSlot.unpauseMarquee()
                    self.applyLatest()
                    return
                }
                self.currentSnapshot = incomingSnapshot
                self.currentSlot.adopt(from: incomingSlot, track: incomingSnapshot,
                                       artworkSize: self.latest?.artworkSize ?? 30)
                self.trackStrip.transform = .identity
                self.setNeedsLayout()
                self.pendingCommit?.phase = .awaitingUpdate
                if direction == .next {
                    self.onNext?()
                } else {
                    self.onPrevious?()
                }
                // `update` may already have reconciled reentrantly.
                if self.pendingCommit?.generation == generation {
                    self.scheduleReconcileTimeout(generation: generation)
                }
            }
        }

        private func beginAwaitingCommit(direction: Direction, expectedID: Int?) {
            guard let from = currentSnapshot else {
                if direction == .next { onNext?() } else { onPrevious?() }
                return
            }
            commitGeneration += 1
            let generation = commitGeneration
            pendingCommit = PendingCommit(
                generation: generation, direction: direction, fromID: from.id,
                expectedID: expectedID,
                previousAtCommit: previousSnapshot, nextAtCommit: nextSnapshot,
                phase: .awaitingUpdate)
            if direction == .next {
                onNext?()
            } else {
                onPrevious?()
            }
            if pendingCommit?.generation == generation {
                scheduleReconcileTimeout(generation: generation)
            }
        }

        private func springBack() {
            springGeneration += 1
            let generation = springGeneration
            let completion: (Bool) -> Void = { [weak self] _ in
                // A new drag (or commit) may have started meanwhile; only
                // the spring that still owns the strip resumes the marquee.
                guard let self, self.springGeneration == generation,
                      !self.isPanActive, self.dragAxis == nil else { return }
                self.currentSlot.resumeMarquee()
            }
            if reduceMotion {
                UIView.animate(withDuration: 0.15, delay: 0,
                               options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                               animations: { self.trackStrip.transform = .identity },
                               completion: completion)
            } else {
                UIView.animate(
                    withDuration: 0.30,
                    delay: 0,
                    usingSpringWithDamping: 0.84,
                    initialSpringVelocity: 0.3,
                    options: [.beginFromCurrentState, .allowUserInteraction],
                    animations: { self.trackStrip.transform = .identity },
                    completion: completion
                )
            }
        }

        private func rubberBand(_ translation: CGFloat, limit: CGFloat) -> CGFloat {
            let sign: CGFloat = translation < 0 ? -1 : 1
            return sign * limit * (1 - exp(-abs(translation) / 56))
        }
    }

    private final class MarqueeLineView: UIView {
        private let allowsMarquee: Bool
        private let strip = UIView()
        private let primaryLabel = UILabel()
        private let duplicateLabel = UILabel()
        private let maskLayer = CAGradientLayer()
        private let gap: CGFloat = 32
        private let speed: CGFloat = 28

        var text: String = "" {
            didSet {
                guard text != oldValue else { return }
                primaryLabel.text = text
                duplicateLabel.text = text
                setNeedsLayout()
            }
        }

        /// What the running (or pending) scroll was started for. A refresh
        /// with the same text at the same width leaves it alone, so the
        /// lyric line changing every few seconds never restarts the
        /// subtitle's scroll, and vice versa.
        private struct MarqueeSignature: Equatable {
            let text: String
            let width: Int
        }
        private var scheduledSignature: MarqueeSignature?
        private var pendingStart: DispatchWorkItem?

        init(allowsMarquee: Bool, font: UIFont, textColor: UIColor) {
            self.allowsMarquee = allowsMarquee
            super.init(frame: .zero)
            backgroundColor = .clear
            clipsToBounds = true

            strip.backgroundColor = .clear
            addSubview(strip)

            for label in [primaryLabel, duplicateLabel] {
                label.font = font
                label.textColor = textColor
                label.numberOfLines = 1
                label.lineBreakMode = .byClipping
                strip.addSubview(label)
            }
            duplicateLabel.isHidden = true

            maskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            maskLayer.endPoint = CGPoint(x: 1, y: 0.5)
            maskLayer.colors = [
                UIColor.clear.cgColor,
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.clear.cgColor,
            ]
        }

        required init?(coder: NSCoder) { fatalError() }

        var measuredWidth: CGFloat {
            ceil(primaryLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: max(bounds.height, 16))).width)
        }

        var overflows: Bool {
            allowsMarquee && bounds.width > 1 && measuredWidth > bounds.width + 1
        }

        var scrollDuration: Double {
            guard overflows else { return 0 }
            return Double(measuredWidth + gap) / Double(speed)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let clipW = bounds.width
            let h = bounds.height
            let textW = measuredWidth
            let doesOverflow = allowsMarquee && clipW > 1 && textW > clipW + 1
            primaryLabel.frame = CGRect(x: 0, y: 0, width: max(textW, clipW), height: h)
            duplicateLabel.isHidden = !doesOverflow
            if doesOverflow {
                duplicateLabel.frame = CGRect(x: textW + gap, y: 0, width: textW, height: h)
                strip.frame = CGRect(x: 0, y: 0, width: textW * 2 + gap, height: h)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                maskLayer.frame = bounds
                CATransaction.commit()
                if layer.mask !== maskLayer { layer.mask = maskLayer }
            } else {
                strip.frame = CGRect(x: 0, y: 0, width: clipW, height: h)
                strip.layer.removeAnimation(forKey: "marquee.scroll")
                maskLayer.removeAnimation(forKey: "marquee.mask")
                if layer.mask != nil { layer.mask = nil }
            }
        }

        func stopAnimation() {
            strip.layer.removeAnimation(forKey: "marquee.scroll")
            maskLayer.removeAnimation(forKey: "marquee.mask")
            if overflows {
                let trailingStop = Double(max(0.08, 1 - min(0.14, 14 / max(bounds.width, 1))))
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                maskLayer.locations = [0, 0, NSNumber(value: trailingStop), 1]
                CATransaction.commit()
            }
        }

        func startAnimation(pauseDuration: Double, totalDuration: Double) {
            strip.layer.removeAnimation(forKey: "marquee.scroll")
            maskLayer.removeAnimation(forKey: "marquee.mask")
            guard overflows, totalDuration > 0 else { return }

            let rowScrollDuration = scrollDuration
            guard rowScrollDuration > 0 else { return }
            let distance = measuredWidth + gap
            let pauseEnd = min(0.99, max(0.0, pauseDuration / totalDuration))
            let scrollEnd = min(1.0, max(pauseEnd + 0.001, (pauseDuration + rowScrollDuration) / totalDuration))
            let waitsAtEnd = scrollEnd < 0.999

            let scroll = CAKeyframeAnimation(keyPath: "transform.translation.x")
            if waitsAtEnd {
                scroll.values = [0, 0, -distance, -distance]
                scroll.keyTimes = [0, NSNumber(value: pauseEnd), NSNumber(value: scrollEnd), 1]
                scroll.timingFunctions = [
                    CAMediaTimingFunction(name: .linear),
                    CAMediaTimingFunction(name: .linear),
                    CAMediaTimingFunction(name: .linear),
                ]
            } else {
                scroll.values = [0, 0, -distance]
                scroll.keyTimes = [0, NSNumber(value: pauseEnd), 1]
                scroll.timingFunctions = [
                    CAMediaTimingFunction(name: .linear),
                    CAMediaTimingFunction(name: .linear),
                ]
            }
            scroll.duration = totalDuration
            scroll.repeatCount = .infinity
            scroll.isRemovedOnCompletion = false
            strip.layer.add(scroll, forKey: "marquee.scroll")

            let leadingFade = Double(min(0.10, 10 / max(bounds.width, 1)))
            let trailingStop = Double(max(0.08, 1 - min(0.14, 14 / max(bounds.width, 1))))
            let ramp = min(0.18 / totalDuration, (scrollEnd - pauseEnd) * 0.2)
            let restLocations: [NSNumber] = [0, 0, NSNumber(value: trailingStop), 1]
            let activeLocations: [NSNumber] = [0, NSNumber(value: leadingFade), NSNumber(value: trailingStop), 1]

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            maskLayer.frame = bounds
            maskLayer.locations = restLocations
            CATransaction.commit()
            if layer.mask !== maskLayer { layer.mask = maskLayer }

            let maskAnim = CAKeyframeAnimation(keyPath: "locations")
            if waitsAtEnd {
                maskAnim.values = [
                    restLocations, restLocations, activeLocations, activeLocations, restLocations, restLocations,
                ]
                maskAnim.keyTimes = [
                    0,
                    NSNumber(value: pauseEnd),
                    NSNumber(value: min(scrollEnd, pauseEnd + ramp)),
                    NSNumber(value: max(pauseEnd, scrollEnd - ramp)),
                    NSNumber(value: scrollEnd),
                    1,
                ]
            } else {
                maskAnim.values = [
                    restLocations, restLocations, activeLocations, activeLocations, restLocations,
                ]
                maskAnim.keyTimes = [
                    0,
                    NSNumber(value: pauseEnd),
                    NSNumber(value: min(1.0, pauseEnd + ramp)),
                    NSNumber(value: max(pauseEnd, 1.0 - ramp)),
                    1,
                ]
            }
            maskAnim.duration = totalDuration
            maskAnim.repeatCount = .infinity
            maskAnim.isRemovedOnCompletion = false
            maskLayer.add(maskAnim, forKey: "marquee.mask")
        }

        /// Schedules this line alone: its own 3s pause plus its own scroll
        /// time, so a long line always gets to finish a pass instead of
        /// being cut by the other line's cycle or reset. Unchanged text at
        /// an unchanged width is a no-op.
        func refreshMarquee(paused: Bool) {
            guard allowsMarquee, !paused, overflows else {
                haltMarquee()
                return
            }
            let signature = MarqueeSignature(text: text, width: Int((bounds.width * 2).rounded()))
            guard signature != scheduledSignature else { return }
            haltMarquee()
            scheduledSignature = signature
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.scheduledSignature == signature else { return }
                self.pendingStart = nil
                self.layoutIfNeeded()
                guard self.overflows else {
                    self.scheduledSignature = nil
                    return
                }
                self.startAnimation(pauseDuration: 3.0, totalDuration: 3.0 + self.scrollDuration)
            }
            pendingStart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }

        func haltMarquee() {
            pendingStart?.cancel()
            pendingStart = nil
            scheduledSignature = nil
            stopAnimation()
        }
    }

    private final class SlotView: UIView {
        private let imageView = UIImageView()
        private let titleLine: MarqueeLineView
        private let subtitleLine: MarqueeLineView
        private var imageTask: Task<Void, Never>?
        private var loadedURL: URL?
        private var currentArtworkSize: CGFloat = 30
        private var isMarqueePaused = false
        var reduceMotion = false {
            didSet { if reduceMotion != oldValue { refreshMarquees() } }
        }
        private var lastLaidOutTextWidth: CGFloat = 0

        init(allowsMarquee: Bool) {
            self.titleLine = MarqueeLineView(
                allowsMarquee: allowsMarquee,
                font: UIFont.systemFont(ofSize: 12.5, weight: .semibold),
                textColor: .label
            )
            self.subtitleLine = MarqueeLineView(
                allowsMarquee: allowsMarquee,
                font: UIFont.systemFont(ofSize: 10, weight: .regular),
                textColor: UIColor.label.withAlphaComponent(0.62)
            )
            super.init(frame: .zero)
            backgroundColor = .clear

            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerRadius = 6
            imageView.layer.cornerCurve = .continuous
            imageView.backgroundColor = UIColor.label.withAlphaComponent(0.08)
            addSubview(imageView)

            addSubview(titleLine)
            addSubview(subtitleLine)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = currentArtworkSize
            imageView.frame = CGRect(x: 0, y: (bounds.height - size) / 2, width: size, height: size)
            let textX = size + 9
            let textW = max(0, bounds.width - textX)
            let hasSubtitle = !subtitleLine.text.isEmpty
            if hasSubtitle {
                let titleH: CGFloat = 17
                let subtitleH: CGFloat = 12
                let gapY: CGFloat = 1
                let totalH = titleH + gapY + subtitleH
                let topY = (bounds.height - totalH) / 2
                titleLine.frame = CGRect(x: textX, y: topY, width: textW, height: titleH)
                subtitleLine.frame = CGRect(x: textX, y: topY + titleH + gapY, width: textW, height: subtitleH)
                subtitleLine.isHidden = false
            } else {
                titleLine.frame = CGRect(x: textX, y: 0, width: textW, height: bounds.height)
                subtitleLine.isHidden = true
            }
            let widthChanged = abs(textW - lastLaidOutTextWidth) > 0.5
            lastLaidOutTextWidth = textW
            if widthChanged {
                refreshMarquees()
            }
        }

        func configure(track: MiniPlayerTrackSnapshot, artworkSize: CGFloat) {
            currentArtworkSize = artworkSize
            applyText(track)
            setNeedsLayout()
            layoutIfNeeded()
            refreshMarquees()
            loadArtwork(url: track.picUrl?.resizedImageURL(128))
        }

        func adopt(from other: SlotView, track: MiniPlayerTrackSnapshot, artworkSize: CGFloat) {
            currentArtworkSize = artworkSize
            applyText(track)
            isMarqueePaused = false
            setNeedsLayout()
            layoutIfNeeded()
            refreshMarquees()
            if let image = other.imageView.image, other.loadedURL != nil {
                imageTask?.cancel()
                imageTask = nil
                loadedURL = other.loadedURL
                imageView.image = image
            } else {
                // The preview slot had not finished (or never started)
                // loading its cover; load it here instead of inheriting a
                // permanently blank image with no task behind it.
                loadArtwork(url: track.picUrl?.resizedImageURL(128), force: true)
            }
        }

        /// Binds the image view to `url`: a changed URL clears the previous
        /// track's cover immediately (seeded synchronously from the memory
        /// cache when resident) instead of flashing it until the new cover
        /// arrives. A same-URL call with no image and no load in flight
        /// (e.g. after adopting an unloaded preview) starts the load.
        private func loadArtwork(url: URL?, force: Bool = false) {
            // Already showing this URL's cover (e.g. same album as the
            // outgoing track): keep it rather than flashing blank.
            if url != nil, url == loadedURL, imageView.image != nil { return }
            guard force || url != loadedURL || (url != nil && imageView.image == nil && imageTask == nil)
            else { return }
            loadedURL = url
            imageTask?.cancel()
            imageTask = nil
            guard let url else {
                imageView.image = nil
                return
            }
            if let cached = ImageCache.shared.cachedImage(for: url) {
                imageView.image = cached
                return
            }
            imageView.image = nil
            imageTask = Task { @MainActor [weak self] in
                let img = await ImageCache.shared.image(for: url)
                guard !Task.isCancelled, let self, self.loadedURL == url else { return }
                self.imageView.image = img
            }
        }

        /// Our fix16 semantics on upstream's two-line marquee: the title line
        /// carries the current lyric (track name when there is none) and the
        /// 10pt subtitle carries "name - artist" once the track has shown a
        /// lyric (latched in the snapshot), artist alone before that.
        /// Prev/next slots have no lyric, so they show name/artist.
        /// Height budget: title 17 + gap 1 + subtitle 12 = 30, matching the
        /// 30pt artwork inside the 34pt carousel (upstream: 17+1+14=32).
        private func applyText(_ track: MiniPlayerTrackSnapshot) {
            titleLine.text = track.lyricText ?? track.name
            subtitleLine.text = track.showsNameInSubtitle
                ? "\(track.name) - \(track.artistNames)" : track.artistNames
        }

        func pauseMarquee() {
            isMarqueePaused = true
            titleLine.haltMarquee()
            subtitleLine.haltMarquee()
        }

        func resumeMarquee() {
            isMarqueePaused = false
            refreshMarquees()
        }

        /// Clears the drag pause without refreshing, for callers about to
        /// reconfigure the slot (whose refresh then starts the marquee).
        func unpauseMarquee() {
            isMarqueePaused = false
        }

        /// Re-arms the marquee from scratch (foreground return, reduce
        /// motion turned off): the scheduled signature would otherwise
        /// make a plain refresh a no-op even though the CA animations
        /// were torn down while backgrounded.
        func restartMarquee() {
            isMarqueePaused = false
            titleLine.haltMarquee()
            subtitleLine.haltMarquee()
            refreshMarquees()
        }

        /// Each line decides for itself whether anything it scrolls has
        /// changed; a new lyric line restarts only the title line, leaving
        /// an unchanged subtitle mid-scroll.
        private func refreshMarquees() {
            let paused = isMarqueePaused || reduceMotion
            titleLine.refreshMarquee(paused: paused)
            subtitleLine.refreshMarquee(paused: paused || subtitleLine.isHidden)
        }
    }

}
#endif

/// The expanded (non-inline) mini player's cover + text row. The inline
/// capsule renders its own UIKit slots instead, so this row only ever
/// serves the expanded form.
private struct MiniPlayerCurrentRow: View, Equatable {
    let track: MiniPlayerTrackSnapshot
    let artworkSize: CGFloat

    var body: some View {
        HStack(spacing: 9) {
            CachedAsyncImage(url: track.picUrl?.resizedImageURL(128))
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)

            MiniPlayerMarqueeText(track: track)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Lyric line over the name/artist subtitle, each scrolling on its own
/// timeline: a new lyric line restarts only the lyric row, never the
/// subtitle's marquee. Whether the subtitle carries the track name is
/// latched in the snapshot itself (`MiniPlayerSubtitleLatch`), shared
/// with the inline capsule.
private struct MiniPlayerMarqueeText: View {
    let track: MiniPlayerTrackSnapshot

    var body: some View {
        SyncedMarqueePair(
            resetKey: "\(track.id)-lyric-\(track.lyricText ?? track.name)",
            secondaryResetKey: "\(track.id)-subtitle-\(track.showsNameInSubtitle)-\(track.name)-\(track.artistNames)",
            spacing: 0,
            alignment: .leading
        ) {
            Text(track.lyricText ?? track.name)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        } secondary: {
            // Use primary with alpha instead of `.secondary` so iOS 26 Liquid Glass
            // vibrancy does not delay rendering the artist name after dismissing Now Playing.
            Text(track.showsNameInSubtitle ? "\(track.name) - \(track.artistNames)" : track.artistNames)
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.62))
                .lineLimit(1)
        }
    }
}

/// Where the round buttons beside the mini player lead.
enum LandscapeShortcut: Hashable {
    case tab(IOSTab)
    case library(Destination)

    static let leading: [LandscapeShortcut] = [.tab(.home), .tab(.explore), .tab(.library), .tab(.search)]
    #if os(iOS)
    static let trailing: [LandscapeShortcut] = [.library(.likedSongs), .library(.cloud), .library(.downloaded), .library(.collections)]
    #else
    static let trailing: [LandscapeShortcut] = [.library(.cloud), .library(.recents), .library(.downloaded), .library(.collections)]
    #endif

    var icon: String {
        switch self {
        case .tab(.home): return "house"
        case .tab(.explore): return "safari"
        case .tab(.library): return NavigationSymbol.library
        case .tab(.search): return "magnifyingglass"
        case .library(.likedSongs): return "heart"
        case .library(.cloud): return "icloud"
        case .library(.recents): return "clock"
        case .library(.downloaded): return "arrow.down"
        default: return "star"
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .library(.downloaded): return 16
        default: return 19
        }
    }

    var title: String {
        switch self {
        case .tab(.home): return String(localized: "推荐")
        case .tab(.explore): return String(localized: "探索")
        case .tab(.library): return String(localized: "音乐库")
        case .tab(.search): return String(localized: "搜索")
        case .library(.likedSongs): return String(localized: "喜欢")
        case .library(.cloud): return String(localized: "云盘")
        case .library(.recents): return String(localized: "最近")
        case .library(.downloaded): return String(localized: "下载")
        default: return String(localized: "收藏")
        }
    }
}


/// The iPhone's landscape chrome: the shortcuts gathered into two tab-bar capsules on
/// either side of the mini player, in place of the tab bar. Laid out against the whole
/// screen, so it sits the same over Cover Flow and over ordinary pages.
struct LandscapeChromeBar: View {
    static let height: CGFloat = 52
    static let bottomInset: CGFloat = 12
    /// Clears the notch and the rounded corners on either side; a square screen
    /// (iPhone SE, no home indicator) needs only an ordinary margin.
    @MainActor static var sideInset: CGFloat {
        #if os(iOS)
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        return (window?.safeAreaInsets.bottom ?? 0) > 0 ? 52 : 16
        #else
        return 52
        #endif
    }
    private static let spacing: CGFloat = 10
    /// The share of the bar's width the two capsules take; the mini player has the rest.
    private static let shortcutShare: CGFloat = 0.58
    private static let shortcutCount = LandscapeShortcut.leading.count + LandscapeShortcut.trailing.count

    /// One shortcut's width, grown with the screen: about 48pt on an iPhone SE,
    /// 60pt on a 6.3" Pro and 67pt on a Pro Max. Adaptive wide mode keeps side
    /// capsules slightly slimmer so the center Apple Music player pill has room.
    static func cellWidth(forBarWidth width: CGFloat, adaptivePlayer: Bool = false) -> CGFloat {
        let available = width - spacing * 2
        let insets = LandscapeShortcutGroup.innerInset * 4
        let share: CGFloat = adaptivePlayer ? 0.46 : shortcutShare
        let maxCell: CGFloat = adaptivePlayer ? 56 : 68
        let cell = (available * share - insets) / CGFloat(shortcutCount)
        return min(max(cell.rounded(), 46), maxCell)
    }
    /// What pages keep clear above the screen's bottom edge.
    static let clearance: CGFloat = height + bottomInset

    /// The item shown as selected, in whichever capsule holds it.
    var current: LandscapeShortcut?
    var transitionNamespace: Namespace.ID? = nil
    /// Mac & iPad wide screens use the adaptive capsule player so desktop/iPad controls expand with width.
    var usesAdaptivePlayer = false
    /// Horizontal margin from the window edges; iPhone defaults to `Self.sideInset` to clear the notch.
    var horizontalInset: CGFloat? = nil
    /// Bottom margin from the window edge; defaults to `Self.bottomInset`.
    var verticalBottomInset: CGFloat = LandscapeChromeBar.bottomInset
    /// Optional width cap for very wide desktop/iPad screens, centered horizontally.
    var maxWidth: CGFloat? = nil
    let onSelect: (LandscapeShortcut) -> Void

    /// The item just chosen, marked at once. The page itself may follow later and
    /// without animation: a Cover Flow row (every shortcut on the right) changes the
    /// page in a still transaction once its picture is held, which left the right
    /// capsule's pill jumping late while the left one slid.
    @State private var chosen: LandscapeShortcut?
    @StateObject private var leadingEngine = LiquidGlassTabBarEngine()
    @StateObject private var trailingEngine = LiquidGlassTabBarEngine()
    /// The scheme each capsule's glass currently gives its content.
    @State private var leadingGlassScheme: ColorScheme?
    @State private var trailingGlassScheme: ColorScheme?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shown: LandscapeShortcut? { chosen ?? current }
    private var resolvedSideInset: CGFloat { horizontalInset ?? Self.sideInset }

    var body: some View {
        GeometryReader { proxy in
            let effectiveWidth = maxWidth.map { min(proxy.size.width, $0) } ?? proxy.size.width
            let cell = Self.cellWidth(forBarWidth: effectiveWidth, adaptivePlayer: usesAdaptivePlayer)
            ZStack {
                // Layer 1: Liquid Glass surfaces & touch targets. Each capsule keeps its own glass:
                // a shared container would take it from the player, the Now Playing zoom source.
                HStack(spacing: Self.spacing) {
                    LandscapeShortcutCapsule(
                        items: LandscapeShortcut.leading,
                        selection: shown,
                        cellWidth: cell,
                        engine: leadingEngine,
                        glassScheme: $leadingGlassScheme,
                        onSelect: choose
                    )
                    if usesAdaptivePlayer {
                        AdaptiveCapsulePlayerBar(transitionNamespace: transitionNamespace)
                            .frame(maxWidth: .infinity)
                    } else {
                        IOSMiniPlayerBar(presentation: .legacyOverlay, transitionNamespace: transitionNamespace)
                            .frame(maxWidth: .infinity)
                    }
                    LandscapeShortcutCapsule(
                        items: LandscapeShortcut.trailing,
                        selection: shown,
                        cellWidth: cell,
                        engine: trailingEngine,
                        glassScheme: $trailingGlassScheme,
                        onSelect: choose
                    )
                }

                // Layer 2: Unclipped Metal icons & lifted refractive magnifier lenses, placed
                // strictly outside the glass so OS 26 never blurs or refracts the MTKView
                // layers beneath its backdrop pass.
                HStack(spacing: Self.spacing) {
                    LandscapeShortcutMetalOverlay(
                        items: LandscapeShortcut.leading,
                        cellWidth: cell,
                        engine: leadingEngine,
                        glassScheme: leadingGlassScheme
                    )
                    Spacer(minLength: 0)
                    LandscapeShortcutMetalOverlay(
                        items: LandscapeShortcut.trailing,
                        cellWidth: cell,
                        engine: trailingEngine,
                        glassScheme: trailingGlassScheme
                    )
                }
                .allowsHitTesting(false)
                .zIndex(1)
            }
            .frame(width: effectiveWidth)
            .frame(maxWidth: .infinity)
        }
        .frame(height: Self.height)
        .padding(.horizontal, resolvedSideInset)
        .padding(.bottom, verticalBottomInset)
        .onChange(of: current) { _ in chosen = nil }
    }

    private func choose(_ item: LandscapeShortcut) {
        // The leading capsule is the same four tabs as the portrait bar,
        // so a tap that moves the selection buzzes like one there. The
        // trailing library shortcuts are not tabs and stay silent, as
        // does re-tapping the shown item (it only pops to its root).
        // This is the one entry every landscape tap passes through —
        // ordinary pages and Cover Flow alike — so it cannot double up
        // with the portrait bar's own report when the change mirrors back.
        if case .tab = item, item != shown { Haptics.fire(.tabSwitch) }
        chosen = item
        // A turn later, so the pill's first frames are committed before the page work.
        DispatchQueue.main.async { onSelect(item) }
        // A choice that opens nothing (云盘 asking for a login first) hands back to the page.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if chosen == item { chosen = nil }
        }
    }

}

private enum LandscapeShortcutGroup {
    static let innerInset: CGFloat = 4

    static func metrics(for cellWidth: CGFloat) -> TabBarItemLabel.Metrics {
        let icon = min(max((cellWidth * 0.37).rounded(), 19), 23)
        return .init(iconSize: icon, libraryIconSize: icon + 3, titleSize: 0, spacing: 0)
    }
}

/// Glass capsule backdrop + native touch/mouse target for one wide-screen shortcut group.
/// Its Metal icons & refractive magnifier lens render in `LandscapeShortcutMetalOverlay`
/// above the glass so OS 26 never blurs them.
private struct LandscapeShortcutCapsule: View {
    let items: [LandscapeShortcut]
    let selection: LandscapeShortcut?
    let cellWidth: CGFloat
    let engine: LiquidGlassTabBarEngine
    @Binding var glassScheme: ColorScheme?
    let onSelect: (LandscapeShortcut) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var innerInset: CGFloat { LandscapeShortcutGroup.innerInset }
    private var selectedIndex: Int? {
        selection.flatMap { items.firstIndex(of: $0) }
    }

    var body: some View {
        let barWidth = cellWidth * CGFloat(items.count) + innerInset * 2
        let barHeight = LandscapeChromeBar.height

        LiquidGlassTabBarTouchSurface(
            engine: engine,
            itemTitles: items.map(\.title),
            selectedIndex: selectedIndex,
            innerInset: innerInset,
            cellWidth: cellWidth
        ) { index, didDrag in
            guard items.indices.contains(index) else { return }
            let item = items[index]
            if !didDrag || item != selection {
                onSelect(item)
            }
        }
        .frame(width: barWidth, height: barHeight)
        // Inside the glass, so it reads the scheme the glass hands its content.
        .background { GlassSchemeReader(scheme: $glassScheme) }
        .modifier(FloatingGlassSurface(shape: Capsule(), interactive: false))
        .accessibilityRepresentation {
            HStack(spacing: 0) {
                ForEach(items, id: \.self) { item in
                    Button(item.title) { onSelect(item) }
                        .accessibilityAddTraits(item == selection ? .isSelected : [])
                }
            }
        }
        .onAppear {
            engine.configure(itemCount: items.count, selectedIndex: selectedIndex, reduceMotion: reduceMotion)
        }
        .onChange(of: selectedIndex) { next in
            engine.syncSelection(next)
        }
        .onChange(of: reduceMotion) { next in
            engine.reduceMotion = next
            engine.wake()
        }
    }
}

/// Liquid Glass (OS 26) samples what lies beneath it and switches its content
/// between light and dark, as the system tab bar does. Artwork drawn outside the
/// glass misses that switch; this reports it from within. Older glass never
/// switches, so there it reports the app's own scheme.
private struct GlassSchemeReader: View {
    @Binding var scheme: ColorScheme?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Color.clear
            .onAppear { scheme = colorScheme }
            .onChange(of: colorScheme) { scheme = $0 }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Unclipped Metal overlay rendering the capsule's resting pill, crisp icons, and lifted
/// refractive magnifier lens strictly in front of the glass.
private struct LandscapeShortcutMetalOverlay: View {
    let items: [LandscapeShortcut]
    let cellWidth: CGFloat
    let engine: LiquidGlassTabBarEngine
    /// From the capsule's glass; nil until it has reported.
    let glassScheme: ColorScheme?

    @Environment(\.colorScheme) private var colorScheme

    private var innerInset: CGFloat { LandscapeShortcutGroup.innerInset }

    var body: some View {
        let barWidth = cellWidth * CGFloat(items.count) + innerInset * 2
        let barHeight = LandscapeChromeBar.height
        let barSize = CGSize(width: barWidth, height: barHeight)
        let metrics = LandscapeShortcutGroup.metrics(for: cellWidth)

        Color.clear
            .frame(width: barWidth, height: barHeight)
            .overlay(alignment: .topLeading) {
                LiquidGlassTabBarOverlay(
                    engine: engine,
                    icons: items.map(\.icon),
                    barSize: barSize,
                    innerInset: innerInset,
                    cellWidth: cellWidth,
                    iconSize: metrics.iconSize,
                    libraryIconSize: metrics.libraryIconSize,
                    isDark: (glassScheme ?? colorScheme) == .dark
                )
                .frame(
                    width: barWidth + LiquidGlassTabBarOverlay.bleedX * 2,
                    height: barHeight + LiquidGlassTabBarOverlay.bleedTop + LiquidGlassTabBarOverlay.bleedBottom
                )
                .offset(x: -LiquidGlassTabBarOverlay.bleedX, y: -LiquidGlassTabBarOverlay.bleedTop)
                .allowsHitTesting(false)
            }
            .allowsHitTesting(false)
    }
}

/// Floating top chrome for Mac and iPad wide windows:
/// - Leading: back button on pushed pages, or the platform/account switcher pill on root pages.
/// - Trailing: Cover Flow ↔ standard style toggle (when the current page supports Cover Flow)
///   and the Settings button, grouped inside `CompatGlassGroup` for OS 26 Liquid Glass morphing.
/// The center remains empty and hit-test transparent so macOS titlebar dragging and double-click
/// zoom continue to work naturally, and Cover Flow's centered title sits cleanly in between.
struct WideTopChromeLeading: View {
    let canGoBack: Bool
    let onBack: () -> Void

    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CompatGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if canGoBack {
                    FloatingGlassCircleButton(
                        systemImage: "chevron.backward",
                        label: "返回",
                        accessibilityID: "wideTopBackButton",
                        action: onBack
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-back", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    AccountSwitcherGlassPill()
                        .compatGlassEffectID("top-account", in: glassNamespace)
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
        }
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: canGoBack)
    }
}

struct WideTopChromeTrailing: View {
    let canToggleCoverFlow: Bool
    let isCoverFlowEnabled: Bool
    let isSongListPage: Bool
    let showsSettingsButton: Bool
    let onToggleCoverFlow: () -> Void
    let onOpenSettings: () -> Void

    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var standardStyleIcon: String {
        isSongListPage ? "list.bullet" : "square.grid.2x2"
    }

    var body: some View {
        CompatGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if canToggleCoverFlow {
                    FloatingGlassCircleButton(
                        systemImage: isCoverFlowEnabled ? standardStyleIcon : "rectangle.stack",
                        label: isCoverFlowEnabled ? "切换到一般样式" : "切换到封面流",
                        accessibilityID: "wideCoverFlowToggle",
                        action: onToggleCoverFlow
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-coverflow", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }

                if showsSettingsButton {
                    FloatingGlassCircleButton(
                        systemImage: "gearshape",
                        label: "设置",
                        accessibilityID: "wideSettingsButton",
                        action: onOpenSettings
                    )
                    .blocksTouchPassThrough(in: Circle())
                    .compatGlassEffectID("top-settings", in: glassNamespace)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
        }
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: canToggleCoverFlow)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: isCoverFlowEnabled)
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: showsSettingsButton)
    }
}

struct WideTopChromeBar: View {
    let canGoBack: Bool
    let canToggleCoverFlow: Bool
    let isCoverFlowEnabled: Bool
    /// Whether the current Cover Flow page is a list of songs (vs playlist/album grid).
    let isSongListPage: Bool
    let showsSettingsButton: Bool
    let topInset: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let onBack: () -> Void
    let onToggleCoverFlow: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            WideTopChromeLeading(canGoBack: canGoBack, onBack: onBack)
            Spacer(minLength: 0)
            WideTopChromeTrailing(
                canToggleCoverFlow: canToggleCoverFlow,
                isCoverFlowEnabled: isCoverFlowEnabled,
                isSongListPage: isSongListPage,
                showsSettingsButton: showsSettingsButton,
                onToggleCoverFlow: onToggleCoverFlow,
                onOpenSettings: onOpenSettings
            )
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, trailingInset)
        .padding(.top, topInset)
    }
}

private struct MiniPlayerZoomSource: ViewModifier {
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace { content.nowPlayingTransitionSource(in: namespace) } else { content }
        #else
        content
        #endif
    }
}
