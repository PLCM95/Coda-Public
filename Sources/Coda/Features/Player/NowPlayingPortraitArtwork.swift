// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX NowPlayingPortraitArtwork.swift at
// 09713edb847a0f0a3515a34f779cc630d4fe5985. See ThirdPartyNotices/MeloX.md.
import SwiftUI

#if os(iOS)
import UIKit

/// Portrait artwork backed by the already-loaded cover image.
/// Uses a `CALayer`-backed image view so `cornerRadius` animates on the GPU
/// render server in lockstep with `scaleEffect` without SwiftUI clip-path
/// re-rasterization or crossfade flashing.
struct NowPlayingPortraitArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let image: PlatformImage?
    let isArtworkPage: Bool
    let isPlaying: Bool
    var cornerRadius: CGFloat = 14

    @State private var bounceScale: CGFloat = 1

    var body: some View {
        PortraitArtworkLayerView(
            image: image,
            cornerRadius: cornerRadius,
            reduceMotion: reduceMotion
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.black)
                .padding(1)
                .shadow(color: .black.opacity(0.34), radius: 24, y: 14)
                .opacity(shadowLayerOpacity)
                .allowsHitTesting(false)
        }
        .scaleEffect(bounceScale)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: isPlaying)
        .task(id: shouldBounce) { await animateBounce() }
        .onChange(of: reduceMotion) { reduced in
            if reduced { resetBounce() }
        }
    }

    private var shouldBounce: Bool { isArtworkPage && isPlaying && !reduceMotion }
    private var shadowLayerOpacity: Double { (isArtworkPage && image != nil) ? (isPlaying ? 1 : 0.5) : 0 }

    private func resetBounce() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { bounceScale = 1 }
    }

    private func animateBounce() async {
        resetBounce()
        guard shouldBounce else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.17)) { bounceScale = 1.055 }
        do { try await Task.sleep(for: .milliseconds(170)) }
        catch { return }
        guard !Task.isCancelled else { return }
        if #available(iOS 17, *) {
            withAnimation(.spring(duration: 0.42, bounce: 0.24)) { bounceScale = 1 }
        } else {
            // iOS 16 has no duration/bounce spring API.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) { bounceScale = 1 }
        }
    }
}

private struct PortraitArtworkLayerView: UIViewRepresentable {
    let image: UIImage?
    let cornerRadius: CGFloat
    let reduceMotion: Bool

    func makeUIView(context: Context) -> ContainerView {
        ContainerView()
    }

    func updateUIView(_ view: ContainerView, context: Context) {
        view.update(image: image, cornerRadius: cornerRadius, animated: !reduceMotion)
    }

    final class ContainerView: UIView {
        private let imageView = UIImageView()
        private let placeholderView = UIImageView()
        private var currentCornerRadius: CGFloat = -1

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = UIColor.white.withAlphaComponent(0.06)
            clipsToBounds = true
            layer.cornerCurve = .continuous

            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            addSubview(imageView)

            let config = UIImage.SymbolConfiguration(pointSize: 48, weight: .light)
            placeholderView.image = UIImage(systemName: "music.note", withConfiguration: config)
            placeholderView.tintColor = UIColor.white.withAlphaComponent(0.3)
            placeholderView.contentMode = .center
            addSubview(placeholderView)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            imageView.frame = bounds
            placeholderView.frame = bounds
        }

        func update(image: UIImage?, cornerRadius: CGFloat, animated: Bool) {
            if imageView.image !== image {
                imageView.image = image
            }
            placeholderView.isHidden = image != nil

            guard abs(currentCornerRadius - cornerRadius) > 0.05 else { return }
            let isInitial = currentCornerRadius < 0
            currentCornerRadius = cornerRadius
            if isInitial || !animated {
                layer.cornerRadius = cornerRadius
            } else {
                let anim = CABasicAnimation(keyPath: "cornerRadius")
                anim.fromValue = layer.presentation()?.cornerRadius ?? layer.cornerRadius
                anim.toValue = cornerRadius
                anim.duration = 0.30
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.cornerRadius = cornerRadius
                layer.add(anim, forKey: "portraitCornerRadius")
            }
        }
    }
}

struct PortraitArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

struct PortraitLyricsEntranceID: Equatable {
    let expanded: Bool
    let trackID: Int?
    let prepared: Bool
}
#endif
