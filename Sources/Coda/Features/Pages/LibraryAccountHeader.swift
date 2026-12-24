import SwiftUI

/// One signed-in platform's account as the library header shows it.
struct LibraryAccountEntry: Identifiable, Equatable {
    let provider: MusicProvider
    let nickname: String
    let avatarURL: String?
    var id: MusicProvider { provider }
}

extension LibraryAccountEntry {
    /// Every signed-in, enabled account, in the user's platform order.
    @MainActor static var enabled: [LibraryAccountEntry] {
        let mode = AggregateMode.shared, account = AccountStore.shared
        return mode.providers.compactMap { provider in
            if provider == account.provider, let profile = account.profile {
                return LibraryAccountEntry(provider: provider, nickname: profile.nickname, avatarURL: profile.avatarUrl)
            }
            guard let item = mode.account(of: provider) else { return nil }
            return LibraryAccountEntry(provider: provider, nickname: item.nickname, avatarURL: item.avatarURL)
        }
    }

    #if os(iOS)
    /// Returns the active primary platform's avatar URL, falling back to the first signed-in entry.
    static func activeAvatarURL(in entries: [LibraryAccountEntry], activeProvider: MusicProvider) -> String? {
        entries.first(where: { $0.provider == activeProvider })?.avatarURL ?? entries.first?.avatarURL
    }

    /// Switches the global primary platform to `provider` and pins it to the top
    /// of the platform order (matching Settings' account order).
    @MainActor static func switchPrimaryProvider(_ provider: MusicProvider) {
        let mode = AggregateMode.shared
        mode.pinToTop(provider)
        let account = AccountStore.shared
        guard provider != account.provider, let item = mode.account(of: provider) else { return }
        Task {
            do { try await MusicAccountManager.shared.makeBase(item) }
            catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }
    #endif
}

/// A shortcut beyond the primary buttons: a labeled capsule where the
/// header has room, else an item of its "more" menu.
struct LibraryShortcut: Identifiable {
    let title: String
    let icon: String
    var isDisabled: Bool = false
    let action: () -> Void
    var id: String { icon }
}

/// Every signed-in platform at the top of the library at once.
/// On iOS compact/narrow widths, centers a circularly stacked avatar picker with
/// 6 icon shortcuts underneath; on iPad wide, keeps the left-aligned layout with
/// fanned clickable avatars and adaptive capsule shortcuts. macOS is unchanged.
struct LibraryAccountHeader: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let hasCollections: Bool
    let onLogin: () -> Void
    let onRecents: () -> Void
    let onDownloads: () -> Void
    let onCollections: () -> Void
    /// Shortcuts that sit behind "more" where the row is narrow.
    let extras: [LibraryShortcut]

    #if os(iOS)
    /// Current global primary platform, kept front-and-center in the avatar stack.
    var activeProvider: MusicProvider? = nil
    /// Switches the global primary platform when the user picks an avatar.
    var onSelectProvider: ((MusicProvider) -> Void)? = nil
    /// Opens the local-only 「我喜欢的音乐」 page; never disabled, as
    /// local favorites need no account.
    var onLiked: (() -> Void)? = nil
    /// Shortcuts that always stay inside the trailing `...` menu on iPad wide (e.g. 排行).
    var menuExtras: [LibraryShortcut] = []
    #endif

    @State private var width: CGFloat = 0
    @State private var shortcutsWidth: CGFloat = 0
    /// The labeled rows' natural widths, read off `shortcutRulers`.
    @State private var fullRowWidth: CGFloat = .infinity
    @State private var mainRowWidth: CGFloat = .infinity
    #if os(iOS)
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @State private var isAvatarExpanded = false
    @State private var optimisticProvider: MusicProvider?
    @State private var stableEntries: [Entry] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    /// The avatar's side, which is also the right column's height on wide layouts.
    static var height: CGFloat { 100 }
    /// From this width on, every account's avatar is laid out side by side.
    private static let wideWidth: CGFloat = 600

    private var isWide: Bool { width >= Self.wideWidth }

    #if os(iOS)
    /// Compact iPhone / iPad split-view uses the centered vertical layout.
    private var usesCenteredLayout: Bool {
        width > 0 ? width < Self.wideWidth : UIDevice.current.userInterfaceIdiom == .phone
    }

