import SwiftUI

/// Shared page geometry for artist and account profiles.
struct ProfileDetailLayout: DynamicProperty {
    @Environment(\.horizontalSizeClass) private var sizeClass

    var phoneLayout = PhonePageLayout()
    var isCompact: Bool { phoneLayout.isEnabled }

    var contentInset: CGFloat { phoneLayout.contentInset }
    var sectionSpacing: CGFloat { Theme.Spacing.section }
}

struct ProfileDetailPage<Content: View>: View {
    var artworkBackdropURL: String?
    var usesArtworkBackdrop: Bool
    var ignoresTopSafeArea: Bool
    /// The content's first row is `AppTabRootTitleHeader`: lift the stack
    /// itself, as the stack that held the title used to lift itself.
    var liftsTitle: Bool
    @ViewBuilder var content: () -> Content
    private var layout = ProfileDetailLayout()
    @Environment(\.colorScheme) private var colorScheme

    init(artworkBackdropURL: String? = nil, usesArtworkBackdrop: Bool = false,
         ignoresTopSafeArea: Bool = false, liftsTitle: Bool = false,
         @ViewBuilder content: @escaping () -> Content) {
        self.artworkBackdropURL = artworkBackdropURL
        self.usesArtworkBackdrop = usesArtworkBackdrop
        self.ignoresTopSafeArea = ignoresTopSafeArea
        self.liftsTitle = liftsTitle
        self.content = content
    }

    var body: some View {
        ScenePreservingScrollView() {
            // The page's one stack, as the scroll view's direct content:
            // wrapping it in a plain VStack measured every section up
            // front and defeated the lazy stack inside the library
            // sections. Content rows are this stack's rows, at the same
            // section spacing the VStack used.
            pageStack
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, ignoresTopSafeArea)
        .ignoresSafeArea(edges: ignoresTopSafeArea ? .top : [])
        #endif
        .modifier(DetailArtworkBackground(artworkURL: artworkBackdropURL,
                                         enabled: usesArtworkBackdrop))
    }

    @ViewBuilder
    private var pageStack: some View {
        let stack = PageSectionStack(spacing: layout.sectionSpacing) {
            content()
        }
        if liftsTitle {
            stack.appTabRootTitleLift()
        } else {
            stack
        }
    }
}

struct ProfileDetailCoverShelf<Content: View>: View {
    let itemCount: Int
    var resetKey: AnyHashable = 0
    var loading = HorizontalPageLoading()
    var artistCards = false
    @ViewBuilder var content: (Int) -> Content
    private var layout = ProfileDetailLayout()
    /// The artist card's name line (footnote) at the default text size;
    /// the marquee row never goes below 16pt.
    #if os(iOS)
    @ScaledMetric(relativeTo: .footnote) private var artistNameLineHeight: CGFloat = 18
    #else
    @ScaledMetric(relativeTo: .footnote) private var artistNameLineHeight: CGFloat = 16
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var shelfWidth: CGFloat = 0
    #endif

    private var usesCompactCoverWidth: Bool {
        #if os(iOS)
        !artistCards && horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    init(itemCount: Int, resetKey: AnyHashable = 0,
         loading: HorizontalPageLoading = .init(), artistCards: Bool = false,
         @ViewBuilder content: @escaping (Int) -> Content) {
        self.itemCount = itemCount
        self.resetKey = resetKey
        self.loading = loading
        self.artistCards = artistCards
        self.content = content
    }

    var body: some View {
        #if os(iOS)
        let compactWidth = usesCompactCoverWidth ? Theme.Layout.compactShelfCardWidth(in: shelfWidth) : nil
        #else
        let compactWidth: CGFloat? = nil
        #endif
        // Cover cards stay an eager HStack so the shelf is as tall as its
        // tallest card: a LazyHStack only measures the first cards, and
        // later two-line titles overflowed onto the next section header.
        // Local windowing keeps long lists cheap. Artist cards are all
        // one fixed composition (portrait, gap, one marquee name line),
        // so their shelf can be lazy at that exact height instead; the
        // marquee itself is untouched, off-screen cards simply unload.
        HorizontalPagingScrollView(itemCount: itemCount, resetKey: resetKey,
                                   loading: loading,
                                   paginatesLocally: !artistCards,
                                   isLazy: artistCards,
                                   contentHeight: artistCards
                                       ? (layout.isCompact ? 80 : 100) + Theme.Spacing.small
                                           + max(16, artistNameLineHeight)
                                       : nil) { visibleCount in
            content(visibleCount)
        } placeholder: {
            HorizontalCardLoadingColumn(width: artistCards ? (layout.isCompact ? 80 : 100) : (compactWidth ?? Theme.Layout.cardSize),
                                        cornerRadius: artistCards ? Theme.Radius.artist : (compactWidth != nil ? Theme.Radius.shelfCover : Theme.Radius.cover))
        }
        .environment(\.shelfCardWidth, compactWidth)
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        #endif
    }
}

/// The circular artist card used by profile shelves and artist grids.
struct ProfileDetailArtistCardBody: View {
    let artist: ArtistSummary
    var titleFont: Font = .footnote.weight(.medium)
    private var layout = ProfileDetailLayout()

    init(artist: ArtistSummary, titleFont: Font = .footnote.weight(.medium)) {
        self.artist = artist
        self.titleFont = titleFont
    }

    var body: some View {
        let side: CGFloat = layout.isCompact ? 80 : 100
        VStack(spacing: Theme.Spacing.small) {
            CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256), animated: false)
                .frame(width: side, height: side)
                .clipShape(Circle())
            SyncedMarqueePair(
                resetKey: "\(artist.id)-\(artist.name)",
                alignment: .center,
                showsSecondary: false
            ) {
                Text(artist.name)
                    .font(titleFont)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } secondary: {
                EmptyView()
            }
        }
        .frame(width: side)
        .contentShape(Rectangle())
    }
}
