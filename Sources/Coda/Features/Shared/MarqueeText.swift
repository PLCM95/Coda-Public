import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Horizontally loops overflowing title and optional subtitle lines in sync:
/// both pause for `pauseDuration` (default 3s) before scrolling left; when both
/// overflow, whichever finishes first stops at the leading edge and waits for
/// the other to finish before both pause together for the next cycle.
///
/// Scrolling is driven by `CAKeyframeAnimation` in Core Animation's render
/// server rather than SwiftUI `withAnimation` state mutations, so parent view
/// transitions (such as expanding/shrinking Now Playing album artwork or
/// play/pause scale animations) never cancel an in-flight marquee cycle.
struct SyncedMarqueePair<Primary: View, Secondary: View>: View {
    let resetKey: String
    /// When set, the two rows run independent cycles: each row anchors to
    /// its own reset key and scrolls on its own timeline, so the primary
    /// changing (e.g. a new lyric line every few seconds) never restarts
    /// the secondary's scroll. Nil keeps the original synced behaviour.
    var secondaryResetKey: String? = nil
    var spacing: CGFloat = 1
    var alignment: HorizontalAlignment = .leading
    var showsSecondary: Bool = true
    var pauseDuration: Double = 3.0
    var speed: CGFloat = 28
    var gap: CGFloat = 40
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var containerWidth: CGFloat = 0
    /// Measurements are bound to the reset key they were taken for. After
    /// a key change the row stays static until its own measurement lands,
    /// instead of starting a scroll with the previous text's width and
    /// restarting once the real width arrives.
    @State private var primaryMeasured: MarqueeMeasuredSize?
    @State private var secondaryMeasured: MarqueeMeasuredSize?

    private var secondaryKey: String { secondaryResetKey ?? resetKey }
    private var primarySize: CGSize {
        primaryMeasured?.key == resetKey ? primaryMeasured!.size : .zero
    }
    private var secondarySize: CGSize {
        secondaryMeasured?.key == secondaryKey ? secondaryMeasured!.size : .zero
    }
    @State private var cycleAnchorKey: LoopKey?
    @State private var cycleStartTime: CFTimeInterval = CACurrentMediaTime()
    @State private var secondaryAnchorKey: LoopKey?
    @State private var secondaryStartTime: CFTimeInterval = CACurrentMediaTime()

    private var primaryOverflows: Bool {
        primarySize.width > containerWidth + 1 && containerWidth > 1
    }

    private var secondaryOverflows: Bool {
        showsSecondary && secondarySize.width > containerWidth + 1 && containerWidth > 1
    }

    private struct LoopKey: Equatable {
        let resetKey: String
        let showsSecondary: Bool
        let containerBucket: Int
        let primaryBucket: Int
        let secondaryBucket: Int
        let reduceMotion: Bool
    }

    private var loopKey: LoopKey {
        LoopKey(
            resetKey: resetKey,
            showsSecondary: showsSecondary,
            containerBucket: Int(containerWidth.rounded()),
            primaryBucket: Int(primarySize.width.rounded()),
            secondaryBucket: showsSecondary ? Int(secondarySize.width.rounded()) : 0,
            reduceMotion: reduceMotion
        )
    }

    private var primaryScrollDuration: Double {
        guard primaryOverflows else { return 0 }
        return max(1.0, Double((primarySize.width + gap) / max(speed, 1)))
    }

    private var secondaryScrollDuration: Double {
        guard secondaryOverflows else { return 0 }
        return max(1.0, Double((secondarySize.width + gap) / max(speed, 1)))
    }

    private var totalCycleDuration: Double {
        let longestScroll = max(primaryScrollDuration, secondaryScrollDuration)
        return longestScroll > 0 ? pauseDuration + longestScroll : 0
    }

    private var isIndependent: Bool { secondaryResetKey != nil }

    /// Per-row keys for independent mode: a row restarts only when its own
    /// text/geometry changes, never because the other row changed.
    private var primaryRowKey: LoopKey {
        LoopKey(
            resetKey: resetKey,
            showsSecondary: true,
            containerBucket: Int(containerWidth.rounded()),
            primaryBucket: Int(primarySize.width.rounded()),
            secondaryBucket: 0,
            reduceMotion: reduceMotion
        )
    }

