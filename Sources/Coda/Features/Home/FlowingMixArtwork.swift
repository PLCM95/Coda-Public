import Combine
import QuartzCore
import SwiftUI

/// Soft flowing color, in the platform's tones.
///
/// The color clouds are blurred once into tiny bitmaps that every card of the
/// platform shares. Core Animation then only moves them, at a reduced frame rate
/// and in the render server: no timer, no per-frame blur, nothing for SwiftUI to
/// lay out. Without motion the clouds rest where the design places them.
struct FlowingMixArtwork: View {
    let provider: MusicProvider
    let variant: Int
    /// Smaller cards keep the featured card's proportions.
    var size = CGSize(width: FeaturedCard.width, height: FeaturedCard.height)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isMainTabVisible) private var isMainTabVisible

    var body: some View {
        let palette = provider.palette
        ZStack {
            LinearGradient(colors: [palette[1], palette[3]], startPoint: .top, endPoint: .bottom)
            MixClouds(provider: provider, variant: variant % 2, reduceMotion: reduceMotion, isPageVisible: isMainTabVisible)
            LinearGradient(stops: [.init(color: palette[0].opacity(0), location: 0.5), .init(color: palette[2].opacity(0.55), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }
}

private struct MixClouds: PlatformViewRepresentable {
    let provider: MusicProvider
    let variant: Int
    let reduceMotion: Bool
    let isPageVisible: Bool

    #if os(macOS)
    func makeNSView(context: Context) -> MixCloudsView { MixCloudsView() }
    func updateNSView(_ view: MixCloudsView, context: Context) { update(view) }
    #else
    func makeUIView(context: Context) -> MixCloudsView { MixCloudsView() }
    func updateUIView(_ view: MixCloudsView, context: Context) { update(view) }
    #endif

    private func update(_ view: MixCloudsView) {
        view.update(provider: provider, variant: variant, reduceMotion: reduceMotion, isPageVisible: isPageVisible)
    }
}

/// One blurred ellipse of the artwork and how far it drifts from its place.
private struct MixCloud {
    let color: Int
    let opacity: Double
    let size: CGSize
    let blur: CGFloat
    /// Offset from the card's center, for the unmirrored variant.
    let offset: CGPoint
    let degrees: CGFloat
    let drift: CGSize
    let swing: CGFloat
    /// Seconds from one end of the drift to the other. Unequal axes make the
    /// path wander instead of retracing a line.
    let seconds: (x: Double, y: Double, swing: Double)

    static let all: [MixCloud] = {
        let width = FeaturedCard.width, height = FeaturedCard.height
        return [
            MixCloud(color: 0, opacity: 1, size: CGSize(width: width * 1.1, height: height * 0.26), blur: 26,
                     offset: CGPoint(x: -width * 0.22, y: -height * 0.24), degrees: 28,
                     drift: CGSize(width: 52, height: 34), swing: 16, seconds: (7.5, 6.1, 9.7)),
            MixCloud(color: 3, opacity: 0.9, size: CGSize(width: width * 0.8, height: height * 0.3), blur: 24,
                     offset: CGPoint(x: -width * 0.25, y: -height * 0.02), degrees: -18,
                     drift: CGSize(width: 64, height: 40), swing: 20, seconds: (8.3, 6.7, 10.9)),
            MixCloud(color: 2, opacity: 1, size: CGSize(width: width * 0.5, height: height * 0.11), blur: 16,
                     offset: CGPoint(x: width * 0.16, y: -height * 0.06), degrees: -14,
                     drift: CGSize(width: 58, height: 46), swing: 28, seconds: (6.7, 7.9, 8.9)),
            MixCloud(color: 0, opacity: 0.85, size: CGSize(width: width * 0.95, height: height * 0.12), blur: 24,
                     offset: CGPoint(x: width * 0.02, y: height * 0.17), degrees: -24,
                     drift: CGSize(width: 60, height: 38), swing: 18, seconds: (9.1, 7.1, 10.1)),
        ]
    }()

    /// Wide enough for the blur to fade out completely.
    var bounds: CGRect {
        CGRect(x: 0, y: 0, width: size.width + blur * 6, height: size.height + blur * 6)
    }

    @MainActor private static var images: [MusicProvider: [CGImage?]] = [:]

    /// A quarter pixel per point is plenty for edges this soft.
    @MainActor
    static func images(of provider: MusicProvider) -> [CGImage?] {
        if let images = images[provider] { return images }
        let palette = provider.palette
        let rendered = all.map { cloud in
            let renderer = ImageRenderer(
                content: Ellipse().fill(palette[cloud.color].opacity(cloud.opacity))
                    .frame(width: cloud.size.width, height: cloud.size.height)
                    .blur(radius: cloud.blur)
                    .frame(width: cloud.bounds.width, height: cloud.bounds.height))
            renderer.scale = 0.25
            return renderer.cgImage
        }
        images[provider] = rendered
        return rendered
    }
}

private final class MixCloudsView: PlatformView {
    private let canvas = CALayer()
    private var clouds: [CALayer] = []
    private var provider: MusicProvider?
    private var variant = 0
    private var reduceMotion = false
    private var isPageVisible = true
    private var flowing = false
    private var observers: Set<AnyCancellable> = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        wantsLayer = true
        #else
        isUserInteractionEnabled = false
        #endif
        canvas.masksToBounds = true
        for cloud in MixCloud.all {
            let layer = CALayer()
            layer.bounds = cloud.bounds
            layer.contentsGravity = .resize
            layer.magnificationFilter = .linear
            canvas.addSublayer(layer)
            clouds.append(layer)
        }
        // `NSView.layer` is optional; `UIView.layer` is not.
        let host: CALayer? = layer
        host?.addSublayer(canvas)
        // Nothing moves while the cards cannot be seen. A paused clock keeps
        // every cloud in place, so resuming never jumps. The published values
        // arrive before they are stored, hence the main queue.
        MainWindowVisibility.shared.$isVisible.removeDuplicates().map { _ in }
            .merge(with: MainWindowVisibility.shared.$isActive.removeDuplicates().map { _ in },
                   PlayerService.shared.$showNowPlaying.removeDuplicates().map { _ in },
                   NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.updateFlow() } }
            .store(in: &observers)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(provider: MusicProvider, variant: Int, reduceMotion: Bool, isPageVisible: Bool) {
        let artworkChanged = provider != self.provider || variant != self.variant
        let visibilityChanged = isPageVisible != self.isPageVisible
        guard artworkChanged || reduceMotion != self.reduceMotion || visibilityChanged else { return }
        self.reduceMotion = reduceMotion
        self.isPageVisible = isPageVisible
        if artworkChanged {
            self.provider = provider
            self.variant = variant
            let images = MixCloud.images(of: provider)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (layer, image) in zip(clouds, images) { layer.contents = image }
            CATransaction.commit()
            placeClouds()
            stopFlow()
        }
        updateFlow()
    }

    #if os(macOS)
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); placeClouds() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); windowChanged() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); placeClouds() }
    override func didMoveToWindow() { super.didMoveToWindow(); windowChanged() }
    #endif

    /// Leaving the window may drop the animations, so they start anew.
    private func windowChanged() {
        stopFlow()
        updateFlow()
    }

    private func placeClouds() {
        let flip: CGFloat = variant == 0 ? 1 : -1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Independent of the canvas clock: bounds and position carry no animation.
        // The clouds keep the featured card's coordinates; the canvas scales them.
        let design = CGRect(x: 0, y: 0, width: FeaturedCard.width, height: FeaturedCard.height)
        let scale = max(bounds.width / design.width, bounds.height / design.height)
        canvas.bounds = design
        canvas.position = CGPoint(x: bounds.midX, y: bounds.midY)
        canvas.transform = CATransform3DMakeScale(scale, scale, 1)
        for (cloud, layer) in zip(MixCloud.all, clouds) {
            layer.position = CGPoint(x: design.midX + cloud.offset.x * flip, y: design.midY + cloud.offset.y)
            layer.transform = CATransform3DMakeRotation(cloud.degrees * flip * .pi / 180, 0, 0, 1)
        }
        CATransaction.commit()
    }

    // MARK: - Flow

    private func updateFlow() {
        guard provider != nil, window != nil, !reduceMotion, !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            stopFlow()
            return
        }
        let paused = !isPageVisible || !MainWindowVisibility.shared.isVisible
            || !MainWindowVisibility.shared.isActive || PlayerService.shared.showNowPlaying
        if !flowing {
            guard !paused else { return }
            startFlow()
        }
        setPaused(paused)
    }

    private func stopFlow() {
        guard flowing else { return }
        flowing = false
        for layer in clouds { layer.removeAllAnimations() }
        setPaused(false)
    }

    private func startFlow() {
        flowing = true
        // Phases follow the clock: a card scrolled away and back carries on.
        // Each card has its own, so neighbours do not move in step.
        let seed = Double((provider.flatMap { MusicProvider.allCases.firstIndex(of: $0) } ?? 0) * 2 + variant) * 3.7
        let now = CACurrentMediaTime() + seed
        for (index, (cloud, layer)) in zip(MixCloud.all, clouds).enumerated() {
            let shift = Double(index) * 2.3
            add("position.x", amount: cloud.drift.width, seconds: cloud.seconds.x, phase: now + shift, to: layer)
            add("position.y", amount: cloud.drift.height, seconds: cloud.seconds.y, phase: now + shift * 1.7, to: layer)
            add("transform.rotation.z", amount: cloud.swing * .pi / 180, seconds: cloud.seconds.swing,
                phase: now + shift * 0.6, to: layer)
        }
    }

    /// Swings the key path `amount` to either side of the cloud's own place.
    private func add(_ keyPath: String, amount: CGFloat, seconds: Double, phase: Double, to layer: CALayer) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.isAdditive = true
        animation.fromValue = -amount
        animation.toValue = amount
        animation.duration = seconds
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.timeOffset = phase.truncatingRemainder(dividingBy: seconds * 2)
        animation.isRemovedOnCompletion = false
        // Colors this soft look continuous well below the display's rate.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
        layer.add(animation, forKey: keyPath)
    }

    private func setPaused(_ paused: Bool) {
        guard paused != (canvas.speed == 0) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if paused {
            let time = canvas.convertTime(CACurrentMediaTime(), from: nil)
            canvas.speed = 0
            canvas.timeOffset = time
        } else {
            let pausedTime = canvas.timeOffset
            canvas.speed = 1
            canvas.timeOffset = 0
            canvas.beginTime = 0
            canvas.beginTime = canvas.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
        }
        CATransaction.commit()
    }
}
