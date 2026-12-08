import SwiftUI

/// Horizontally loops overflowing title and optional subtitle lines in sync:
/// both pause for `pauseDuration` (default 3s) before scrolling left; when both
/// overflow, whichever finishes first stops at the leading edge and waits for
/// the other to finish before both pause together for the next cycle.
struct SyncedMarqueePair<Primary: View, Secondary: View>: View {
    let resetKey: String
    var spacing: CGFloat = 1
    var alignment: HorizontalAlignment = .leading
    var showsSecondary: Bool = true
    var pauseDuration: Double = 3.0
    var speed: CGFloat = 28
    var gap: CGFloat = 40
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var containerWidth: CGFloat = 0
    @State private var primaryWidth: CGFloat = 0
    @State private var secondaryWidth: CGFloat = 0
    @State private var primaryOffset: CGFloat = 0
    @State private var secondaryOffset: CGFloat = 0
    @State private var primaryScrolling = false
    @State private var secondaryScrolling = false

    private var primaryOverflows: Bool {
        primaryWidth > containerWidth + 1 && containerWidth > 1
    }

    private var secondaryOverflows: Bool {
        showsSecondary && secondaryWidth > containerWidth + 1 && containerWidth > 1
    }

    private struct LoopKey: Equatable {
        let resetKey: String
        let showsSecondary: Bool
        let containerBucket: Int
        let primaryBucket: Int
        let secondaryBucket: Int
        let reduceMotion: Bool
    }

    private var loopKey: LoopKey {
        LoopKey(
            resetKey: resetKey,
            showsSecondary: showsSecondary,
            containerBucket: Int(containerWidth.rounded()),
            primaryBucket: Int(primaryWidth.rounded()),
            secondaryBucket: showsSecondary ? Int(secondaryWidth.rounded()) : 0,
            reduceMotion: reduceMotion
        )
    }

    var body: some View {
        VStack(alignment: alignment, spacing: spacing) {
            marqueeRow(
                overflows: primaryOverflows,
                offset: primaryOffset,
                isScrolling: primaryScrolling,
                onMeasure: { primaryWidth = $0 },
                content: primary
            )

            if showsSecondary {
                marqueeRow(
                    overflows: secondaryOverflows,
                    offset: secondaryOffset,
                    isScrolling: secondaryScrolling,
                    onMeasure: { secondaryWidth = $0 },
                    content: secondary
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { updateContainerWidth(geo.size.width) }
                    .onChange(of: geo.size.width) { updateContainerWidth($0) }
            }
        }
        .task(id: loopKey) {
            resetImmediate()
            guard !reduceMotion, primaryOverflows || secondaryOverflows else { return }

            let primaryDistance = primaryWidth + gap
            let secondaryDistance = secondaryWidth + gap
            let primaryDuration = primaryOverflows ? max(1.0, Double(primaryDistance / speed)) : 0
            let secondaryDuration = secondaryOverflows ? max(1.0, Double(secondaryDistance / speed)) : 0

            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(pauseDuration))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }

                if primaryOverflows {
                    primaryScrolling = true
                    withAnimation(.linear(duration: primaryDuration)) {
                        primaryOffset = -primaryDistance
                    }
                }
                if secondaryOverflows {
                    secondaryScrolling = true
                    withAnimation(.linear(duration: secondaryDuration)) {
                        secondaryOffset = -secondaryDistance
                    }
                }

                if primaryOverflows && secondaryOverflows {
                    let shorter = min(primaryDuration, secondaryDuration)
                    let longer = max(primaryDuration, secondaryDuration)
                    do {
                        try await Task.sleep(for: .seconds(shorter))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }

                    if primaryDuration <= secondaryDuration {
                        resetPrimaryImmediate()
                    }
                    if secondaryDuration <= primaryDuration {
                        resetSecondaryImmediate()
                    }

                    let remaining = longer - shorter
                    if remaining > 0.01 {
                        do {
                            try await Task.sleep(for: .seconds(remaining))
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
                    }
                    resetImmediate()
                } else {
                    let duration = max(primaryDuration, secondaryDuration)
                    do {
                        try await Task.sleep(for: .seconds(duration))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    resetImmediate()
                }
            }
        }
    }

    @ViewBuilder
    private func marqueeRow<RowContent: View>(
        overflows: Bool,
        offset: CGFloat,
        isScrolling: Bool,
        onMeasure: @escaping (CGFloat) -> Void,
        @ViewBuilder content: () -> RowContent
    ) -> some View {
        let frameAlignment = Alignment(horizontal: alignment, vertical: .center)
        // Preserve intrinsic single-line height without forcing the row wider
        // than its container.
        content()
            .lineLimit(1)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .background {
                content()
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .background {
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { onMeasure(geo.size.width) }
                                .onChange(of: geo.size.width) { onMeasure($0) }
                        }
                    }
            }
            .overlay(alignment: frameAlignment) {
                if overflows && !reduceMotion && containerWidth > 1 {
                    HStack(spacing: gap) {
                        content().fixedSize(horizontal: true, vertical: false)
                        content().fixedSize(horizontal: true, vertical: false)
                    }
                    .offset(x: offset)
                    .frame(width: containerWidth, alignment: .leading)
                    .clipped()
                    .mask {
                        let leadingFade = isScrolling ? min(0.06, 10 / max(containerWidth, 1)) : 0
                        let trailingFade = min(0.10, 16 / max(containerWidth, 1))
                        LinearGradient(
                            stops: [
                                .init(color: leadingFade > 0 ? .clear : .black, location: 0),
                                .init(color: .black, location: leadingFade),
                                .init(color: .black, location: max(leadingFade, 1 - trailingFade)),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
                } else {
                    content()
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: frameAlignment)
                }
            }
    }

    private func updateContainerWidth(_ width: CGFloat) {
        if abs(width - containerWidth) > 0.5 {
            containerWidth = width
        }
    }

    private func resetPrimaryImmediate() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            primaryOffset = 0
            primaryScrolling = false
        }
    }

    private func resetSecondaryImmediate() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            secondaryOffset = 0
            secondaryScrolling = false
        }
    }

    private func resetImmediate() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            primaryOffset = 0
            secondaryOffset = 0
            primaryScrolling = false
            secondaryScrolling = false
        }
    }
}
