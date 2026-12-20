// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX NowPlayingPortraitArtwork.swift at
// 09713edb847a0f0a3515a34f779cc630d4fe5985. See ThirdPartyNotices/MeloX.md.
import SwiftUI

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
        // The rectangle sets the (square) bounds; the cover fills it from an
        // overlay so non-square artwork is center-cropped instead of growing
        // the view past the frame the parent assigned.
        Rectangle().fill(.white.opacity(0.06))
            .overlay {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: shadowOffset)
        // Shadow returns only after the 0.37s page travel settles:
        // animating a large-radius shadow through the scale forces an
        // offscreen pass every frame (visible judder at 120Hz, masked
        // by screen recording's 60Hz lock). Leaving drops it at once.
        .animation(reduceMotion ? nil
                   : .easeInOut(duration: 0.2).delay(isArtworkPage ? 0.37 : 0),
                   value: isArtworkPage)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isPlaying)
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