    private var secondaryRowKey: LoopKey {
        LoopKey(
            resetKey: secondaryResetKey ?? resetKey,
            showsSecondary: showsSecondary,
            containerBucket: Int(containerWidth.rounded()),
            primaryBucket: 0,
            secondaryBucket: showsSecondary ? Int(secondarySize.width.rounded()) : 0,
            reduceMotion: reduceMotion
        )
    }

    private func rowCycleDuration(scrollDuration: Double) -> Double {
        scrollDuration > 0 ? pauseDuration + scrollDuration : 0
    }

    var body: some View {
        let primaryStartTime = cycleAnchorKey == (isIndependent ? primaryRowKey : loopKey)
            ? cycleStartTime : CACurrentMediaTime()
        let secondaryStartTime = isIndependent
            ? (secondaryAnchorKey == secondaryRowKey ? secondaryStartTime : CACurrentMediaTime())
            : primaryStartTime
        VStack(alignment: alignment, spacing: spacing) {
            marqueeRow(
                resetKey: resetKey,
                overflows: primaryOverflows,
                measuredSize: primarySize,
                rowScrollDuration: primaryScrollDuration,
                totalDuration: isIndependent
                    ? rowCycleDuration(scrollDuration: primaryScrollDuration)
                    : totalCycleDuration,
                cycleStartTime: primaryStartTime,
                onMeasure: { size, key in
                    guard key == resetKey else { return }
                    updateMeasured(&primaryMeasured, key: key, size: size)
                },
                content: primary
            )

            if showsSecondary {
                marqueeRow(
                    resetKey: secondaryKey,
                    overflows: secondaryOverflows,
                    measuredSize: secondarySize,
                    rowScrollDuration: secondaryScrollDuration,
                    totalDuration: isIndependent
                        ? rowCycleDuration(scrollDuration: secondaryScrollDuration)
                        : totalCycleDuration,
                    cycleStartTime: secondaryStartTime,
                    onMeasure: { size, key in
                        guard key == secondaryKey else { return }
                        updateMeasured(&secondaryMeasured, key: key, size: size)
                    },
                    content: secondary
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { updateContainerWidth(geo.size.width) }
                    .onChange(of: geo.size.width) { updateContainerWidth($0) }
            }
        }
        .onAppear {
            syncCycleAnchor(for: isIndependent ? primaryRowKey : loopKey)
            if isIndependent { syncSecondaryAnchor(for: secondaryRowKey) }
        }
        .onChange(of: loopKey) { newKey in
            if !isIndependent { syncCycleAnchor(for: newKey) }
        }
        .onChange(of: primaryRowKey) { newKey in
            if isIndependent { syncCycleAnchor(for: newKey) }
        }
        .onChange(of: secondaryRowKey) { newKey in
            if isIndependent { syncSecondaryAnchor(for: newKey) }
        }
    }

    @ViewBuilder
    private func marqueeRow<RowContent: View>(
        resetKey: String,
        overflows: Bool,
        measuredSize: CGSize,
        rowScrollDuration: Double,
        totalDuration: Double,
        cycleStartTime: CFTimeInterval,
        onMeasure: @escaping (CGSize, String) -> Void,
        @ViewBuilder content: () -> RowContent
    ) -> some View {
        let frameAlignment = Alignment(horizontal: alignment, vertical: .center)
        // Preserve intrinsic single-line height without forcing the row wider
        // than its container.
        content()
            .lineLimit(1)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .background {
                content()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .background {
                        // Key and size travel together through layout, so a
                        // measurement can never be paired with the wrong
                        // text — including a same-size swap, where geometry
                        // alone would not change.
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: MarqueeMeasurePreferenceKey.self,
                                            value: MarqueeMeasuredSize(key: resetKey, size: geo.size))
                        }
                    }
            }
            .overlay(alignment: frameAlignment) {
                if overflows && !reduceMotion && containerWidth > 1 && totalDuration > 0 {
                    let rowHeight = max(measuredSize.height, 16)
                    let spec = MarqueeAnimationSpec(
                        resetKey: resetKey,
                        containerWidth: containerWidth,
                        rowHeight: rowHeight,
                        contentWidth: measuredSize.width,
                        gap: gap,
                        pauseDuration: pauseDuration,
                        rowScrollDuration: rowScrollDuration,
                        totalDuration: totalDuration,
                        cycleStartTime: cycleStartTime
                    )
                    MarqueeStripHost(spec: spec, colorScheme: colorScheme) {
                        HStack(spacing: gap) {
                            // Only the first copy is reachable: the loop
                            // duplicate must not double VoiceOver elements
                            // or focusable controls (e.g. artist links on
                            // the Now Playing page, whose first copy stays
                            // tappable as before).
                            content().lineLimit(1).fixedSize(horizontal: true, vertical: true)
                            content().lineLimit(1).fixedSize(horizontal: true, vertical: true)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(width: containerWidth, height: rowHeight, alignment: .leading)
                } else {
                    content()
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: frameAlignment)
                }
            }
            .onPreferenceChange(MarqueeMeasurePreferenceKey.self) { measured in
                if let measured { onMeasure(measured.size, measured.key) }
            }
    }