    /// Keep the avatar list stable while `makeBase` briefly transitions the active
    /// session, so `ForEach` never drops and re-inserts an avatar mid-animation.
    private var displayedEntries: [Entry] {
        if accountManager.isSwitching, !stableEntries.isEmpty {
            return stableEntries
        }
        return entries
    }

    private var activeEntry: Entry? {
        let list = displayedEntries
        let target = optimisticProvider ?? activeProvider
        if let target, let match = list.first(where: { $0.provider == target }) {
            return match
        }
        return list.first
    }

    private var activeIndex: Int {
        guard let activeEntry else { return 0 }
        return displayedEntries.firstIndex(of: activeEntry) ?? 0
    }

    /// All 6 iOS top-level shortcuts in the confirmed order:
    /// 喜欢 · 历史 · 下载 · 收藏 · 云盘 · 报告
    private var iosSixShortcuts: [LibraryShortcut] {
        var items: [LibraryShortcut] = []
        if let onLiked {
            items.append(LibraryShortcut(title: String(localized: "喜欢"), icon: "heart", action: onLiked))
        }
        items.append(LibraryShortcut(title: String(localized: "历史"), icon: "clock", action: onRecents))
        items.append(LibraryShortcut(title: String(localized: "下载"), icon: "arrow.down", action: onDownloads))
        items.append(LibraryShortcut(title: String(localized: "收藏"), icon: "star", isDisabled: !hasCollections, action: onCollections))
        items.append(contentsOf: extras)
        return items
    }
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            if usesCenteredLayout {
                centeredBody
            } else {
                wideBody
            }
            #else
            wideBody
            #endif
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        #if os(iOS)
        .onAppear {
            if !entries.isEmpty { stableEntries = entries }
        }
        .onChange(of: entries) { updated in
            if !accountManager.isSwitching, !updated.isEmpty {
                stableEntries = updated
            }
            if updated.count <= 5 && isAvatarExpanded { isAvatarExpanded = false }
        }
        .onChange(of: activeProvider) { updated in
            if optimisticProvider == nil || updated == optimisticProvider {
                optimisticProvider = nil
            }
        }
        .onChange(of: accountManager.isSwitching) { switching in
            if !switching {
                if !entries.isEmpty { stableEntries = entries }
                optimisticProvider = nil
            }
        }
        #endif
    }

    // MARK: - Wide / macOS horizontal layout

    private var wideBody: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.component) {
            #if os(iOS)
            LibraryAvatarStack(
                entries: entries,
                side: Self.height,
                fansOut: isWide,
                activeProvider: activeEntry?.provider,
                onSelectProvider: onSelectProvider
            )
            #else
            LibraryAvatarStack(entries: entries, side: Self.height, fansOut: isWide)
            #endif
            VStack(alignment: .leading, spacing: 0) {
                platformLine
                Spacer(minLength: 2)
                nameLine
                Spacer(minLength: 2)
                shortcuts
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: Self.height)
    }

    // MARK: - iOS centered compact layout

    #if os(iOS)
    private var centeredBody: some View {
        VStack(spacing: 2) {
            CenteredCircularAvatarPicker(
                entries: displayedEntries,
                activeIndex: activeIndex,
                isExpanded: $isAvatarExpanded,
                onLogin: onLogin,
                onSelect: { provider in
                    withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8)) {
                        optimisticProvider = provider
                        if displayedEntries.count > 5 {
                            isAvatarExpanded = false
                        }
                    }
                    if provider != activeProvider {
                        onSelectProvider?(provider)
                    }
                }
            )

            nameLine

            centeredShortcutsRow
                .padding(.top, 12)
        }
        .frame(maxWidth: .infinity)
    }

    /// 6 circular buttons filling the width with tight, balanced spacing.
    /// When `menuExtras` (e.g. 排行) is present, the 6th slot becomes `...` holding
    /// the overflow items + `menuExtras` so the row stays cleanly at 6 large buttons.
    private var centeredShortcutsRow: some View {
        let items = iosSixShortcuts
        let hasOverflow = !menuExtras.isEmpty
        let directItems = hasOverflow ? Array(items.prefix(5)) : items
        let overflowItems = hasOverflow ? (Array(items.dropFirst(5)) + menuExtras) : []
        let buttonSide: CGFloat = width > 0 ? min(50, max(44, floor((width - 5 * 8) / 6))) : 48
        return HStack(alignment: .top, spacing: 0) {
            ForEach(Array(directItems.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Spacer(minLength: 4) }
                Button(action: item.action) {
                    VStack(spacing: 6) {
                        LibraryShortcutCircle(icon: item.icon, side: buttonSide)
                        Text(item.title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(minWidth: buttonSide)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .disabled(item.isDisabled)
                .opacity(item.isDisabled ? 0.4 : 1)
                .accessibilityLabel(item.title)
                .accessibilityIdentifier(shortcutIdentifier(for: item.icon))
            }
            if !overflowItems.isEmpty {
                Spacer(minLength: 4)
                moreMenu(items: overflowItems, side: buttonSide, title: String(localized: "更多"))
            }
        }
        .foregroundStyle(.primary)
    }

    private func shortcutIdentifier(for icon: String) -> String {
        switch icon {
        case "heart": return "profileLikedSongs"
        case "star": return "profileCollections"
        default: return "profileShortcut-\(icon)"
        }
    }
    #endif

    // MARK: - Platform & Name lines (wide / macOS)

    @ViewBuilder
    private var platformLine: some View {
        Group {
            #if os(iOS)
            if let active = activeEntry {
                HStack(spacing: 6) {
                    PlatformMark(provider: active.provider, size: 16)
                    Text(active.provider.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 6) {
                    AppIconImage(cornerRadius: 4)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    Text(verbatim: "Coda")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            #else
            if entries.count > 1 {
                HStack(spacing: 6) {
                    ForEach(entries) { PlatformMark(provider: $0.provider, size: 16) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(entries.map(\.provider.name).joined(separator: "、"))
            } else if let provider = entries.first?.provider {
                HStack(spacing: 6) {
                    PlatformMark(provider: provider, size: 16)
                    Text(provider.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 6) {
                    AppIconImage(cornerRadius: 4)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    Text(verbatim: "Coda")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            #endif
        }
        .frame(height: 16)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var nameLine: some View {
        #if os(iOS)
        let displayed = activeEntry
        #else
        let displayed = entries.first
        #endif
        if let first = displayed {
            Text(first.nickname)
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.tail)
        } else {
            Button(action: onLogin) {
                Text("登录 Coda")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Adaptive shortcuts (wide / macOS)

    /// The widest row that fits: every shortcut labeled, then the three main ones
    /// labeled with the rest behind "more", then circles.
    ///
    /// Not a `ViewThatFits`: it rebuilds its candidates on every measurement, and
    /// on iOS 18 a `Menu` among them invalidates the layout each time it is
    /// rebuilt. The library tab stays mounted, so that loop held the main thread
    /// at 100% CPU on every page from launch on. Static labels are measured
    /// instead, and only the row on screen is ever built.
    private var shortcuts: some View {
        Group {
            if fullRowWidth <= shortcutsWidth {
                labeledRow(includingExtras: true)
            } else if mainRowWidth <= shortcutsWidth {
                labeledRow(includingExtras: false)
            } else {
                circleRow
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        // `minWidth: 0` keeps a wide row from stretching the width it is chosen by.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shortcutsWidth = $0 }
        .background { shortcutRulers }
    }

    private var shortcutRulers: some View {
        ZStack {
            labeledRowRuler(includingExtras: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullRowWidth = $0 }
            labeledRowRuler(includingExtras: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { mainRowWidth = $0 }
        }
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// `labeledRow`'s size without its buttons, menu and glass.
    private func labeledRowRuler(includingExtras: Bool) -> some View {
        HStack(spacing: Self.labeledRowSpacing) {
            #if os(iOS)
            let items = iosSixShortcuts
            let primary = Array(items.prefix(3))
            let secondary = Array(items.dropFirst(3))
            ForEach(primary) { LibraryShortcutCapsuleLabel(title: $0.title, icon: $0.icon) }
            if includingExtras {
                ForEach(secondary) { LibraryShortcutCapsuleLabel(title: $0.title, icon: $0.icon) }
                if !menuExtras.isEmpty {
                    Color.clear.frame(width: LibraryShortcutCapsule.height, height: LibraryShortcutCapsule.height)
                }
            } else if !secondary.isEmpty || !menuExtras.isEmpty {
                Color.clear.frame(width: LibraryShortcutCapsule.height, height: LibraryShortcutCapsule.height)
            }
            #else
            LibraryShortcutCapsuleLabel(title: String(localized: "历史"), icon: "clock")
            LibraryShortcutCapsuleLabel(title: String(localized: "下载"), icon: "arrow.down")
            LibraryShortcutCapsuleLabel(title: String(localized: "收藏"), icon: "star")
            if includingExtras {
                ForEach(extras) { LibraryShortcutCapsuleLabel(title: $0.title, icon: $0.icon) }
            } else if !extras.isEmpty {
                Color.clear.frame(width: LibraryShortcutCapsule.height, height: LibraryShortcutCapsule.height)
            }
            #endif
        }
        .fixedSize()
    }

    private static let labeledRowSpacing: CGFloat = 8

    // These push a page: static glass with a press scale, since interactive glass
    // keeps animating its touch response under the push on iOS 26.
    private func labeledRow(includingExtras: Bool) -> some View {
        HStack(spacing: Self.labeledRowSpacing) {
            #if os(iOS)
            let items = iosSixShortcuts
            let primary = Array(items.prefix(3))
            let secondary = Array(items.dropFirst(3))
            ForEach(primary) { item in
                Button(action: item.action) { LibraryShortcutCapsule(title: item.title, icon: item.icon) }
                    .buttonStyle(.pressable)
                    .disabled(item.isDisabled)
                    .opacity(item.isDisabled ? 0.4 : 1)
                    .accessibilityIdentifier(shortcutIdentifier(for: item.icon))
            }
            if includingExtras {
                ForEach(secondary) { item in
                    Button(action: item.action) { LibraryShortcutCapsule(title: item.title, icon: item.icon) }
                        .buttonStyle(.pressable)
                        .disabled(item.isDisabled)
                        .opacity(item.isDisabled ? 0.4 : 1)
                        .accessibilityIdentifier(shortcutIdentifier(for: item.icon))
                }
                if !menuExtras.isEmpty {
                    moreMenu(items: menuExtras, side: LibraryShortcutCapsule.height)
                }
            } else {
                let overflow = secondary + menuExtras
                if !overflow.isEmpty {
                    moreMenu(items: overflow, side: LibraryShortcutCapsule.height)
                }
            }
            #else
            Button(action: onRecents) { LibraryShortcutCapsule(title: String(localized: "历史"), icon: "clock") }
                .buttonStyle(.pressable)
            Button(action: onDownloads) { LibraryShortcutCapsule(title: String(localized: "下载"), icon: "arrow.down") }
                .buttonStyle(.pressable)
            collectionsButton { LibraryShortcutCapsule(title: String(localized: "收藏"), icon: "star") }
            if includingExtras {
                ForEach(extras) { extra in
                    Button(action: extra.action) { LibraryShortcutCapsule(title: extra.title, icon: extra.icon) }
                        .buttonStyle(.pressable)
                        .disabled(extra.isDisabled)
                        .opacity(extra.isDisabled ? 0.4 : 1)
                }
            } else if !extras.isEmpty {
                moreMenu(items: extras, side: LibraryShortcutCapsule.height)
            }
            #endif
        }
        .fixedSize()
    }

    private var circleRow: some View {
        // Equal gaps between the circles, so the row fills the column's width.
        HStack(spacing: 0) {
            #if os(iOS)
            let items = iosSixShortcuts
            let primary = Array(items.prefix(3))
            let overflow = Array(items.dropFirst(3)) + menuExtras
            ForEach(Array(primary.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Spacer(minLength: 8) }
                Button(action: item.action) { LibraryShortcutCircle(icon: item.icon) }
                    .buttonStyle(.pressable)
                    .disabled(item.isDisabled)
                    .opacity(item.isDisabled ? 0.4 : 1)
                    .accessibilityLabel(item.title)
                    .accessibilityIdentifier(shortcutIdentifier(for: item.icon))
            }
            if !overflow.isEmpty {
                Spacer(minLength: 8)
                moreMenu(items: overflow, side: 48)
            }
            #else
            Button(action: onRecents) { LibraryShortcutCircle(icon: "clock") }
                .buttonStyle(.pressable)
                .accessibilityLabel("历史")
            Spacer(minLength: 8)
            Button(action: onDownloads) { LibraryShortcutCircle(icon: "arrow.down") }
                .buttonStyle(.pressable)
                .accessibilityLabel("下载")
            Spacer(minLength: 8)
            collectionsButton { LibraryShortcutCircle(icon: "star") }
            if !extras.isEmpty {
                Spacer(minLength: 8)
                moreMenu(items: extras, side: 48)
            }
            #endif
        }
    }

    #if os(macOS)
    private func collectionsButton(@ViewBuilder label: () -> some View) -> some View {
        Button(action: onCollections, label: label)
            .buttonStyle(.pressable)
            .disabled(!hasCollections)
            .opacity(hasCollections ? 1 : 0.4)
            .accessibilityLabel("收藏")
            .accessibilityIdentifier("profileCollections")
    }
    #endif

    private func moreMenu(items: [LibraryShortcut], side: CGFloat, title: String? = nil) -> some View {
        Menu {
            ForEach(items) { extra in
                Button(action: extra.action) { Label(extra.title, systemImage: extra.icon) }
                    .disabled(extra.isDisabled)
            }
        } label: {
            if let title {
                VStack(spacing: 6) {
                    LibraryShortcutCircle(icon: "ellipsis", interactive: true, side: side)
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(minWidth: side)
                .contentShape(Rectangle())
            } else {
                LibraryShortcutCircle(icon: "ellipsis", interactive: true, side: side)
            }
        }
        #if os(macOS)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        #else
        .tint(.primary)
        #endif
        .accessibilityLabel("更多操作")
    }
}

// MARK: - Centered Circular Avatar Picker (iOS compact)

#if os(iOS)
/// Centered avatar stack with symmetric circular stacking around the active platform.
/// Tapping expands a horizontally scrollable platform picker; choosing a platform
/// switches the global primary platform and returns that avatar to center front.
private struct CenteredCircularAvatarPicker: View {
    let entries: [LibraryAccountEntry]
    let activeIndex: Int
    @Binding var isExpanded: Bool
    let onLogin: () -> Void
    let onSelect: (MusicProvider) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var containerWidth: CGFloat = 0
    @State private var panOffset: CGFloat = 0
    @GestureState private var dragDelta: CGFloat = 0

    private static let avatarSize: CGFloat = 96
    private static let expandedScale: CGFloat = 64.0 / 96.0
    private static let collapsedStep: CGFloat = 40
    private static let expandedStep: CGFloat = 78
    private static let stackedHeight: CGFloat = 100
    private static let spreadHeight: CGFloat = 104
    /// Collapse into a circular stack only when there are 6 or more platforms.
    private static let stackThreshold = 6

    private var isAlwaysSpread: Bool {
        entries.count > 1 && entries.count < Self.stackThreshold
    }

    private var showsSpread: Bool {
        isAlwaysSpread || isExpanded
    }

    var body: some View {
        ZStack {
            if entries.isEmpty {
                Button(action: onLogin) {
                    placeholderAvatar(side: Self.avatarSize)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("登录 Coda")
            } else {
                unifiedAvatarRow
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: showsSpread ? Self.spreadHeight : Self.stackedHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
        .onChange(of: isExpanded) { expanded in
            if !expanded {
                withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.82)) {
                    panOffset = 0
                }
            }
        }
        .onChange(of: activeIndex) { _ in
            guard panOffset != 0 else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8)) {
                panOffset = 0
            }
        }
    }

    /// Single persistent avatar layer: up to 5 platforms stay spread side-by-side
    /// around the active center; 6+ platforms stack symmetrically and spread outward on tap.
    private var unifiedAvatarRow: some View {
        let n = entries.count
        let spread = showsSpread
        let offsets = entries.indices.map { Self.signedCircularOffset(index: $0, center: activeIndex, count: n) }
        let spreadStep: CGFloat = {
            guard isAlwaysSpread, n > 1, containerWidth > 0 else { return Self.expandedStep }
            let fit = (containerWidth - 72) / CGFloat(n - 1)
            return min(Self.expandedStep, max(62, fit))
        }()
        let rawMinOffset = CGFloat(offsets.min() ?? 0) * spreadStep
        let rawMaxOffset = CGFloat(offsets.max() ?? 0) * spreadStep
        // When ≤ 5 platforms stay spread side-by-side, center the whole group so even counts
        // (2 or 4) sit symmetrically instead of leaning to the right.
        let centerShift: CGFloat = isAlwaysSpread ? (rawMinOffset + rawMaxOffset) / 2 : 0
        let minOffset = rawMinOffset - centerShift
        let maxOffset = rawMaxOffset - centerShift
        let halfVisible = max(0, (containerWidth - 76) / 2)
        let minPan = min(0, halfVisible - maxOffset)
        let maxPan = max(0, -halfVisible - minOffset)
        let effectivePan = spread ? max(minPan, min(maxPan, panOffset + dragDelta)) : 0

        let activeProviderID = entries.indices.contains(activeIndex) ? entries[activeIndex].id : nil
        let animationKey = "\(spread)|\(activeProviderID?.rawValue ?? "")"

        return ZStack {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let offset = offsets[index]
                let depth = abs(offset)
                let isActive = depth == 0

                let x = CGFloat(offset) * (spread ? spreadStep : Self.collapsedStep) - centerShift + effectivePan
                let y: CGFloat = spread ? -10 : 0
                let scale: CGFloat = spread
                    ? (isActive ? Self.expandedScale * 1.08 : Self.expandedScale * 0.90)
                    : (isActive ? 1.0 : max(0.72, 1.0 - CGFloat(depth) * 0.14))
                let opacity: Double = spread
                    ? 1.0
                    : (isActive ? 1.0 : max(0.55, 1.0 - Double(depth) * 0.22))

                Button {
                    guard n > 1 else { return }
                    if spread {
                        if isAlwaysSpread, isActive { return }
                        onSelect(entry.provider)
                    } else {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8)) {
                            isExpanded = true
                        }
                    }
                } label: {
                    avatarCircle(for: entry, side: Self.avatarSize)
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    spread && isActive ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.background),
                                    lineWidth: spread && isActive ? 3.5 : (isActive ? 2.5 : 2)
                                )
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if isActive || spread {
                                PlatformMark(provider: entry.provider, size: 22)
                                    .padding(3)
                                    .background(.regularMaterial, in: Circle())
                                    .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                                    .offset(x: 2, y: 2)
                            }
                        }
                        .contentShape(Circle())
                        .scaleEffect(scale)
                        .overlay(alignment: .bottom) {
                            Text(entry.provider.name)
                                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                                .foregroundStyle(isActive ? .primary : .secondary)
                                .lineLimit(1)
                                .frame(width: 72)
                                .offset(y: 6)
                                .opacity(spread ? 1 : 0)
                                .allowsHitTesting(false)
                        }
                }
                .buttonStyle(.plain)
                .offset(x: x, y: y)
                .opacity(opacity)
                .zIndex(Double(n - depth) + (isActive ? 1 : 0))
                .accessibilityLabel(spread ? entry.provider.name : (n > 1 ? String(localized: "切换当前平台") : entry.nickname))
                .accessibilityAddTraits(spread && isActive ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 10)
                .updating($dragDelta) { value, state, _ in
                    state = value.translation.width
                }
                .onEnded { value in
                    let target = panOffset + value.predictedEndTranslation.width * 0.4
                    withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84)) {
                        panOffset = max(minPan, min(maxPan, target))
                    }
                },
            including: (spread && maxPan > minPan) ? .gesture : .subviews
        )
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8), value: animationKey)
    }

    /// Maps each index into `[-floor((count-1)/2) ... +ceil((count-1)/2)]` so `center`
    /// is always `0` and the remaining items distribute symmetrically left and right.
    private static func signedCircularOffset(index: Int, center: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        var delta = (index - center + count) % count
        if delta > count / 2 { delta -= count }
        return delta
    }

    private func avatarCircle(for entry: LibraryAccountEntry, side: CGFloat) -> some View {
        CachedAsyncImage(url: entry.avatarURL.flatMap(URL.init(string:)), animated: false) {
            placeholderAvatar(side: side)
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
    }

    private func placeholderAvatar(side: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "person.fill")
                .font(.system(size: side * 0.4))
                .foregroundStyle(.secondary)
        }
        .frame(width: side, height: side)
        .clipShape(Circle())
    }
}
#endif

// MARK: - Shortcut surfaces

/// One round icon-only shortcut.
private struct LibraryShortcutCircle: View {
    let icon: String
    /// Only the menu keeps the glass's own touch response; it opens in place.
    var interactive = false
    var side: CGFloat = 48

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: side * 20 / 48, weight: .semibold))
            .frame(width: side, height: side)
            .libraryGlass(in: Circle(), interactive: interactive)
    }
}

/// One shortcut as an icon and its name in a capsule, for wide headers.
private struct LibraryShortcutCapsule: View {
    static let height: CGFloat = 44
    let title: String
    let icon: String

    var body: some View {
        LibraryShortcutCapsuleLabel(title: title, icon: icon)
            .libraryGlass(in: Capsule())
    }
}

/// The capsule's content at its full size, without the glass.
private struct LibraryShortcutCapsuleLabel: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: LibraryShortcutCapsule.height)
    }
}

extension View {
    /// The one surface every button of the library page sits on. On iOS before 26
    /// the glass does not take taps, so the shape does (see AGENTS.md).
    func libraryGlass(in shape: some Shape, interactive: Bool = false) -> some View {
        #if os(macOS)
        compatGlass(in: shape)
            .contentShape(Rectangle())
        #else
        compatGlass(interactive: interactive, in: shape)
            .contentShape(shape)
        #endif
    }
}

/// Every signed-in account's avatar, fanned side by side on wide headers.
/// On iOS wide (iPad), each fanned avatar is tappable to switch the active platform.
private struct LibraryAvatarStack: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let side: CGFloat
    let fansOut: Bool
    #if os(iOS)
    var activeProvider: MusicProvider? = nil
    var onSelectProvider: ((MusicProvider) -> Void)? = nil
    #endif

    private var step: CGFloat { fansOut ? side * 0.42 : 14 }
    private var shownBehind: Int { min(max(entries.count - 1, 0), fansOut ? entries.count : 2) }

    var body: some View {
        let behind = shownBehind
        ZStack(alignment: .leading) {
            if entries.isEmpty {
                placeholder
                    .frame(width: side, height: side)
                    .clipShape(Circle())
            }
            ForEach(Array(entries.prefix(behind + 1).enumerated()), id: \.element.id) { depth, entry in
                #if os(iOS)
                let isActive = activeProvider == nil ? depth == 0 : entry.provider == activeProvider
                let avatarView = avatar(entry)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay(
                        Circle().strokeBorder(
                            isActive && entries.count > 1 ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.background),
                            lineWidth: isActive && entries.count > 1 ? 2.5 : (depth == 0 ? 0 : 2)
                        )
                    )
                    .scaleEffect(fansOut ? (isActive ? 1.0 : 0.92) : 1 - CGFloat(depth) * 0.12, anchor: .trailing)
                    .opacity(fansOut ? (isActive ? 1 : 0.8) : (depth == 0 ? 1 : 0.75 - Double(depth) * 0.15))

                if fansOut, entries.count > 1, let onSelectProvider {
                    Button {
                        onSelectProvider(entry.provider)
                    } label: {
                        avatarView
                            .contentShape(Circle())
                    }
                    .buttonStyle(.pressable)
                    .offset(x: CGFloat(depth) * step)
                    .zIndex(isActive ? Double(entries.count + 2) : Double(entries.count - depth))
                    .accessibilityLabel(entry.provider.name)
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                } else {
                    avatarView
                        .offset(x: CGFloat(depth) * step)
                        .zIndex(isActive ? Double(entries.count + 2) : Double(entries.count - depth))
                }
                #else
                avatar(entry)
                    .frame(width: side, height: side)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.background, lineWidth: depth == 0 ? 0 : 2))
                    .scaleEffect(fansOut ? 1 : 1 - CGFloat(depth) * 0.12, anchor: .trailing)
                    .offset(x: CGFloat(depth) * step)
                    .opacity(fansOut || depth == 0 ? 1 : 0.75 - Double(depth) * 0.15)
                    .zIndex(Double(entries.count - depth))
                #endif
            }
        }
        .frame(width: side + CGFloat(behind) * step, height: side, alignment: .leading)
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: fansOut)
        #if os(iOS)
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: activeProvider)
        #else
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entries.isEmpty ? String(localized: "未登录") : entries.map(\.nickname).joined(separator: "、"))
        #endif
    }

    @ViewBuilder
    private func avatar(_ entry: Entry) -> some View {
        CachedAsyncImage(url: entry.avatarURL.flatMap(URL.init(string:)), animated: false) { placeholder }
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "person.fill")
                .font(.system(size: side * 0.4))
                .foregroundStyle(.secondary)
        }
    }
}
