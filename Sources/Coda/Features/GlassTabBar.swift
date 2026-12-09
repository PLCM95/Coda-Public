import SwiftUI

enum IOSTab: Hashable {
    case home, explore, library, search
}

extension IOSTab {
    /// Bottom navigation order shared by iPhone and compact windows.
    static let barItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .explore, title: "探索", icon: "safari"),
        .init(tab: .library, title: "音乐库", icon: NavigationSymbol.library),
        .init(tab: .search, title: "搜索", icon: "magnifyingglass"),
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
    #if os(macOS)
    // Playback needs more room for two columns than browsing with a sidebar.
    static let singleColumnPlayerWidth: CGFloat = 1180
    #endif
    static let minimumWidth: CGFloat = 360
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

    @Environment(\.colorScheme) private var colorScheme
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
                    .frame(width: cellW - 8, height: contentHeight)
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
        let isSelected = selection == item.tab
        return VStack(spacing: 3) {
            Group {
                if item.icon == NavigationSymbol.library {
                    LibraryStackIcon().frame(width: 26, height: 26)
                } else {
                    Image(systemName: item.icon)
                        .font(.system(size: 23, weight: .semibold))
                        .symbolVariant(.fill)
                }
            }
            Text(item.title)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(isSelected
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// The sliding indicator — a bar-height capsule with Telegram's faint tint.
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.10)
                  : Color.black.opacity(0.075))
    }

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