    private func syncCycleAnchor(for key: LoopKey) {
        guard cycleAnchorKey != key else { return }
        cycleAnchorKey = key
        cycleStartTime = CACurrentMediaTime()
    }

    private func syncSecondaryAnchor(for key: LoopKey) {
        guard secondaryAnchorKey != key else { return }
        secondaryAnchorKey = key
        secondaryStartTime = CACurrentMediaTime()
    }

    private func updateContainerWidth(_ width: CGFloat) {
        if abs(width - containerWidth) > 0.5 {
            containerWidth = width
        }
    }

    private func updateMeasured(_ target: inout MarqueeMeasuredSize?, key: String, size: CGSize) {
        if let current = target, current.key == key,
           abs(size.width - current.size.width) <= 0.5,
           abs(size.height - current.size.height) <= 0.5 {
            return
        }
        target = MarqueeMeasuredSize(key: key, size: size)
    }
}

/// One row's intrinsic size, tagged with the reset key it belongs to.
private struct MarqueeMeasuredSize: Equatable {
    let key: String
    let size: CGSize
}

private struct MarqueeMeasurePreferenceKey: PreferenceKey {
    static let defaultValue: MarqueeMeasuredSize? = nil
    static func reduce(value: inout MarqueeMeasuredSize?, nextValue: () -> MarqueeMeasuredSize?) {
        if let next = nextValue() { value = next }
    }
}

private struct MarqueeAnimationSpec: Equatable {
    let resetKey: String
    let containerWidth: CGFloat
    let rowHeight: CGFloat
    let contentWidth: CGFloat
    let gap: CGFloat
    let pauseDuration: Double
    let rowScrollDuration: Double
    let totalDuration: Double
    let cycleStartTime: CFTimeInterval

    var distance: CGFloat { contentWidth + gap }
    var stripWidth: CGFloat { contentWidth * 2 + gap }

    /// Compares animation-defining geometry in rounded points so sub-pixel jitter
    /// during parent scale/offset transitions does not restart the CA animation.
    func matchesTimeline(of other: Self) -> Bool {
        resetKey == other.resetKey
            && Int(containerWidth.rounded()) == Int(other.containerWidth.rounded())
            && Int(contentWidth.rounded()) == Int(other.contentWidth.rounded())
            && Int(gap.rounded()) == Int(other.gap.rounded())
            && abs(pauseDuration - other.pauseDuration) < 0.01
            && abs(rowScrollDuration - other.rowScrollDuration) < 0.01
            && abs(totalDuration - other.totalDuration) < 0.01
    }
}

private enum MarqueeCoreAnimationBuilder {
    static let scrollKey = "coda.marquee.scroll"
    static let maskKey = "coda.marquee.mask"

