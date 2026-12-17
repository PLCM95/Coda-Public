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
    @ViewBuilder var content: () -> Content
    private var layout = ProfileDetailLayout()
    @Environment(\.colorScheme) private var colorScheme

    init(artworkBackdropURL: String? = nil, usesArtworkBackdrop: Bool = false,
         ignoresTopSafeArea: Bool = false,
         @ViewBuilder content: @escaping () -> Content) {
        self.artworkBackdropURL = artworkBackdropURL
        self.usesArtworkBackdrop = usesArtworkBackdrop
        self.ignoresTopSafeArea = ignoresTopSafeArea
        self.content = content
    }

    var body: some View {
        ScenePreservingScrollView() {
            VStack(alignment: .leading, spacing: layout.sectionSpacing) {
                content()
            }
        }
        #if os(iOS)
        .environment(\.hidesTopScrollEdgeGlass, ignoresTopSafeArea)
        .ignoresSafeArea(edges: ignoresTopSafeArea ? .top : [])
        #endif
        .modifier(DetailArtworkBackground(artworkURL: artworkBackdropURL,
                                         enabled: usesArtworkBackdrop))
    }
}

struct ProfileDetailCoverShelf<Content: View>: View {
    let itemCount: Int
    var resetKey: AnyHashable = 0
    var loading = HorizontalPageLoading()
    var artistCards = false
    @ViewBuilder var content: (Int) -> Content
    private var layout = ProfileDetailLayout()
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
        // An eager HStack so the shelf is as tall as its tallest card: a LazyHStack
        // only measures the first cards, and later two-line titles overflowed onto
        // the next section header. Local windowing keeps long lists cheap.
        HorizontalPagingScrollView(itemCount: itemCount, resetKey: resetKey,
                                   loading: loading) { visibleCount in
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                content(visibleCount)
            }
            .environment(\.shelfCardWidth, compactWidth)
        } placeholder: {
            HorizontalCardLoadingColumn(width: artistCards ? (layout.isCompact ? 80 : 100) : (compactWidth ?? Theme.Layout.cardSize),
                                        cornerRadius: artistCards ? Theme.Radius.artist : (compactWidth != nil ? Theme.Radius.shelfCover : Theme.Radius.cover))
        }
        #if os(iOS)
        .compatOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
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
