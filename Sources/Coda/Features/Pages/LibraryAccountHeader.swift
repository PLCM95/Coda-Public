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
}

/// The signed-in platforms and accounts at the top of the library: the avatars on
/// the left, the shown platform's mark and user name on the right, then four
/// round shortcuts.
struct LibraryAccountHeader<More: View>: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    /// The platform offered for sign-in when no account is in use.
    let loginProvider: MusicProvider
    let hasCollections: Bool
    let onLogin: () -> Void
    let onRecents: () -> Void
    let onDownloads: () -> Void
    let onCollections: () -> Void
    @ViewBuilder var more: () -> More

    @State private var selection: MusicProvider?

    /// The avatar's side, which is also the right column's height: the platform
    /// line sits on the avatar's top edge and the shortcuts on its bottom edge.
    static var height: CGFloat { 100 }

    private var current: Entry? {
        entries.first { $0.provider == selection } ?? entries.first
    }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.component) {
            LibraryAvatarFlow(entries: entries, current: current?.provider, side: Self.height) { selection = $0 }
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
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: current?.provider)
    }

    private var platformLine: some View {
        let provider = current?.provider ?? loginProvider
        return HStack(spacing: 6) {
            PlatformMark(provider: provider, size: 16)
            Text(provider.name)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
        }
        .frame(height: 16)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var nameLine: some View {
        if let current {
            Text(current.nickname)
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.tail)
                .id(current.provider)
                .transition(.opacity)
        } else {
            Button(action: onLogin) {
                Text("登录\(loginProvider.name)")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .buttonStyle(.plain)
        }
    }

    private var shortcuts: some View {
        // Equal gaps between the circles, so the row fills the column's width.
        HStack(spacing: 0) {
            // These push a page: static glass with a press scale, since interactive
            // glass keeps animating its touch response under the push on iOS 26.
            Button(action: onRecents) { LibraryShortcutCircle(icon: "clock") }
                .buttonStyle(.pressable)
                .accessibilityLabel("最近")
            Spacer(minLength: 8)
            Button(action: onDownloads) { LibraryShortcutCircle(icon: "arrow.down") }
                .buttonStyle(.pressable)
                .accessibilityLabel("下载")
            Spacer(minLength: 8)
            Button(action: onCollections) { LibraryShortcutCircle(icon: "star") }
                .buttonStyle(.pressable)
                .disabled(!hasCollections)
                .opacity(hasCollections ? 1 : 0.4)
                .accessibilityLabel("我的收藏")
                .accessibilityIdentifier("profileCollections")
            Spacer(minLength: 8)
            Menu { more() } label: { LibraryShortcutCircle(icon: "ellipsis", interactive: true) }
                #if os(macOS)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                #endif
                .accessibilityLabel("更多操作")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

/// One round icon-only shortcut.
private struct LibraryShortcutCircle: View {
    let icon: String
    /// Only the menu keeps the glass's own touch response; it opens in place.
    var interactive = false
    private let side: CGFloat = 48

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 20, weight: .semibold))
            .frame(width: side, height: side)
            #if os(macOS)
            .compatGlass(in: Circle())
            .contentShape(Rectangle())
            #else
            .compatGlass(interactive: interactive, in: Circle())
            .contentShape(Circle())
            #endif
    }
}

/// The signed-in accounts' avatars as an overlapping stack. The shown account sits in
/// front; a tap or a horizontal swipe brings the next one forward.
private struct LibraryAvatarFlow: View {
    typealias Entry = LibraryAccountEntry

    let entries: [Entry]
    let current: MusicProvider?
    let side: CGFloat
    let select: (MusicProvider) -> Void

    private let step: CGFloat = 14
    private let maxBehind = 2

    private var index: Int { entries.firstIndex { $0.provider == current } ?? 0 }

    var body: some View {
        let behind = min(entries.count - 1, maxBehind)
        ZStack(alignment: .leading) {
            if entries.isEmpty {
                placeholder
                    .frame(width: side, height: side)
                    .clipShape(Circle())
            }
            ForEach(Array(entries.enumerated()), id: \.element.id) { offset, entry in
                let depth = (offset - index + entries.count) % entries.count
                if depth <= behind {
                    avatar(entry)
                        .frame(width: side, height: side)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.background, lineWidth: depth == 0 ? 0 : 2))
                        .scaleEffect(1 - CGFloat(depth) * 0.12, anchor: .trailing)
                        .offset(x: CGFloat(depth) * step)
                        .opacity(depth == 0 ? 1 : 0.75 - Double(depth) * 0.15)
                        .zIndex(Double(entries.count - depth))
                }
            }
        }
        .frame(width: side + CGFloat(max(behind, 0)) * step, height: side, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { advance(by: 1) }
        .gesture(
            DragGesture(minimumDistance: 12)
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    advance(by: value.translation.width < 0 ? 1 : -1)
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entries.isEmpty ? String(localized: "未登录") : entries[index].nickname)
        .accessibilityValue(entries.isEmpty ? "" : entries[index].provider.name)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: advance(by: 1)
            case .decrement: advance(by: -1)
            @unknown default: break
            }
        }
    }

    private func advance(by delta: Int) {
        guard entries.count > 1 else { return }
        select(entries[(index + delta + entries.count) % entries.count].provider)
    }

    @ViewBuilder
    private func avatar(_ entry: Entry) -> some View {
        CachedAsyncImage(url: entry.avatarURL.flatMap { $0.resizedImageURL(160) ?? URL(string: $0) }) { placeholder }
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
