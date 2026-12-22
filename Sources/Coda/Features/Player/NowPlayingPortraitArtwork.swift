// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX NowPlayingPortraitArtwork.swift at
// 09713edb847a0f0a3515a34f779cc630d4fe5985. See ThirdPartyNotices/MeloX.md.
import SwiftUI
import UIKit

#if os(iOS)
/// Portrait artwork backed by the already-loaded cover image.
struct NowPlayingPortraitArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let image: PlatformImage?
    let isArtworkPage: Bool
    let isPlaying: Bool
    /// Radius in the view's own (expanded-size) coordinate space. The parent
    /// travels this view with a scale transform, so the mini size passes a
    /// compensated radius whose scaled result matches the header's 5pt.
    let cornerRadius: CGFloat

    var body: some View {
        // UIKit layer-backed cover (Apple Music route): corner radius
        // and shadow are CALayer properties the render server
        // interpolates on the GPU, instead of SwiftUI clipShape +
        // shadow forcing an offscreen pass per frame while scaling.
        PortraitArtworkLayerView(
            image: image,
            cornerRadius: cornerRadius,
            shadowOpacity: Float(shadowOpacity),
            shadowRadius: shadowRadius,
            shadowOffsetY: shadowOffset,
            shadowDelay: isArtworkPage ? 0.37 : 0,
            reduceMotion: reduceMotion
        )
        .overlay {
            if image == nil {
                Image(systemName: "music.note")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.white.opacity(0.3))
            }
        }
    }

    private var shadowOpacity: Double { isArtworkPage ? (isPlaying ? 0.34 : 0.18) : 0 }
    private var shadowRadius: CGFloat { isPlaying ? 26 : 14 }
    private var shadowOffset: CGFloat { isPlaying ? 15 : 8 }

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


/// UIImageView whose layer carries the continuous corner radius and a
/// shadowPath shadow; both animate as layer properties.
private struct PortraitArtworkLayerView: UIViewRepresentable {
    let image: PlatformImage?
    let cornerRadius: CGFloat
    let shadowOpacity: Float
    let shadowRadius: CGFloat
    let shadowOffsetY: CGFloat
    let shadowDelay: TimeInterval
    let reduceMotion: Bool

    func makeUIView(context: Context) -> ArtworkUIView { ArtworkUIView() }

    func updateUIView(_ view: ArtworkUIView, context: Context) {
        view.apply(image: image, cornerRadius: cornerRadius,
                   shadowOpacity: shadowOpacity, shadowRadius: shadowRadius,
                   shadowOffsetY: shadowOffsetY, shadowDelay: shadowDelay,
                   animated: !reduceMotion && context.transaction.animation != nil)
    }

    final class ArtworkUIView: UIView {
        private let imageView = UIImageView()
        // Last applied values: whole-page re-renders call apply() with
        // unchanged parameters, and re-assigning image/shadowPath and
        // re-adding the shadow animation each time is main-thread waste.
        private var appliedImage: PlatformImage?
        private var appliedCornerRadius: CGFloat?
        private var appliedShadowOpacity: Float?
        private var appliedShadowRadius: CGFloat?
        private var appliedShadowOffsetY: CGFloat?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = UIColor.white.withAlphaComponent(0.06)
            layer.cornerCurve = .continuous
            layer.shadowColor = UIColor.black.cgColor
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.layer.cornerCurve = .continuous
            addSubview(imageView)
        }

        required init?(coder: NSCoder) { nil }

        private var shadowPathBounds: CGRect?
        private var shadowPathCornerRadius: CGFloat?

        override func layoutSubviews() {
            super.layoutSubviews()
            imageView.frame = bounds
            if shadowPathBounds != bounds || shadowPathCornerRadius != layer.cornerRadius {
                shadowPathBounds = bounds
                shadowPathCornerRadius = layer.cornerRadius
                layer.shadowPath = UIBezierPath(roundedRect: bounds,
                                                cornerRadius: layer.cornerRadius).cgPath
            }
        }

        func apply(image: PlatformImage?, cornerRadius: CGFloat,
                   shadowOpacity: Float, shadowRadius: CGFloat,
                   shadowOffsetY: CGFloat, shadowDelay: TimeInterval,
                   animated: Bool) {
            if appliedImage === image,
               appliedCornerRadius == cornerRadius,
               appliedShadowOpacity == shadowOpacity,
               appliedShadowRadius == shadowRadius,
               appliedShadowOffsetY == shadowOffsetY {
                return
            }
            appliedImage = image
            appliedCornerRadius = cornerRadius
            appliedShadowOpacity = shadowOpacity
            appliedShadowRadius = shadowRadius
            appliedShadowOffsetY = shadowOffsetY
            if imageView.image !== image { imageView.image = image }
            CATransaction.begin()
            if animated {
                CATransaction.setAnimationDuration(0.37)
                CATransaction.setAnimationTimingFunction(
                    CAMediaTimingFunction(name: .easeInEaseOut))
            } else {
                CATransaction.setDisableActions(true)
            }
            layer.cornerRadius = cornerRadius
            imageView.layer.cornerRadius = cornerRadius
            layer.shadowRadius = shadowRadius
            layer.shadowOffset = CGSize(width: 0, height: shadowOffsetY)
            layer.shadowPath = UIBezierPath(roundedRect: bounds,
                                            cornerRadius: cornerRadius).cgPath
            CATransaction.commit()

            // Shadow returns after the travel settles (see fix39);
            // leaving drops it immediately.
            CATransaction.begin()
            if animated {
                let anim = CABasicAnimation(keyPath: "shadowOpacity")
                anim.fromValue = layer.presentation()?.shadowOpacity ?? layer.shadowOpacity
                anim.toValue = shadowOpacity
                anim.duration = 0.2
                anim.beginTime = CACurrentMediaTime() + shadowDelay
                anim.fillMode = .backwards
                layer.add(anim, forKey: "shadowOpacity")
            } else {
                CATransaction.setDisableActions(true)
            }
            layer.shadowOpacity = shadowOpacity
            CATransaction.commit()
        }
    }
}
