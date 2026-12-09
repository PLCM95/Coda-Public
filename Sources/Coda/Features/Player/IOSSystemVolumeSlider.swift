#if os(iOS)
import AVFAudio
import MediaPlayer
import SwiftUI
import UIKit

/// Custom-rendered system volume bar synced with hardware buttons and Control Center.
struct IOSSystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var showsLevelIcon = false
    @StateObject private var volume = SystemVolumeController()

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            PlayerSlider(
                fraction: volume.fraction,
                fillColor: .white,
                trackColor: .white.opacity(NowPlayingSliderStyle.trackOpacity),
                trackHeight: trackHeight,
                onChanged: { volume.dragChanged(to: $0) },
                onEnded: { volume.dragEnded(at: $0) },
                onCancelled: { volume.dragCancelled() }
            )
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            .background {
                HiddenSystemVolumeHost(controller: volume)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int(round(volume.fraction * 100)))%")
            .accessibilityAdjustableAction { direction in
                let step = 0.0625
                let next = direction == .increment
                    ? min(1, volume.fraction + step)
                    : max(0, volume.fraction - step)
                volume.step(to: next)
            }
            if showsLevelIcon {
                PlayerVolumeIcon(volume: volume.fraction)
            }
        }
    }

    @MainActor
    private final class SystemVolumeController: NSObject, ObservableObject {
        @Published private(set) var fraction = Double(AVAudioSession.sharedInstance().outputVolume)

        private weak var volumeSlider: UISlider?
        private var isDragging = false
        private var isApplyingProgrammatically = false
        private var lastUserWriteDate = Date.distantPast
        private var outputVolumeObservation: NSKeyValueObservation?
        private var notificationTokens: [NSObjectProtocol] = []

        override init() {
            super.init()
            let session = AVAudioSession.sharedInstance()
            outputVolumeObservation = session.observe(\.outputVolume, options: [.initial, .new]) { [weak self] session, _ in
                let current = Double(session.outputVolume)
                DispatchQueue.main.async { [weak self] in
                    self?.syncFromSystem(current)
                }
            }
            let center = NotificationCenter.default
            notificationTokens.append(center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncFromSystem(Double(AVAudioSession.sharedInstance().outputVolume), force: true)
                }
            })
            notificationTokens.append(center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncFromSystem(Double(AVAudioSession.sharedInstance().outputVolume), force: true)
                }
            })
        }

        deinit {
            outputVolumeObservation?.invalidate()
            let center = NotificationCenter.default
            notificationTokens.forEach { center.removeObserver($0) }
        }

        func attach(slider: UISlider) {
            guard volumeSlider !== slider else { return }
            volumeSlider?.removeTarget(self, action: #selector(handleSliderValueChanged(_:)), for: .valueChanged)
            volumeSlider = slider
            slider.addTarget(self, action: #selector(handleSliderValueChanged(_:)), for: .valueChanged)
            syncFromSystem(Double(AVAudioSession.sharedInstance().outputVolume), force: !isDragging)
        }

        func dragChanged(to value: Double) {
            let clamped = min(max(value, 0), 1)
            isDragging = true
            fraction = clamped
            applyToSystemSlider(clamped)
        }

        func dragEnded(at value: Double) {
            let clamped = min(max(value, 0), 1)
            fraction = clamped
            applyToSystemSlider(clamped)
            lastUserWriteDate = Date()
            isDragging = false
        }

        func dragCancelled() {
            isDragging = false
            syncFromSystem(Double(AVAudioSession.sharedInstance().outputVolume), force: true)
        }

        func step(to value: Double) {
            let clamped = min(max(value, 0), 1)
            fraction = clamped
            applyToSystemSlider(clamped)
            lastUserWriteDate = Date()
        }

        private func applyToSystemSlider(_ value: Double) {
            guard let slider = volumeSlider else { return }
            isApplyingProgrammatically = true
            slider.setValue(Float(value), animated: false)
            slider.sendActions(for: .valueChanged)
            isApplyingProgrammatically = false
        }

        private func syncFromSystem(_ value: Double, force: Bool = false) {
            guard !isApplyingProgrammatically else { return }
            if !force {
                guard !isDragging, Date().timeIntervalSince(lastUserWriteDate) > 0.15 else { return }
            }
            let clamped = min(max(value, 0), 1)
            if abs(fraction - clamped) > 0.001 {
                fraction = clamped
            }
        }

        @objc private func handleSliderValueChanged(_ sender: UISlider) {
            syncFromSystem(Double(sender.value))
        }
    }

    private struct HiddenSystemVolumeHost: UIViewRepresentable {
        let controller: SystemVolumeController

        func makeUIView(context: Context) -> HiddenVolumeView {
            let view = HiddenVolumeView()
            view.onSliderAvailable = { [weak controller] slider in
                controller?.attach(slider: slider)
            }
            view.notifySliderIfNeeded()
            return view
        }

        func updateUIView(_ view: HiddenVolumeView, context: Context) {
            view.onSliderAvailable = { [weak controller] slider in
                controller?.attach(slider: slider)
            }
            view.notifySliderIfNeeded()
        }
    }

    private final class HiddenVolumeView: MPVolumeView {
        var onSliderAvailable: ((UISlider) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            // Keep a minimal non-zero alpha so MediaPlayer maintains its live
            // binding to hardware volume buttons and Control Center.
            alpha = 0.001
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            accessibilityElementsHidden = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            notifySliderIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            notifySliderIfNeeded()
        }

        func notifySliderIfNeeded() {
            if let slider = subviews.compactMap({ $0 as? UISlider }).first {
                onSliderAvailable?(slider)
            }
        }
    }
}
#endif
