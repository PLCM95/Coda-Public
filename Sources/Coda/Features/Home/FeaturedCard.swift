import SwiftUI

/// A tall editorial card: a generated mix cover with a large title, or an album
/// cover whose lower edge melts into a text area.
struct FeaturedCard: View {
    enum Artwork: Equatable {
        case mix(variant: Int)
        case cover(URL?)
    }

    static let width: CGFloat = 250
    static let height: CGFloat = 334

    let provider: MusicProvider
    let artwork: Artwork
    let headline: String
    let caption: String
    let detail: String

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            background
            if case .mix = artwork {
                Text(headline)
                    .font(.system(size: 44, weight: .bold))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, Theme.Spacing.component)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .offset(y: -4)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(caption)
                    .font(.system(size: 13))
                    .opacity(0.9)
                    .lineLimit(1)
                if case .cover = artwork {
                    Text(headline)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                }
                Text(detail)
                    .font(.system(size: 14))
                    .opacity(0.95)
                    .lineLimit(artwork.isMix ? 3 : 1)
                    .lineSpacing(3)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.bottom, Theme.Spacing.component)
        }
        .overlay(alignment: .topLeading) { mark }
        .foregroundStyle(.white)
        .frame(width: Self.width, height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.featured, style: .continuous))
        // No drawingGroup here: macOS draws a bitmap this large only inside the
        // scroll view's bounds, cutting the card where it slides under the sidebar.
        // Only the blurs are baked, as small bitmaps.
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.featured, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.featured, style: .continuous)
                .fill(provider.palette[2])
                // Its color must not fringe the card's antialiased edge.
                .padding(1)
                .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.featured, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(provider.name)，\(headline)，\(detail)")
    }

    private var mark: some View {
        HStack(spacing: 6) {
            PlatformMark(provider: provider, size: 20)
            Text(provider.shortName).font(.system(size: 14, weight: .bold, design: .rounded))
        }
        .shadow(color: .black.opacity(artwork.isMix ? 0.1 : 0.45), radius: 4)
        .padding(.top, 17)
        .padding(.leading, Theme.Spacing.component)
    }

    @MainActor @ViewBuilder
    private var background: some View {
        switch artwork {
        case .mix(let variant): FlowingMixArtwork(provider: provider, variant: variant)
        case .cover(let url): cover(url)
        }
    }

    private func cover(_ url: URL?) -> some View {
        let side = Self.width
        return ZStack(alignment: .top) {
            provider.palette[2]
            // The mirrored cover continues the artwork's own colors below its edge.
            CachedAsyncImage(url: url)
                .frame(width: side / 2, height: side / 2)
                .clipped()
                .blur(radius: 10, opaque: true)
                .drawingGroup()
                .scaleEffect(x: 2.3, y: -2.3)
                .frame(width: side, height: side)
                // Starts under the still opaque part of the cover, so its edge never shows.
                .offset(y: side * 0.66)
            CachedAsyncImage(url: url)
                .frame(width: side, height: side)
                .clipped()
                .mask {
                    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.78),
                                           .init(color: .clear, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                }
            LinearGradient(stops: [.init(color: .clear, location: 0.55), .init(color: .black.opacity(0.42), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .frame(width: Self.width, height: Self.height, alignment: .top)
    }
}

/// Appears in a featured card's top trailing corner under a pointer or Apple Pencil.
struct FeaturedCardPlayButton: View {
    let provider: MusicProvider
    let visible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(provider.palette[2])
                .offset(x: 1)
                .frame(width: 36, height: 36)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        .help("播放")
        // The card itself offers playing as an accessibility action.
        .accessibilityHidden(true)
        .padding(9)
    }
}

private extension FeaturedCard.Artwork {
    var isMix: Bool { if case .mix = self { return true } else { return false } }
}
