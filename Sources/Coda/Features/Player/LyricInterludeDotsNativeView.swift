#if os(iOS)
import QuartzCore
import SwiftUI
import UIKit

/// Native interlude dots: three CALayers driven by a CADisplayLink, so
/// the per-frame work never re-runs a SwiftUI body (beta3's shape).
/// Mounted by the lyrics column as an overlay above the upcoming row,
/// exactly where the SwiftUI dots sat; layout and the 0.57 anchor are
/// untouched. Timing constants are beta3's verified motion profile:
/// fill lead-in 1.0s, fill 0.8s, stagger 0.06s, inactive opacity 0.1,
/// cue lead 1.8s, cue peak scale 1.2 over 1.0s, cue fade 0.3s,
/// terminal scale 0.2 over 0.5s, breath scale 0.9–1.2 after a 0.2s
/// delay ramping in over 0.4s, all three dots swelling in sync on a
/// shared clock (only the fill lighting is staggered). Dot size keeps the column's existing
/// fontSize proportion (beta3's 12pt dot / 8pt margin at its own font
/// scale), so the on-screen size sun approved does not change.
struct LyricInterludeDotsNativeView: UIViewRepresentable {
    let window: LyricInterludeWindow
    let fontSize: CGFloat
    let suppressedUntil: TimeInterval
    let playing: Bool
    let reduceMotion: Bool

    func makeUIView(context: Context) -> DotsView {
        let view = DotsView()
        update(view)
        return view
    }

    func updateUIView(_ view: DotsView, context: Context) {
        update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DotsView,
                      context: Context) -> CGSize? {
        let diameter = max(9, fontSize * 0.28)
        return CGSize(width: diameter * 3 + fontSize * 0.22 * 2,
                      height: diameter)
    }

    static func dismantleUIView(_ view: DotsView, coordinator: ()) {
        view.teardown()
    }

    private func update(_ view: DotsView) {
        view.configure(
            window: window, fontSize: fontSize,
            suppressedUntil: suppressedUntil,
            playing: playing, reduceMotion: reduceMotion)
    }

    final class DotsView: UIView {
        private var window_: LyricInterludeWindow?
        private var fontSize: CGFloat = 36
        private var suppressedUntil: TimeInterval = 0
        private var playing = false
        private var reduceMotion = false
        private var dots: [CALayer] = []
        private var displayLink: CADisplayLink?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            for _ in 0..<3 {
                let dot = CALayer()
                dot.backgroundColor = UIColor.white.cgColor
                layer.addSublayer(dot)
                dots.append(dot)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(
            window: LyricInterludeWindow, fontSize: CGFloat,
            suppressedUntil: TimeInterval, playing: Bool, reduceMotion: Bool
        ) {
            self.window_ = window
            let fontSizeChanged = self.fontSize != fontSize
            self.fontSize = fontSize
            self.suppressedUntil = suppressedUntil
            self.playing = playing
            self.reduceMotion = reduceMotion
            if fontSizeChanged {
                invalidateIntrinsicContentSize()
                setNeedsLayout()
            }
            refreshDisplayLink()
            render()
        }

        func teardown() {
            displayLink?.invalidate()
            displayLink = nil
        }

        override var intrinsicContentSize: CGSize {
            let diameter = max(9, fontSize * 0.28)
            return CGSize(width: diameter * 3 + fontSize * 0.22 * 2,
                          height: diameter)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                teardown()
            } else {
                refreshDisplayLink()
                render()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let diameter = max(9, fontSize * 0.28)
            let spacing = fontSize * 0.22
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (index, dot) in dots.enumerated() {
                dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
                dot.cornerRadius = diameter / 2
                dot.position = CGPoint(
                    x: diameter / 2 + CGFloat(index) * (diameter + spacing),
                    y: bounds.height / 2)
            }
            CATransaction.commit()
            render()
        }

        private func refreshDisplayLink() {
            guard window != nil else { return }
            if displayLink == nil {
                let link = CADisplayLink(
                    target: LinkTarget(view: self),
                    selector: #selector(LinkTarget.tick))
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            // 30fps is plenty for three dots; reduce-motion only needs
            // the lit steps. Updated every configure so toggling the
            // system setting mid-playback takes effect immediately.
            let rate: Float = reduceMotion ? 4 : 30
            displayLink?.preferredFrameRateRange = CAFrameRateRange(
                minimum: rate, maximum: rate, preferred: rate)
            displayLink?.isPaused = !playing
        }

        fileprivate func render() {
            guard let window = window_ else { return }
            // The lyric clock freezes on pause and jumps on seek, so
            // reading it per frame gives freeze/seek behaviour for free.
            let time = PlayerService.shared.lyricsCursor.playbackTime
            let total = max(window.end - 0.4 - window.start, 0.1)
            let segment = total / 3
            let leadIn = min(1.0, segment * 0.5)
            let rise = min(0.8, segment * 0.45)
            let fadeIn = min(max((time - window.start) / 0.3, 0), 1)
            let fadeOut = min(max((window.end - 0.05 - time) / 0.3, 0), 1)
            let visible = time >= suppressedUntil ? min(fadeIn, fadeOut) : 0

            // Cue: in the last stretch the dots swell to the peak scale,
            // then shrink to the terminal scale as the line arrives.
            let cueLead = min(1.8, total * 0.45)
            let cueStart = window.end - cueLead
            let peakDuration = min(1.0, cueLead * 0.55)
            let peak = smoothstep((time - cueStart) / max(peakDuration, 0.01))
            let terminal = smoothstep((time - (window.end - 0.55)) / 0.5)

            // Breath: all three dots swell together on one shared
            // clock (beta3's look, device-verified against its video):
            // after the first dot lights and a short delay, scale
            // eases into a synchronized 0.9–1.2 swell. Only the
            // lighting (opacity) keeps the per-dot fill stagger.
            var breathScale = 1.0
            let breathTime = time - (window.start + leadIn + rise + 0.2)
            if breathTime > 0 {
                let ramp = min(breathTime / 0.4, 1) * (1 - terminal)
                let phase = 2 * Double.pi * breathTime / 2.4
                breathScale = 1 + ramp * (0.05 + 0.15 * sin(phase))
            }
            let cueScale = (1 + 0.2 * peak) * (1 - terminal)
                + 0.2 * terminal
            let finalScale = CGFloat(breathScale * cueScale)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = Float(visible)
            for (index, dot) in dots.enumerated() {
                let start = window.start + leadIn
                    + segment * Double(index) + 0.06 * Double(index)
                let lit = smoothstep((time - start) / rise)
                if reduceMotion {
                    dot.opacity = Float(lit >= 1 ? 1 : 0.1)
                    dot.transform = CATransform3DIdentity
                    continue
                }
                dot.opacity = Float(0.1 + 0.9 * lit)
                dot.transform = CATransform3DMakeScale(finalScale, finalScale, 1)
            }
            CATransaction.commit()
        }

        private func smoothstep(_ raw: Double) -> Double {
            let clamped = min(max(raw, 0), 1)
            return clamped * clamped * (3 - 2 * clamped)
        }
    }

    /// CADisplayLink retains its target; the proxy keeps the view
    /// itself releasable when SwiftUI dismantles it.
    @MainActor
    private final class LinkTarget: NSObject {
        private weak var view: DotsView?
        init(view: DotsView) { self.view = view }
        @objc func tick() { view?.render() }
    }
}
#endif
