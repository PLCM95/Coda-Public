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

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: cellW, height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)
                    .animation(isDragging ? nil : settle, value: selection)
                    .animation(settle, value: isDragging)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection == item.tab {
                            onReselect(item.tab)
                        } else {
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
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if selection != tab { selection = tab }
                withAnimation(settle) {
                    dragX = nil
                    isDragging = false
                }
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
        .foregroundStyle(isSelected
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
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
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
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
                next: presentation.isInline ? nextTrackSnapshot : nil,
                isInline: presentation.isInline,
                isFMMode: player.isFMMode,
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
        MiniPlayerTrackSnapshot(
            id: player.currentTrack?.id ?? 0,
            name: player.currentTrack?.name ?? String(localized: "未在播放"),
            artistNames: player.currentTrack?.artistNames ?? "Coda",
            picUrl: player.currentTrack?.album.picUrl,
            lyricText: player.currentLyricLineText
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

    private var nextTrackSnapshot: MiniPlayerTrackSnapshot? {
        if let first = player.playNextList.first {
            return MiniPlayerTrackSnapshot(track: first)
        }
        let nextIndex = player.currentIndex + 1
        if player.activeQueue.indices.contains(nextIndex) {
            return MiniPlayerTrackSnapshot(track: player.activeQueue[nextIndex])
        }
        if player.isFMMode, let firstFM = player.fmUpcoming.first {
            return MiniPlayerTrackSnapshot(track: firstFM)
        }
        if player.repeatMode == .all, let first = player.activeQueue.first {
            return MiniPlayerTrackSnapshot(track: first)
        }
        return nil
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
        if #available(iOS 18.0, *) {
            player.showNowPlaying = true
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = true
            }
        }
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

    init(id: Int, name: String, artistNames: String, picUrl: String?, lyricText: String? = nil) {
        self.id = id
        self.name = name
        self.artistNames = artistNames
        self.picUrl = picUrl
        self.lyricText = lyricText
    }

    init(track: Track) {
        self.id = track.id
        self.name = track.name
        self.artistNames = track.artistNames
        self.picUrl = track.album.picUrl
        self.lyricText = nil
    }
}

/// Isolated swipe carousel. On iOS inline mode, uses a native UIKit
/// `UIPanGestureRecognizer` + `CGAffineTransform` carousel so dragging runs at
/// locked 120Hz with zero SwiftUI or Liquid Glass re-evaluations per frame.
private struct MiniPlayerSwipeCarousel: View {
    let current: MiniPlayerTrackSnapshot
    let previous: MiniPlayerTrackSnapshot?
    let next: MiniPlayerTrackSnapshot?
    let isInline: Bool
    let isFMMode: Bool
    let hasCurrentTrack: Bool
    let artworkSize: CGFloat
    let accessibilityLabel: String
    let onTap: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeUp: () -> Void

    var body: some View {
        #if os(iOS)
        if isInline {
            IOSInlineMiniPlayerCarousel(
                current: current,
                previous: previous,
                next: next,
                isFMMode: isFMMode,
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
            MiniPlayerCurrentRow(track: current, isInline: isInline, artworkSize: artworkSize)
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
    let isFMMode: Bool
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
        view.isFMMode = isFMMode
        view.hasCurrentTrack = hasCurrentTrack
        view.update(current: current, previous: previous, next: next, artworkSize: artworkSize)
    }

    final class CarouselView: UIView, UIGestureRecognizerDelegate {
        var onTap: (() -> Void)?
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onSwipeUp: (() -> Void)?
        var isFMMode = false
        var hasCurrentTrack = false

        private let trackStrip = UIView()
        private let prevSlot = SlotView(allowsMarquee: false)
        private let currentSlot = SlotView(allowsMarquee: true)
        private let nextSlot = SlotView(allowsMarquee: false)

        private var hasPrev = false
        private var hasNext = false
        private var currentSnapshot: MiniPlayerTrackSnapshot?
        private var previousSnapshot: MiniPlayerTrackSnapshot?
        private var nextSnapshot: MiniPlayerTrackSnapshot?
        private var isCommitting = false
        private var dragAxis: Axis?
        private let gap: CGFloat = 12
        private let haptic = UIImpactFeedbackGenerator(style: .light)

        private enum Axis { case horizontal, vertical }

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
        }

        required init?(coder: NSCoder) { fatalError() }

        private var pageWidth: CGFloat {
            max(bounds.width, 120) + gap
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !isCommitting else { return }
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
            artworkSize: CGFloat
        ) {
            hasPrev = previous != nil
            hasNext = next != nil

            if currentSnapshot != current {
                currentSnapshot = current
                currentSlot.configure(track: current, artworkSize: artworkSize)
            }
            if previousSnapshot != previous {
                previousSnapshot = previous
                prevSlot.isHidden = previous == nil
                if let previous { prevSlot.configure(track: previous, artworkSize: artworkSize) }
            }
            if nextSnapshot != next {
                nextSnapshot = next
                nextSlot.isHidden = next == nil
                if let next { nextSlot.configure(track: next, artworkSize: artworkSize) }
            }
        }

        @objc private func handleTap() {
            guard !isCommitting else { return }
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
            guard !isCommitting, hasCurrentTrack else { return }
            let translation = pan.translation(in: self)
            let velocity = pan.velocity(in: self)

            switch pan.state {
            case .began:
                dragAxis = nil
                haptic.prepare()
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

            case .ended, .cancelled, .failed:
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

                let triggeredNext = (hasNext && (dx <= -threshold || (dx < -16 && vx <= -velocityThreshold)))
                    || (!hasNext && isFMMode && (dx <= -36 || vx <= -360))
                let triggeredPrev = hasPrev && (dx >= threshold || (dx > 16 && vx >= velocityThreshold))

                if (triggeredNext && hasNext) || (triggeredPrev && hasPrev) {
                    isCommitting = true
                    haptic.impactOccurred()
                    let targetX: CGFloat = triggeredNext ? -pw : pw
                    let incomingSlot = triggeredNext ? nextSlot : prevSlot
                    let incomingSnapshot = triggeredNext ? nextSnapshot : previousSnapshot
                    UIView.animate(
                        withDuration: 0.20,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState]
                    ) {
                        self.trackStrip.transform = CGAffineTransform(translationX: targetX, y: 0)
                    } completion: { _ in
                        if let incomingSnapshot {
                            self.currentSnapshot = incomingSnapshot
                            self.currentSlot.adopt(from: incomingSlot, track: incomingSnapshot)
                        }
                        self.trackStrip.transform = .identity
                        self.isCommitting = false
                        if triggeredNext {
                            self.onNext?()
                        } else {
                            self.onPrevious?()
                        }
                    }
                } else if triggeredNext && isFMMode {
                    haptic.impactOccurred()
                    onNext?()
                    springBack()
                } else {
                    springBack()
                }

            default:
                break
            }
        }

        private func springBack() {
            UIView.animate(
                withDuration: 0.30,
                delay: 0,
                usingSpringWithDamping: 0.84,
                initialSpringVelocity: 0.3,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.trackStrip.transform = .identity
            } completion: { _ in
                self.currentSlot.resumeMarquee()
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

        /// Whether a scroll animation is currently on the strip, so a text
        /// change can avoid crossfading over a moving duplicate copy.
        var isScrolling: Bool {
            strip.layer.animation(forKey: "marquee.scroll") != nil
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
        private var lastLaidOutTextWidth: CGFloat = 0
        /// Track identity, kept apart from the lyric line so a lyric change
        /// never reconfigures the whole slot (subtitle, artwork, layout).
        private struct Identity: Equatable {
            let id: Int
            let name: String
            let artistNames: String
            let picUrl: String?
        }
        private var identity: Identity?
        private var shownLyricText: String?
        /// Rapid lyric emissions (boundary bounce in the cursor, or lines
        /// arriving faster than they can be read) are coalesced: only the
        /// latest line is applied, so no intermediate line flashes.
        private var pendingLyricWork: DispatchWorkItem?
        private var pendingLyricText: String??
        private var lastLyricApplyTime: TimeInterval = 0
        /// Latched once this track has shown a lyric: the subtitle then
        /// stays "name - artist" for the rest of the track instead of
        /// flipping back to artist-only on every empty/interlude line.
        private var hasShownLyric = false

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
            let nextIdentity = Identity(
                id: track.id, name: track.name,
                artistNames: track.artistNames, picUrl: track.picUrl
            )
            if identity == nextIdentity {
                // Same track: only the lyric line may have moved. Touch
                // nothing else, so the subtitle neither redraws nor
                // restarts its marquee in sync with the lyric.
                if currentArtworkSize != artworkSize {
                    currentArtworkSize = artworkSize
                    setNeedsLayout()
                }
                updateLyric(track)
                return
            }
            identity = nextIdentity
            cancelPendingLyric()
            hasShownLyric = track.lyricText != nil
            currentArtworkSize = artworkSize
            applyText(track)
            setNeedsLayout()
            layoutIfNeeded()
            refreshMarquees()

            let url = track.picUrl?.resizedImageURL(128)
            if url != loadedURL {
                loadedURL = url
                imageTask?.cancel()
                if let url {
                    imageTask = Task { @MainActor [weak self] in
                        let img = await ImageCache.shared.image(for: url)
                        guard !Task.isCancelled, let self, self.loadedURL == url else { return }
                        self.imageView.image = img
                    }
                } else {
                    imageView.image = nil
                }
            }
        }

        func adopt(from other: SlotView, track: MiniPlayerTrackSnapshot) {
            imageTask?.cancel()
            loadedURL = other.loadedURL
            imageView.image = other.imageView.image
            identity = Identity(
                id: track.id, name: track.name,
                artistNames: track.artistNames, picUrl: track.picUrl
            )
            cancelPendingLyric()
            hasShownLyric = track.lyricText != nil
            applyText(track)
            isMarqueePaused = false
            setNeedsLayout()
            layoutIfNeeded()
            refreshMarquees()
        }

        /// Our fix16 semantics on upstream's two-line marquee: the title line
        /// carries the current lyric (track name when there is none) and the
        /// 10pt subtitle carries "name - artist" with lyrics, artist alone
        /// without. Prev/next slots have no lyric, so they show name/artist.
        /// Height budget: title 17 + gap 1 + subtitle 12 = 30, matching the
        /// 30pt artwork inside the 34pt carousel (upstream: 17+1+14=32).
        private func applyText(_ track: MiniPlayerTrackSnapshot) {
            shownLyricText = track.lyricText
            lastLyricApplyTime = 0
            titleLine.text = track.lyricText ?? track.name
            subtitleLine.text = hasShownLyric
                ? "\(track.name) - \(track.artistNames)"
                : track.artistNames
        }

        /// Lyric-only update for the playing track: the title line crossfades
        /// to the new line on its own; the subtitle, artwork and slot layout
        /// are left completely alone. The one exception is the track's first
        /// lyric, which switches the subtitle to "name - artist" once and
        /// latches it there (empty/interlude lines no longer flip it back).
        private func cancelPendingLyric() {
            pendingLyricWork?.cancel()
            pendingLyricWork = nil
            pendingLyricText = nil
        }

        /// Lyric-only update for the playing track. A change arriving
        /// within 0.35s of the previous one is held and coalesced with
        /// whatever follows, so a boundary bounce (next line, flash of
        /// the previous, next line again) never reaches the screen; only
        /// the final line is applied. Normal line changes apply at once.
        private func updateLyric(_ track: MiniPlayerTrackSnapshot) {
            if track.lyricText == shownLyricText {
                // Bounced back to what is already shown: drop any held
                // intermediate line instead of flashing it.
                cancelPendingLyric()
                return
            }
            if pendingLyricText != nil, pendingLyricText! == track.lyricText { return }
            let now = CACurrentMediaTime()
            let wait = lastLyricApplyTime + 0.35 - now
            guard wait > 0 else {
                cancelPendingLyric()
                applyLyric(track)
                return
            }
            pendingLyricWork?.cancel()
            pendingLyricText = track.lyricText
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.pendingLyricText != nil,
                      self.pendingLyricText! == track.lyricText else { return }
                self.pendingLyricWork = nil
                self.pendingLyricText = nil
                self.applyLyric(track)
            }
            pendingLyricWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        }

        private func applyLyric(_ track: MiniPlayerTrackSnapshot) {
            guard track.lyricText != shownLyricText else { return }
            shownLyricText = track.lyricText
            lastLyricApplyTime = CACurrentMediaTime()

            if track.lyricText != nil, !hasShownLyric {
                hasShownLyric = true
                subtitleLine.text = "\(track.name) - \(track.artistNames)"
                subtitleLine.setNeedsLayout()
                subtitleLine.refreshMarquee(paused: isMarqueePaused || subtitleLine.isHidden)
            }

            // Stop the title scroll before swapping text: removing the
            // animation after the swap snaps the strip (with its duplicate
            // copy) back in the same frame as the crossfade, flashing a
            // stray line. While it was scrolling, skip the fade entirely.
            let wasScrolling = titleLine.isScrolling
            titleLine.haltMarquee()
            if !wasScrolling, !UIAccessibility.isReduceMotionEnabled {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.22
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                titleLine.layer.add(fade, forKey: "lyric.change")
            }
            titleLine.text = track.lyricText ?? track.name
            titleLine.setNeedsLayout()
            titleLine.refreshMarquee(paused: isMarqueePaused)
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

        /// Each line decides for itself whether anything it scrolls has
        /// changed; a new lyric line restarts only the title line, leaving
        /// an unchanged subtitle mid-scroll.
        private func refreshMarquees() {
            titleLine.refreshMarquee(paused: isMarqueePaused)
            subtitleLine.refreshMarquee(paused: isMarqueePaused || subtitleLine.isHidden)
        }
    }

}
#endif

private struct MiniPlayerCurrentRow: View, Equatable {
    let track: MiniPlayerTrackSnapshot
    let isInline: Bool
    let artworkSize: CGFloat

    var body: some View {
        HStack(spacing: isInline ? 8 : 9) {
            CachedAsyncImage(url: track.picUrl?.resizedImageURL(128))
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: isInline ? 5 : 6, style: .continuous))
                .shadow(color: isInline ? .clear : .black.opacity(0.15), radius: isInline ? 0 : 4, y: isInline ? 0 : 1)

            MiniPlayerMarqueeText(track: track, isInline: isInline)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Lyric line over the name/artist subtitle, each scrolling on its own
/// timeline: a new lyric line restarts only the lyric row, never the
/// subtitle's marquee. The subtitle latches to "name - artist" once the
/// track has shown a lyric, so empty/interlude lines don't flip it back
/// to artist-only (and restart its scroll) mid-track.
private struct MiniPlayerMarqueeText: View {
    let track: MiniPlayerTrackSnapshot
    let isInline: Bool
    @State private var lyricLatchedTrackID: Int?

    private var showsNameInSubtitle: Bool {
        track.lyricText != nil || lyricLatchedTrackID == track.id
    }

    var body: some View {
        SyncedMarqueePair(
            resetKey: "\(track.id)-lyric-\(track.lyricText ?? track.name)-\(isInline)",
            secondaryResetKey: "\(track.id)-subtitle-\(showsNameInSubtitle)-\(track.name)-\(track.artistNames)-\(isInline)",
            spacing: 0,
            alignment: .leading,
            showsSecondary: !isInline
        ) {
            Text(track.lyricText ?? track.name)
                .font(isInline ? .footnote.weight(.semibold) : .system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        } secondary: {
            // Use primary with alpha instead of `.secondary` so iOS 26 Liquid Glass
            // vibrancy does not delay rendering the artist name after dismissing Now Playing.
            Text(showsNameInSubtitle ? "\(track.name) - \(track.artistNames)" : track.artistNames)
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.62))
                .lineLimit(1)
        }
        .onAppear {
            if track.lyricText != nil { lyricLatchedTrackID = track.id }
        }
        .onChange(of: track.lyricText) { lyric in
            if lyric != nil { lyricLatchedTrackID = track.id }
        }
        .onChange(of: track.id) { _ in
            lyricLatchedTrackID = track.lyricText != nil ? track.id : nil
        }
    }
}

private struct MiniPlayerAdjacentRow: View, Equatable {
    let track: MiniPlayerTrackSnapshot
    let artworkSize: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            CachedAsyncImage(url: track.picUrl?.resizedImageURL(128), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            Text(track.name)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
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
