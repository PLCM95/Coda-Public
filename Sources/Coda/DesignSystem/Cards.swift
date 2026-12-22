import SwiftUI

// MARK: - Cover card (playlists / albums)

struct CoverCard: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var onPlay: (() -> Void)?
    let onOpen: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                ZStack(alignment: .bottomLeading) {
                    CachedAsyncImage(url: coverURL)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        )
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.small)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(Theme.Spacing.small)
                    }
                }
                .frame(width: size, height: size)

                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(title)
                        .font(Theme.Typography.cardTitle)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(Theme.Typography.secondary)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: size, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .scrollAwareHover { isHovering = $0 }
    }
}

struct PlaylistCoverCard: View {
    let playlist: PlaylistSummary
    var subtitle: String?
    var size: CGFloat = Theme.Layout.cardSize
    var cornerRadius: CGFloat = Theme.Radius.cover
    var badge: MusicProvider?
    var badgeLabel: String?
    var showsPlayCount = true
    var onPlay: (() -> Void)?

    var body: some View {
        CoverCardBody(coverURL: playlist.coverURL?.resizedImageURL(384),
                      playlistID: playlist.id, title: playlist.name, subtitle: subtitle,
                      playCount: showsPlayCount ? playlist.playCount : 0, size: size, cornerRadius: cornerRadius,
                      reservesTitleSpace: true, badge: badge, badgeLabel: badgeLabel, onPlay: onPlay)
    }
}

// MARK: - Artist card (circular)

// MARK: - Horizontal shelf

/// What a shelf's cards are made of, so the shelf can fix its height
/// without measuring every card: artwork, the small gap under it, then
/// the text lines the card reserves.
enum ShelfCardKind {
    /// Circular portrait (`cardWidth` across) over one body line.
    case artist
    /// Square cover over a cover-card title and one caption subtitle.
    case coverWithSubtitle
    /// Square cover over a cover-card title only (space reserved).
    case coverTitleOnly
}

/// A horizontal scroll section whose track reaches the column edges;
/// the resting inset lives inside the stack (kaset's slide-under trick).
struct Shelf<Content: View>: View {
    let title: LocalizedStringKey
    var seeAll: (() -> Void)?
    var spacing: CGFloat = Theme.Spacing.component
    var itemCount: Int
    var resetKey: AnyHashable = 0
    var loading = HorizontalPageLoading()
    var cornerRadius: CGFloat = Theme.Radius.cover
    var cardWidth: CGFloat = Theme.Layout.cardSize
    var cardKind: ShelfCardKind = .coverWithSubtitle
    @ViewBuilder var content: (Int) -> Content
    // Line heights of the card fonts at the default text size, scaled
    // with Dynamic Type exactly as the text itself grows.
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var bodyLineHeight: CGFloat = 22
    @ScaledMetric(relativeTo: .subheadline) private var titleLineHeight: CGFloat = 20
    @ScaledMetric(relativeTo: .footnote) private var captionLineHeight: CGFloat = 18
    #else
    @ScaledMetric(relativeTo: .body) private var bodyLineHeight: CGFloat = 16
    @ScaledMetric(relativeTo: .subheadline) private var titleLineHeight: CGFloat = 16
    @ScaledMetric(relativeTo: .footnote) private var captionLineHeight: CGFloat = 14
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var shelfWidth: CGFloat = 0
    #endif

    private var isCompactPhone: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    private var usesCompactCoverWidth: Bool {
        isCompactPhone && cardWidth == Theme.Layout.cardSize
    }

    /// The tallest card the kind can make, from its parts. A lazy stack
    /// only measures the first cards, so without this a later two-line
    /// title would overflow onto the next section header; fixing the
    /// height to the card's own composition keeps the shelf exactly as
    /// tall as the eager stack was. Compact cover cards reserve two
    /// title lines, regular ones a single line.
    private func rowHeight(compactWidth: CGFloat?) -> CGFloat {
        let artwork = compactWidth ?? cardWidth
        switch cardKind {
        case .artist:
            return artwork + Theme.Spacing.small + bodyLineHeight
        case .coverWithSubtitle, .coverTitleOnly:
            var height = artwork + Theme.Spacing.small
                + titleLineHeight * (isCompactPhone ? 2 : 1)
            if cardKind == .coverWithSubtitle {
                height += Theme.Spacing.micro + captionLineHeight
            }
            return height
        }
    }

    var body: some View {
        #if os(iOS)
        let compactWidth = usesCompactCoverWidth ? Theme.Layout.compactShelfCardWidth(in: shelfWidth) : nil
        #else
        let compactWidth: CGFloat? = nil
        #endif
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            // SectionHeader carries aboveHorizontalScroller() itself:
            // the shelf below must not swallow its tap on iOS 16.
            SectionHeader(title: title, action: seeAll)
                .padding(.horizontal, Theme.Layout.contentInset)
            HorizontalPagingScrollView(itemCount: itemCount, resetKey: resetKey,
                                       spacing: spacing, loading: loading,
                                       paginatesLocally: false,
                                       contentHeight: rowHeight(compactWidth: compactWidth)) { visibleCount in
                content(visibleCount)
            } placeholder: {
                HorizontalCardLoadingColumn(width: compactWidth ?? cardWidth,
                                            cornerRadius: compactWidth != nil ? Theme.Radius.shelfCover : cornerRadius)
            }
            .environment(\.shelfCardWidth, compactWidth)
            .compatScrollClipDisabled()
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        #endif
    }
}

// MARK: - Adaptive card grid

/// Set by `CardGrid` on compact iOS so cards fill their (even) column instead
/// of staying a fixed 160pt — which on narrow iPhones only fit one per row.
private struct FlexibleCardWidthKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var flexibleCardWidth: Bool {
        get { self[FlexibleCardWidthKey.self] }
        set { self[FlexibleCardWidthKey.self] = newValue }
    }
}

struct CardGrid<Content: View>: View {
    var minWidth: CGFloat = Theme.Layout.cardSize
    /// Cover grids keep every column at exactly the shared card size.
    var fixedColumnWidth = true
    var compactColumns = 2
    @ViewBuilder var content: () -> Content

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var isCompact: Bool { horizontalSizeClass == .compact }
    #else
    private var isCompact: Bool { false }
    #endif

    private var columns: [GridItem] {
        isCompact
            ? Array(repeating: GridItem(.flexible(), spacing: Theme.Spacing.component, alignment: .top),
                    count: max(1, compactColumns))
            : [GridItem(.adaptive(minimum: minWidth, maximum: fixedColumnWidth ? minWidth : minWidth + 40),
                        spacing: Theme.Spacing.component, alignment: .top)]
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Spacing.group) {
            content()
        }
        .environment(\.flexibleCardWidth, isCompact)
    }
}

// MARK: - Error / empty states

struct ErrorStateView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.component) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            VStack(spacing: Theme.Spacing.small) {
                Text("加载失败").font(Theme.Typography.cardTitle)
                Text(message)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("重试", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .padding(.top, Theme.Spacing.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Layout.emptyStateInset)
    }
}

struct EmptyStateView: View {
    let icon: String
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?

    var body: some View {
        VStack(spacing: Theme.Spacing.component) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            VStack(spacing: Theme.Spacing.small) {
                Text(title)
                    .font(Theme.Typography.cardTitle)
                if let subtitle {
                    Text(subtitle)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
