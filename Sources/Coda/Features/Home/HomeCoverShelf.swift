import SwiftUI

/// Stable columns keep cards in place when another page is appended.
struct HomeCoverShelf<Item: Identifiable, Card: View>: View {
    let items: [Item]
    var loading = HorizontalPageLoading()
    var cardWidth: CGFloat = Theme.Layout.cardSize
    /// Cards stacked in each column (compact iOS always uses a single row of 2.5 cards).
    var rows = 2
    /// Whether any card carries a subtitle line. The shelf fixes its
    /// height from the card composition (below), so it must know.
    var showsSubtitle = false
    @ViewBuilder let card: (Item) -> Card

    // Line heights of the card fonts at the default text size, scaled
    // with Dynamic Type exactly as the text itself grows (as in `Shelf`).
    #if os(iOS)
    @ScaledMetric(relativeTo: .subheadline) private var titleLineHeight: CGFloat = 20
    @ScaledMetric(relativeTo: .footnote) private var captionLineHeight: CGFloat = 18
    #else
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

    private var effectiveRows: Int { isCompactPhone ? 1 : rows }

    private var effectiveCardWidth: CGFloat {
        #if os(iOS)
        isCompactPhone ? Theme.Layout.compactShelfCardWidth(in: shelfWidth) : cardWidth
        #else
        cardWidth
        #endif
    }

    /// One column of the shelf, identified by its first item so appended
    /// pages (or a reordered list) keep each existing column's identity
    /// instead of renumbering columns by position.
    private struct Column: Identifiable {
        let start: Int
        let id: Item.ID
    }

    /// The tallest column the cards can make, from their parts: square
    /// artwork, the small gap, the reserved title lines (two on compact
    /// iOS, one elsewhere), and the subtitle line when any card has one.
    /// A lazy stack only measures its first columns, so without this the
    /// shelf would take a short first column's height and a later taller
    /// column would overflow onto the next section — or grow the shelf
    /// mid-scroll. This is the height the eager stack always had.
    private func contentHeight(rowCount: Int, width: CGFloat) -> CGFloat {
        let cardHeight = width + Theme.Spacing.small
            + titleLineHeight * (isCompactPhone ? 2 : 1)
            + (showsSubtitle ? Theme.Spacing.micro + captionLineHeight : 0)
        let cardsPerColumn = min(rowCount, max(items.count, 1))
        return CGFloat(cardsPerColumn) * cardHeight
            + CGFloat(cardsPerColumn - 1) * Theme.Spacing.group
    }

    var body: some View {
        let rowCount = effectiveRows
        let width = effectiveCardWidth
        HorizontalPagingScrollView(itemCount: items.count, resetKey: items.first?.id,
                                   loading: loading, paginatesLocally: false,
                                   contentHeight: contentHeight(rowCount: rowCount, width: width)) { visibleCount in
            let columns = stride(from: 0, to: min(visibleCount, items.count), by: rowCount)
                .map { Column(start: $0, id: items[$0].id) }
            ForEach(columns) { column in
                VStack(alignment: .leading, spacing: Theme.Spacing.group) {
                    ForEach(items[column.start..<min(column.start + rowCount, visibleCount, items.count)]) { card($0) }
                }
            }
        } placeholder: {
            HorizontalCardLoadingColumn(rows: rowCount, width: width, cornerRadius: isCompactPhone ? Theme.Radius.shelfCover : HomeLayout.coverCornerRadius)
        }
        .environment(\.shelfCardWidth, isCompactPhone ? width : nil)
        .compatScrollClipDisabled()
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        #endif
    }
}