    static func apply(spec: MarqueeAnimationSpec, to stripLayer: CALayer, maskLayer: CAGradientLayer) {
        guard spec.totalDuration > 0, spec.rowScrollDuration > 0, spec.containerWidth > 1 else {
            stripLayer.removeAnimation(forKey: scrollKey)
            maskLayer.removeAnimation(forKey: maskKey)
            return
        }

        let now = CACurrentMediaTime()
        let elapsed = max(0, (now - spec.cycleStartTime).truncatingRemainder(dividingBy: spec.totalDuration))

        let pauseEnd = min(0.99, max(0.0, spec.pauseDuration / spec.totalDuration))
        let scrollEnd = min(1.0, max(pauseEnd + 0.001, (spec.pauseDuration + spec.rowScrollDuration) / spec.totalDuration))
        let waitsAtEnd = scrollEnd < 0.999

        let scroll = CAKeyframeAnimation(keyPath: "transform.translation.x")
        if waitsAtEnd {
            scroll.values = [0, 0, -spec.distance, -spec.distance]
            scroll.keyTimes = [0, NSNumber(value: pauseEnd), NSNumber(value: scrollEnd), 1]
            scroll.timingFunctions = [
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .linear)
            ]
        } else {
            scroll.values = [0, 0, -spec.distance]
            scroll.keyTimes = [0, NSNumber(value: pauseEnd), 1]
            scroll.timingFunctions = [
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .linear)
            ]
        }
        scroll.duration = spec.totalDuration
        scroll.repeatCount = .infinity
        scroll.isRemovedOnCompletion = false
        scroll.beginTime = stripLayer.convertTime(now, from: nil) - elapsed
        stripLayer.add(scroll, forKey: scrollKey)

        let leadingFade = Double(min(0.06, 10 / max(spec.containerWidth, 1)))
        let trailingStop = Double(max(0.08, 1 - min(0.10, 16 / max(spec.containerWidth, 1))))
        let ramp = min(0.18 / spec.totalDuration, (scrollEnd - pauseEnd) * 0.2)

        let restLocations: [NSNumber] = [0, 0, NSNumber(value: trailingStop), 1]
        let activeLocations: [NSNumber] = [0, NSNumber(value: leadingFade), NSNumber(value: trailingStop), 1]
        maskLayer.locations = restLocations

        let maskAnim = CAKeyframeAnimation(keyPath: "locations")
        if waitsAtEnd {
            maskAnim.values = [
                restLocations,
                restLocations,
                activeLocations,
                activeLocations,
                restLocations,
                restLocations
            ]
            maskAnim.keyTimes = [
                0,
                NSNumber(value: pauseEnd),
                NSNumber(value: min(scrollEnd, pauseEnd + ramp)),
                NSNumber(value: max(pauseEnd, scrollEnd - ramp)),
                NSNumber(value: scrollEnd),
                1
            ]
        } else {
            maskAnim.values = [
                restLocations,
                restLocations,
                activeLocations,
                activeLocations,
                restLocations
            ]
            maskAnim.keyTimes = [
                0,
                NSNumber(value: pauseEnd),
                NSNumber(value: min(1.0, pauseEnd + ramp)),
                NSNumber(value: max(pauseEnd, 1.0 - ramp)),
                1
            ]
        }
        maskAnim.duration = spec.totalDuration
        maskAnim.repeatCount = .infinity
        maskAnim.isRemovedOnCompletion = false
        maskAnim.beginTime = maskLayer.convertTime(now, from: nil) - elapsed
        maskLayer.add(maskAnim, forKey: maskKey)
    }
}

#if os(iOS)
private struct MarqueeStripHost<Content: View>: UIViewRepresentable {
    let spec: MarqueeAnimationSpec
    let colorScheme: ColorScheme
    let content: Content

    init(spec: MarqueeAnimationSpec, colorScheme: ColorScheme, @ViewBuilder content: () -> Content) {
        self.spec = spec
        self.colorScheme = colorScheme
        self.content = content()
    }

    func makeUIView(context: Context) -> ClipView {
        ClipView(rootView: AnyView(content.environment(\.colorScheme, colorScheme)))
    }

    func updateUIView(_ uiView: ClipView, context: Context) {
        uiView.update(
            spec: spec,
            rootView: AnyView(content.environment(\.colorScheme, colorScheme))
        )
    }

    final class ClipView: UIView {
        private let stripView = UIView()
        private let hosting: UIHostingController<AnyView>
        private let maskLayer = CAGradientLayer()
        private var appliedSpec: MarqueeAnimationSpec?
        private var foregroundObserver: NSObjectProtocol?

        init(rootView: AnyView) {
            self.hosting = UIHostingController(rootView: rootView)
            super.init(frame: .zero)
            backgroundColor = .clear
            clipsToBounds = true

            if #available(iOS 16.4, *) {
                hosting.safeAreaRegions = []
            }
            hosting.view.backgroundColor = .clear
            hosting.view.translatesAutoresizingMaskIntoConstraints = true

            stripView.backgroundColor = .clear
            addSubview(stripView)
            stripView.addSubview(hosting.view)

            maskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            maskLayer.endPoint = CGPoint(x: 1, y: 0.5)
            maskLayer.colors = [
                UIColor.clear.cgColor,
                UIColor.black.cgColor,
                UIColor.black.cgColor,
                UIColor.clear.cgColor
            ]
            layer.mask = maskLayer

            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.ensureAnimationInstalled(force: true)
            }
        }

        deinit {
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                ensureAnimationInstalled(force: false)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            maskLayer.frame = bounds
            if let spec = appliedSpec {
                let h = max(bounds.height, spec.rowHeight)
                let frame = CGRect(x: 0, y: 0, width: ceil(spec.stripWidth), height: h)
                if stripView.bounds.size != frame.size {
                    stripView.bounds = CGRect(origin: .zero, size: frame.size)
                    stripView.center = CGPoint(x: frame.width / 2, y: h / 2)
                }
                if hosting.view.frame != frame {
                    hosting.view.frame = frame
                }
            }
            CATransaction.commit()
            if window != nil {
                ensureAnimationInstalled(force: false)
            }
        }

        func update(spec: MarqueeAnimationSpec, rootView: AnyView) {
            hosting.rootView = rootView
            let timelineChanged = appliedSpec.map { !$0.matchesTimeline(of: spec) } ?? true
            appliedSpec = spec
            setNeedsLayout()
            if window != nil {
                ensureAnimationInstalled(force: timelineChanged)
            }
        }

        private func ensureAnimationInstalled(force: Bool) {
            guard let spec = appliedSpec else { return }
            let missingAnimation = stripView.layer.animation(forKey: MarqueeCoreAnimationBuilder.scrollKey) == nil
                || maskLayer.animation(forKey: MarqueeCoreAnimationBuilder.maskKey) == nil
            guard force || missingAnimation else { return }
            MarqueeCoreAnimationBuilder.apply(spec: spec, to: stripView.layer, maskLayer: maskLayer)
        }
    }
}
#elseif os(macOS)
private struct MarqueeStripHost<Content: View>: NSViewRepresentable {
    let spec: MarqueeAnimationSpec
    let colorScheme: ColorScheme
    let content: Content

    init(spec: MarqueeAnimationSpec, colorScheme: ColorScheme, @ViewBuilder content: () -> Content) {
        self.spec = spec
        self.colorScheme = colorScheme
        self.content = content()
    }

    func makeNSView(context: Context) -> ClipNSView {
        ClipNSView(rootView: AnyView(content.environment(\.colorScheme, colorScheme)))
    }

    func updateNSView(_ nsView: ClipNSView, context: Context) {
        nsView.update(
            spec: spec,
            rootView: AnyView(content.environment(\.colorScheme, colorScheme))
        )
    }

    final class ClipNSView: NSView {
        private let stripView = NSView()
        private let hosting: NSHostingView<AnyView>
        private let maskLayer = CAGradientLayer()
        private var appliedSpec: MarqueeAnimationSpec?

        override var isFlipped: Bool { true }

        init(rootView: AnyView) {
            self.hosting = NSHostingView(rootView: rootView)
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true

            stripView.wantsLayer = true
            addSubview(stripView)
            stripView.addSubview(hosting)

            maskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            maskLayer.endPoint = CGPoint(x: 1, y: 0.5)
            maskLayer.colors = [
                NSColor.clear.cgColor,
                NSColor.black.cgColor,
                NSColor.black.cgColor,
                NSColor.clear.cgColor
            ]
            layer?.mask = maskLayer
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                ensureAnimationInstalled(force: false)
            }
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            maskLayer.frame = bounds
            if let spec = appliedSpec {
                let h = max(bounds.height, spec.rowHeight)
                let frame = CGRect(x: 0, y: 0, width: ceil(spec.stripWidth), height: h)
                if stripView.frame != frame { stripView.frame = frame }
                if hosting.frame != frame { hosting.frame = frame }
            }
            CATransaction.commit()
            if window != nil {
                ensureAnimationInstalled(force: false)
            }
        }

        func update(spec: MarqueeAnimationSpec, rootView: AnyView) {
            hosting.rootView = rootView
            let timelineChanged = appliedSpec.map { !$0.matchesTimeline(of: spec) } ?? true
            appliedSpec = spec
            needsLayout = true
            if window != nil {
                ensureAnimationInstalled(force: timelineChanged)
            }
        }

        private func ensureAnimationInstalled(force: Bool) {
            guard let spec = appliedSpec, let stripLayer = stripView.layer else { return }
            let missingAnimation = stripLayer.animation(forKey: MarqueeCoreAnimationBuilder.scrollKey) == nil
                || maskLayer.animation(forKey: MarqueeCoreAnimationBuilder.maskKey) == nil
            guard force || missingAnimation else { return }
            MarqueeCoreAnimationBuilder.apply(spec: spec, to: stripLayer, maskLayer: maskLayer)
        }
    }
}
#endif
