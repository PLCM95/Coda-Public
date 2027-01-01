#if os(iOS)
import AVFAudio
import MediaPlayer
import SwiftUI

/// Native volume interaction with the player's existing compact artwork.
struct IOSSystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var showsLevelIcon = false
    @Binding var isDragging: Bool
    @StateObject private var volume = SystemVolume()

    init(trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight,
         showsLevelIcon: Bool = false,
         isDragging: Binding<Bool> = .constant(false)) {
        self.trackHeight = trackHeight
        self.showsLevelIcon = showsLevelIcon
        _isDragging = isDragging
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            SystemVolumeBridge(trackHeight: trackHeight,
                               onDragChanged: { isDragging = $0 })
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            if showsLevelIcon {
                PlayerVolumeIcon(volume: volume.fraction)
                    .foregroundStyle(.white.opacity(isDragging ? 1 : 0.6))
                    .scaleEffect(isDragging ? NowPlayingSliderStyle.labelScale : 1)
                    .animation(isDragging ? NowPlayingSliderStyle.pressAnimation
                               : NowPlayingSliderStyle.labelSpring,
                               value: isDragging)
            }
        }
    }

    /// Observation only drives the adjacent icon. MPVolumeView owns the slider's
    /// value, accessibility adjustments and complete touch sequence.
    private final class SystemVolume: ObservableObject {
        @Published private(set) var fraction = Double(AVAudioSession.sharedInstance().outputVolume)
        private var observation: NSKeyValueObservation?

        init() {
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    self?.fraction = Double(AVAudioSession.sharedInstance().outputVolume)
                }
            }
        }
    }

    private struct SystemVolumeBridge: UIViewRepresentable {
        let trackHeight: CGFloat
        var onDragChanged: (Bool) -> Void = { _ in }

        func makeUIView(context: Context) -> CompactVolumeView {
            let view = CompactVolumeView(trackHeight: trackHeight)
            view.onDragChanged = onDragChanged
            return view
        }

        func updateUIView(_ view: CompactVolumeView, context: Context) {
            view.onDragChanged = onDragChanged
            view.applyStyle(trackHeight: trackHeight)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView,
                         context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: proposal.height ?? 44)
        }
    }

    /// MPVolumeView keeps the native slider, touch sequence and VoiceOver; the rail
    /// is drawn here like `PlayerSliderRail`. UIKit's own track images run to the
    /// hidden thumb's centre, which left a stub at volume 0 and squashed the rounded
    /// caps at low volume, so they are transparent and the slider is widened by half
    /// a thumb on each side to put the thumb centre at `value * width`.
    private final class CompactVolumeView: MPVolumeView {
        private static let thumbInset: CGFloat = 3
        private static var thumbWidth: CGFloat {
            NowPlayingSliderStyle.draggingThumbDiameter + thumbInset * 2
        }

        private let rail = UIView()
        private let trackLayer = CALayer()
        private let fillLayer = CALayer()
        private var trackHeight: CGFloat
        private var styledTrackHeight: CGFloat?
        private weak var trackedSlider: UISlider?
        private var volumeObservation: NSKeyValueObservation?
        private var lastSliderChange = Date.distantPast
        var onDragChanged: (Bool) -> Void = { _ in }
        private var expanded = false
        private var tickBucket: Int?
        private var snappedStep: Int?
        private var snapping = false

        init(trackHeight: CGFloat) {
            self.trackHeight = trackHeight
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            rail.isUserInteractionEnabled = false
            rail.backgroundColor = .clear
            trackLayer.backgroundColor = UIColor.white
                .withAlphaComponent(NowPlayingSliderStyle.trackOpacity).cgColor
            fillLayer.backgroundColor = UIColor.white
                .withAlphaComponent(NowPlayingSliderStyle.restFillOpacity).cgColor
            fillLayer.shadowColor = UIColor.white.cgColor
            fillLayer.shadowOffset = .zero
            fillLayer.shadowRadius = NowPlayingSliderStyle.draggingGlowRadius
            fillLayer.shadowOpacity = 0
            rail.layer.addSublayer(trackLayer)
            rail.layer.addSublayer(fillLayer)
            addSubview(rail)
            applyStyle(trackHeight: trackHeight)
            volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { self?.updateRail() }
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(resetDragState),
                name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
            bounds.insetBy(dx: -Self.thumbWidth / 2, dy: 0)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            sendSubviewToBack(rail)
            rail.frame = bounds
            if let slider = volumeSlider, slider !== trackedSlider {
                trackedSlider = slider
                slider.addTarget(self, action: #selector(sliderValueChanged), for: .valueChanged)
                slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
                slider.addTarget(self, action: #selector(sliderTouchUp),
                                 for: [.touchUpInside, .touchUpOutside, .touchCancel])
                slider.accessibilityLabel = "音量"
            }
            updateRail()
        }

        func applyStyle(trackHeight: CGFloat) {
            let height = max(1, trackHeight)
            guard styledTrackHeight != height else { return }
            styledTrackHeight = height
            self.trackHeight = height
            let clearTrack = Self.clearTrackImage()
            let hiddenThumb = Self.thumbImage(visible: false)
            for state: UIControl.State in [.normal, .highlighted, .disabled] {
                setMinimumVolumeSliderImage(clearTrack, for: state)
                setMaximumVolumeSliderImage(clearTrack, for: state)
                setVolumeThumbImage(hiddenThumb, for: state)
            }
            // Keep VoiceOver on the native adjustable control.
            volumeSlider?.accessibilityLabel = "音量"
            setNeedsLayout()
        }

        private var volumeSlider: UISlider? {
            subviews.compactMap { $0 as? UISlider }.first
        }

        @objc private func sliderTouchDown() {
            // Re-evaluate HUD suppression before the drag changes volume:
            // MPVolumeView samples ancestor hidden/alpha shortly after it
            // enters the hierarchy and latches the result, so a mount
            // during the page-switch fade (upperOpacity < 1) can leave it
            // believing it is invisible and let the system HUD through.
            refreshHUDSuppression()
            setExpanded(true)
            if let slider = volumeSlider {
                tickBucket = Int((normalised(slider) * 20).rounded())
            }
            Haptics.prepare()
            Haptics.fire(.scrubStart)
        }

        @objc private func sliderTouchUp() {
            let wasExpanded = expanded
            resetDragState()
            if wasExpanded { Haptics.fire(.scrubEnd) }
        }

        @objc private func resetDragState() {
            tickBucket = nil
            snappedStep = nil
            setExpanded(false)
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                resetDragState()
                hudSuppressor?.removeFromSuperview()
                hudSuppressor = nil
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window else { return }
            installHUDSuppressor(in: window)
            // The page-switch fade may still be running at mount; refresh
            // once it has settled so the latched visibility is the final
            // one. Touch-down refreshes again as a backstop.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.refreshHUDSuppression()
            }
        }

        /// Forces MPVolumeView to re-sample whether it is visible (the
        /// check that decides system-HUD suppression) by replaying the
        /// superview-move callbacks it hooks. No hierarchy change.
        private func refreshHUDSuppression() {
            guard window != nil, let superview else { return }
            willMove(toSuperview: superview)
            didMoveToSuperview()
        }

        /// Resident off-screen MPVolumeView for as long as the slider is
        /// in a window. Its ancestors (the window) are never hidden or
        /// faded, so suppression cannot latch off during transitions the
        /// way the in-page slider's can. alpha stays above the ~0.05
        /// visibility threshold MPVolumeView samples; alpha 0 / hidden
        /// would disable suppression. Frame is off-screen so nothing
        /// renders. Removed with the slider, so hardware-button HUD
        /// outside the playback page is unaffected.
        private var hudSuppressor: MPVolumeView?

        private func installHUDSuppressor(in window: UIWindow) {
            guard hudSuppressor == nil else { return }
            let suppressor = MPVolumeView(
                frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
            suppressor.alpha = 0.1
            suppressor.showsRouteButton = false
            suppressor.isUserInteractionEnabled = false
            suppressor.accessibilityElementsHidden = true
            window.insertSubview(suppressor, at: 0)
            hudSuppressor = suppressor
        }

        private func setExpanded(_ value: Bool) {
            guard expanded != value else { return }
            expanded = value
            onDragChanged(value)
            trackLayer.backgroundColor = UIColor.white
                .withAlphaComponent(value ? NowPlayingSliderStyle.draggingTrackOpacity
                                          : NowPlayingSliderStyle.trackOpacity).cgColor
            fillLayer.backgroundColor = UIColor.white
                .withAlphaComponent(value ? 1 : NowPlayingSliderStyle.restFillOpacity).cgColor
            fillLayer.shadowOpacity = value
                ? Float(NowPlayingSliderStyle.draggingGlowOpacity) : 0
            updateRail(animated: true)
        }

        private func normalised(_ slider: UISlider) -> Double {
            let span = slider.maximumValue - slider.minimumValue
            guard span > 0 else { return 0 }
            return Double((slider.value - slider.minimumValue) / span)
        }

        @objc private func sliderValueChanged() {
            lastSliderChange = Date()
            if let slider = volumeSlider, slider.isTracking, !snapping {
                // 5% snap with hysteresis: enter within 1.2%, stay snapped
                // until 2.0% away, so the edge does not jitter. Tick once
                // on entering a step.
                let value = normalised(slider)
                if let held = snappedStep,
                   abs(value - Double(held) / 20) > 0.02 {
                    snappedStep = nil
                }
                if snappedStep == nil {
                    let nearest = Int((value * 20).rounded())
                    if abs(value - Double(nearest) / 20) <= 0.012 {
                        snappedStep = nearest
                        if tickBucket != nearest { Haptics.fire(.selectionTick) }
                        tickBucket = nearest
                    }
                }
                if let held = snappedStep {
                    snapping = true
                    let span = slider.maximumValue - slider.minimumValue
                    slider.setValue(slider.minimumValue + Float(held) / 20 * span,
                                    animated: false)
                    // Programmatic setValue does not fire valueChanged, so
                    // MPVolumeView would not apply the snapped value to the
                    // system volume; send it explicitly (snapping guard
                    // prevents re-entry into this handler's snap logic).
                    slider.sendActions(for: .valueChanged)
                    snapping = false
                }
            }
            updateRail()
        }

        private func updateRail(animated: Bool = false) {
            let width = bounds.width
            let height = min(expanded ? NowPlayingSliderStyle.expandedTrackHeight(for: trackHeight)
                             : trackHeight, bounds.height)
            let y = (bounds.height - height) / 2
            // While dragging (and briefly after, until the session catches up) the
            // slider leads the system volume; otherwise follow the session so
            // hardware buttons and Control Center stay in sync.
            let value: Float
            if let slider = volumeSlider,
               slider.isTracking || Date().timeIntervalSince(lastSliderChange) < 0.5 {
                let span = slider.maximumValue - slider.minimumValue
                value = span > 0 ? (slider.value - slider.minimumValue) / span : 0
            } else {
                value = AVAudioSession.sharedInstance().outputVolume
            }
            let fraction = CGFloat(value.isFinite ? min(max(value, 0), 1) : 0)
            let filled = fillEnd(fraction: fraction, width: width)
            CATransaction.begin()
            if animated {
                // Press expands fast (0.16 easeOut); release settles slower.
                CATransaction.setAnimationDuration(expanded ? 0.16 : 0.34)
                CATransaction.setAnimationTimingFunction(
                    CAMediaTimingFunction(name: .easeOut))
            } else {
                CATransaction.setDisableActions(true)
            }
            trackLayer.frame = CGRect(x: 0, y: y, width: width, height: height)
            trackLayer.cornerRadius = height / 2
            fillLayer.frame = CGRect(x: 0, y: y, width: filled, height: height)
            fillLayer.cornerRadius = min(filled, height) / 2
            fillLayer.isHidden = fraction <= 0 || filled <= 0
            CATransaction.commit()
        }

        /// Ends the fill under the native thumb's centre, which the widened slider
        /// rect places at `fraction * width`; falls back to that when unavailable.
        private func fillEnd(fraction: CGFloat, width: CGFloat) -> CGFloat {
            guard let slider = volumeSlider, slider.bounds.width > 0 else { return width * fraction }
            let span = slider.maximumValue - slider.minimumValue
            let value = slider.minimumValue + Float(fraction) * span
            let thumb = slider.thumbRect(forBounds: slider.bounds,
                                         trackRect: slider.trackRect(forBounds: slider.bounds),
                                         value: value)
            let centre = slider.convert(CGPoint(x: thumb.midX, y: thumb.midY), to: self).x
            return min(max(centre, 0), width)
        }

        private static func clearTrackImage() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 3, height: 1)).image { _ in }
                .resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1))
        }

        private static func thumbImage(visible: Bool) -> UIImage {
            let diameter = NowPlayingSliderStyle.draggingThumbDiameter
            let inset = thumbInset
            let size = CGSize(width: diameter + inset * 2, height: diameter + inset * 2)
            return UIGraphicsImageRenderer(size: size).image { renderer in
                guard visible else { return }
                renderer.cgContext.setShadow(
                    offset: CGSize(width: 0, height: NowPlayingSliderStyle.thumbShadowOffset),
                    blur: NowPlayingSliderStyle.thumbShadowRadius,
                    color: UIColor.black.withAlphaComponent(NowPlayingSliderStyle.thumbShadowOpacity).cgColor)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: inset, y: inset, width: diameter, height: diameter)).fill()
            }
        }
    }
}
#endif