/// Shared floating glass material for the tab capsule.
struct LegacyTabSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FloatingGlassSurface(shape: Capsule()))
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
    let presentation: Presentation

    var body: some View {
        playerBarSurface
            .simultaneousGesture(verticalExpandGesture)
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            content
                .blocksTouchPassThrough(in: Capsule())
                .modifier(FloatingGlassSurface(shape: Capsule()))
        } else {
            content
        }
    }

    // Cover, type, control sizes and spacing follow MeloX's iOS mini player.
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
                                      width: controlSize, tint: PlayerControlAppearance.barTint, height: controlSize, disabled: player.isFMMode,
                                      action: player.previous)
                    .transition(.identity)
            }

            PlayerPlayPauseButton(isPlaying: player.isPlaying, isLoading: player.showsPlaybackLoading,
                                  size: controlIconSize, width: controlSize, tint: PlayerControlAppearance.barTint,
                                  height: controlSize, action: player.togglePlayPause)

            if !presentation.isInline {
                PlayerTransportButton(icon: "forward.fill", label: "下一首", size: controlIconSize,
                                      width: controlSize, tint: PlayerControlAppearance.barTint, height: controlSize, action: player.next)
                    .transition(.identity)
            }
        }
        .padding(.leading, presentation.isInline ? 15 : 16)
        .padding(.trailing, presentation.isInline ? 8 : 20)
        .padding(.vertical, presentation.isInline ? 3 : 6)
        .frame(maxWidth: .infinity)
        .animation(nil, value: presentation.isInline)
    }

    private var currentTrackSnapshot: MiniPlayerTrackSnapshot {
        MiniPlayerTrackSnapshot(
            id: player.currentTrack?.id ?? 0,
            name: player.currentTrack?.name ?? String(localized: "未在播放"),
            artistNames: player.currentTrack?.artistNames ?? "Coda",
            picUrl: player.currentTrack?.album.picUrl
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
        presentation.isInline ? 24 : 32
    }

    /// 32pt hit area with a 17pt symbol so controls sit comfortably inside the capsule radius.
    private let controlSize: CGFloat = 32
    private let controlIconSize: CGFloat = 17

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

    init(id: Int, name: String, artistNames: String, picUrl: String?) {
        self.id = id
        self.name = name
        self.artistNames = artistNames
        self.picUrl = picUrl
    }

    init(track: Track) {
        self.id = track.id
        self.name = track.name
        self.artistNames = track.artistNames
        self.picUrl = track.album.picUrl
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
            .frame(height: max(artworkSize, 28))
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

    private final class SlotView: UIView {
        private let allowsMarquee: Bool
        private let imageView = UIImageView()
        private let titleClip = UIView()
        private let titleLabel = UILabel()
        private let duplicateLabel = UILabel()
        private let marqueeStrip = UIView()
        private var imageTask: Task<Void, Never>?
        private var loadedURL: URL?
        private var currentArtworkSize: CGFloat = 24
        private var marqueeWorkItem: DispatchWorkItem?
        private var isMarqueePaused = false
        private var lastLaidOutClipWidth: CGFloat = 0
        private let marqueeGap: CGFloat = 32

        init(allowsMarquee: Bool) {
            self.allowsMarquee = allowsMarquee
            super.init(frame: .zero)
            backgroundColor = .clear

            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerRadius = 5
            imageView.layer.cornerCurve = .continuous
            imageView.backgroundColor = UIColor.label.withAlphaComponent(0.08)
            addSubview(imageView)

            titleClip.backgroundColor = .clear
            titleClip.clipsToBounds = true
            addSubview(titleClip)

            marqueeStrip.backgroundColor = .clear
            titleClip.addSubview(marqueeStrip)

            let baseFont = UIFont.preferredFont(forTextStyle: .footnote)
            let semiboldFont = UIFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold)
            for label in [titleLabel, duplicateLabel] {
                label.font = semiboldFont
                label.textColor = .label
                label.numberOfLines = 1
                label.lineBreakMode = .byClipping
                marqueeStrip.addSubview(label)
            }
            duplicateLabel.isHidden = true
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = currentArtworkSize
            imageView.frame = CGRect(x: 0, y: (bounds.height - size) / 2, width: size, height: size)
            let textX = size + 8
            let textW = max(0, bounds.width - textX)
            titleClip.frame = CGRect(x: textX, y: 0, width: textW, height: bounds.height)
            let clipWidthChanged = abs(textW - lastLaidOutClipWidth) > 0.5
            lastLaidOutClipWidth = textW
            layoutMarqueeContent()
            if clipWidthChanged {
                scheduleMarqueeIfNeeded()
            }
        }

        func configure(track: MiniPlayerTrackSnapshot, artworkSize: CGFloat) {
            currentArtworkSize = artworkSize
            titleLabel.text = track.name
            duplicateLabel.text = track.name
            setNeedsLayout()
            layoutIfNeeded()
            scheduleMarqueeIfNeeded()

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
            titleLabel.text = track.name
            duplicateLabel.text = track.name
            isMarqueePaused = false
            setNeedsLayout()
            layoutIfNeeded()
            scheduleMarqueeIfNeeded()
        }

        func pauseMarquee() {
            isMarqueePaused = true
            marqueeWorkItem?.cancel()
            marqueeStrip.layer.removeAnimation(forKey: "marquee")
        }

        func resumeMarquee() {
            isMarqueePaused = false
            scheduleMarqueeIfNeeded()
        }

        private func layoutMarqueeContent() {
            let clipW = titleClip.bounds.width
            let h = titleClip.bounds.height
            let textSize = titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: h))
            let textW = ceil(textSize.width)
            let overflows = allowsMarquee && clipW > 0 && textW > clipW + 1
            titleLabel.frame = CGRect(x: 0, y: 0, width: max(textW, clipW), height: h)
            duplicateLabel.isHidden = !overflows
            if overflows {
                duplicateLabel.frame = CGRect(x: textW + marqueeGap, y: 0, width: textW, height: h)
                marqueeStrip.frame = CGRect(x: 0, y: 0, width: textW * 2 + marqueeGap, height: h)
            } else {
                marqueeStrip.frame = CGRect(x: 0, y: 0, width: clipW, height: h)
                marqueeWorkItem?.cancel()
                marqueeWorkItem = nil
                marqueeStrip.layer.removeAnimation(forKey: "marquee")
            }
        }

        private func scheduleMarqueeIfNeeded() {
            marqueeWorkItem?.cancel()
            marqueeWorkItem = nil
            marqueeStrip.layer.removeAnimation(forKey: "marquee")
            let clipW = titleClip.bounds.width
            guard allowsMarquee, !isMarqueePaused, clipW > 0 else { return }
            let textW = ceil(titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: titleClip.bounds.height)).width)
            guard textW > clipW + 1 else { return }
            let distance = textW + marqueeGap
            let scrollDuration = Double(distance) / 28.0
            let pauseDuration = 3.0
            let totalDuration = pauseDuration + scrollDuration

            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isMarqueePaused else { return }
                let liveClipW = self.titleClip.bounds.width
                let liveTextW = ceil(self.titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: self.titleClip.bounds.height)).width)
                guard liveClipW > 0, liveTextW > liveClipW + 1 else {
                    self.marqueeStrip.layer.removeAnimation(forKey: "marquee")
                    return
                }
                let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
                anim.values = [0, 0, -distance]
                anim.keyTimes = [0, NSNumber(value: pauseDuration / totalDuration), 1]
                anim.duration = totalDuration
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                self.marqueeStrip.layer.add(anim, forKey: "marquee")
            }
            marqueeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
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

            SyncedMarqueePair(
                resetKey: "\(track.id)-\(track.name)-\(track.artistNames)-\(isInline)",
                spacing: 0,
                alignment: .leading,
                showsSecondary: !isInline
            ) {
                Text(track.name)
                    .font(isInline ? .footnote.weight(.semibold) : .system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } secondary: {
                // Use primary with alpha instead of `.secondary` so iOS 26 Liquid Glass
                // vibrancy does not delay rendering the artist name after dismissing Now Playing.
                Text(track.artistNames)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
    static let trailing: [LandscapeShortcut] = [.library(.cloud), .library(.recents), .library(.downloaded), .library(.collections)]

    var icon: String {
        switch self {
        case .tab(.home): return "house"
        case .tab(.explore): return "safari"
        case .tab(.library): return NavigationSymbol.library
        case .tab(.search): return "magnifyingglass"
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
        case .library(.cloud): return String(localized: "云盘")
        case .library(.recents): return String(localized: "最近")
        case .library(.downloaded): return String(localized: "下载")
        default: return String(localized: "收藏")
        }
    }
}


/// The iPhone's landscape chrome: round shortcuts on both sides of the mini player,
/// in place of the tab bar. Laid out against the whole screen, so it sits the same
/// over Cover Flow and over ordinary pages.
struct LandscapeChromeBar: View {
    static let height: CGFloat = 52
    static let bottomInset: CGFloat = 12
    /// Clears the notch and the rounded corners on either side.
    static let sideInset: CGFloat = 52
    /// What pages keep clear above the screen's bottom edge.
    static let clearance: CGFloat = height + bottomInset

    var current: LandscapeShortcut?
    var transitionNamespace: Namespace.ID? = nil
    let onSelect: (LandscapeShortcut) -> Void

    private let side: CGFloat = 44

    var body: some View {
        HStack(spacing: 10) {
            shortcuts(LandscapeShortcut.leading)
            IOSMiniPlayerBar(presentation: .legacyOverlay)
                .frame(maxWidth: 440)
                .modifier(TransitionSource(namespace: transitionNamespace))
            shortcuts(LandscapeShortcut.trailing)
        }
        .frame(height: Self.height)
        .padding(.horizontal, Self.sideInset)
        .padding(.bottom, Self.bottomInset)
    }

    private func shortcuts(_ items: [LandscapeShortcut]) -> some View {
        HStack(spacing: 8) {
            ForEach(items, id: \.self) { item in
                let isCurrent = item == current
                Button { onSelect(item) } label: {
                    NavigationIcon(name: item.icon)
                        .frame(width: item.iconSize, height: item.iconSize)
                        .font(.system(size: item.iconSize, weight: .semibold))
                        .foregroundStyle(isCurrent ? Theme.accent : .primary)
                        .frame(width: side, height: side)
                        .compatGlass(interactive: true, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
    }

    private struct TransitionSource: ViewModifier {
        let namespace: Namespace.ID?
        func body(content: Content) -> some View {
            #if os(iOS)
            if let namespace { content.nowPlayingTransitionSource(in: namespace) } else { content }
            #else
            content
            #endif
        }
    }
}
