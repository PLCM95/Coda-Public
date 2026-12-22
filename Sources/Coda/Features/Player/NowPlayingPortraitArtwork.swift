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
            shadowDelay: isArtworkPage ? 0.20 : 0,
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
/// shadowPath shadow. Corner radius and shadow geometry are
/// Animatable, so SwiftUI interpolates them on the very same spring
/// that travels the cover (and retargets them with it on a mid-travel
/// reversal) instead of a separate CATransaction easeInEaseOut whose
/// velocity profile disagreed with the travel and made the cover's
/// edge breathe. Only the shadow's opacity keeps its own clock (see
/// apply): it fades in over the travel's last stretch and out at
/// once on leaving, so no shadow trails the moving cover (fix39).
private struct PortraitArtworkLayerView: UIViewRepresentable, Animatable {
    let image: PlatformImage?
    var cornerRadius: CGFloat
    let shadowOpacity: Float
    var shadowRadius: CGFloat
    var shadowOffsetY: CGFloat
    let shadowDelay: TimeInterval
    let reduceMotion: Bool

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(cornerRadius, AnimatablePair(shadowRadius, shadowOffsetY)) }
        set {
            cornerRadius = newValue.first
            shadowRadius = newValue.second.first
            shadowOffsetY = newValue.second.second
        }
    }

    func makeUIView(context: Context) -> ArtworkUIView { ArtworkUIView() }

    func updateUIView(_ view: ArtworkUIView, context: Context) {
        view.apply(image: image, cornerRadius: cornerRadius,
                   shadowOpacity: shadowOpacity, shadowRadius: shadowRadius,
                   shadowOffsetY: shadowOffsetY, shadowDelay: shadowDelay,
                   animated: !reduceMotion && context.transaction.animation != nil)
    }

    final class ArtworkUIView: UIView {
        private let imageView = UIImageView()
        /// Last shadow-opacity target; apply runs every frame of the
        /// travel, and the opacity fade must start once per target
        /// change, not restart on every interpolated frame.
        private var shadowOpacityTarget: Float?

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

        override func layoutSubviews() {
            super.layoutSubviews()
            imageView.frame = bounds
            layer.shadowPath = UIBezierPath(roundedRect: bounds,
                                            cornerRadius: layer.cornerRadius).cgPath
        }

        func apply(image: PlatformImage?, cornerRadius: CGFloat,
                   shadowOpacity: Float, shadowRadius: CGFloat,
                   shadowOffsetY: CGFloat, shadowDelay: TimeInterval,
                   animated: Bool) {
            imageView.image = image
            // SwiftUI drives these per frame through animatableData;
            // implicit layer actions would double-animate them.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.cornerRadius = cornerRadius
            imageView.layer.cornerRadius = cornerRadius
            layer.shadowRadius = shadowRadius
            layer.shadowOffset = CGSize(width: 0, height: shadowOffsetY)
            layer.shadowPath = UIBezierPath(roundedRect: bounds,
                                            cornerRadius: cornerRadius).cgPath
            CATransaction.commit()

            // Shadow opacity on its own clock, once per target change:
            // entering the artwork page it fades in over the travel's
            // last 0.12s (shadowDelay is travel minus that fade, so it
            // lands with the cover instead of trailing it — fix39's
            // no-drag intent without the post-landing tail); leaving
            // fades it out over the same 0.12s; play/pause retargets
            // between two visible values with no delay.
            guard shadowOpacityTarget != shadowOpacity else { return }
            let previousTarget = shadowOpacityTarget
            shadowOpacityTarget = shadowOpacity
            if animated, let previousTarget {
                let anim = CABasicAnimation(keyPath: "shadowOpacity")
                anim.fromValue = layer.presentation()?.shadowOpacity ?? layer.shadowOpacity
                anim.toValue = shadowOpacity
                anim.duration = previousTarget == 0 || shadowOpacity == 0 ? 0.12 : 0.32
                anim.beginTime = CACurrentMediaTime() + (previousTarget == 0 ? shadowDelay : 0)
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                anim.fillMode = .backwards
                layer.add(anim, forKey: "shadowOpacity")
            } else {
                layer.removeAnimation(forKey: "shadowOpacity")
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.shadowOpacity = shadowOpacity
            CATransaction.commit()
        }
    }
}
