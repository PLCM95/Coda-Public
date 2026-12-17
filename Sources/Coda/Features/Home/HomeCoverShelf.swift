import SwiftUI

/// Stable columns keep cards in place when another page is appended.
struct HomeCoverShelf<Item: Identifiable, Card: View>: View {
    let items: [Item]
    var loading = HorizontalPageLoading()
    var cardWidth: CGFloat = Theme.Layout.cardSize
    /// Cards stacked in each column (compact iOS always uses a single row of 2.5 cards).
    var rows = 2
    @ViewBuilder let card: (Item) -> Card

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

    var body: some View {
        let rowCount = effectiveRows
        let width = effectiveCardWidth
        HorizontalPagingScrollView(itemCount: items.count, resetKey: items.first?.id,
                                   loading: loading, paginatesLocally: false) { visibleCount in
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(0..<((visibleCount + rowCount - 1) / rowCount), id: \.self) { column in
                    VStack(alignment: .leading, spacing: Theme.Spacing.group) {
                        ForEach(column * rowCount..<min(column * rowCount + rowCount, visibleCount), id: \.self) { card(items[$0]) }
                    }
                }
            }
            .environment(\.shelfCardWidth, isCompactPhone ? width : nil)
        } placeholder: {
            HorizontalCardLoadingColumn(rows: rowCount, width: width, cornerRadius: isCompactPhone ? Theme.Radius.shelfCover : HomeLayout.coverCornerRadius)
        }
        .compatScrollClipDisabled()
        #if os(iOS)
        .compatOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        #endif
    }
}
