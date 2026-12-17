import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The landscape bar and back button are the main window's, drawn above Cover Flow so
/// they stay put while it is pushed in and out. While a row is up they act through it.
@MainActor
final class CoverFlowControls {
    static let shared = CoverFlowControls()
    private(set) var select: ((LandscapeShortcut) -> Void)?
    private(set) var back: (() -> Void)?
    private var owner: UUID?

    var isAttached: Bool { owner != nil }

    func attach(_ owner: UUID, select: @escaping (LandscapeShortcut) -> Void, back: (() -> Void)?) {
        self.owner = owner
        self.select = select
        self.back = back
    }

    func detach(_ owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        select = nil
        back = nil
    }
}

/// Which way pages are being pushed. It rests at forward, as for a page pushed by a tap.
enum PageSlideDirection {
    /// For what comes in. Rests at forward once a push is over.
    nonisolated(unsafe) static var forward = true
    /// For what goes out: the last push's direction, never reset, since a view on its
    /// way out may still be moving when the next update comes.
    nonisolated(unsafe) static var leavingForward = true
}

/// Pushes Cover Flow in or out as one piece. The side is read on every frame,
/// not baked into the transition: a view on its way out keeps the transition it had
/// before the change, which would send it the way the previous push went.
struct CoverFlowPush: GeometryEffect {
    /// Cover Flow pushes its own picture away with Core Animation (`CoverFlowOverlay.exit`):
    /// the view on its way out then only stays in place until the push is over.
    /// The Cover Flow doing so, while it does.
    nonisolated(unsafe) static var drawnByLayer: UUID?

    /// 0 in place, 1 a full width aside.
    var phase: CGFloat
    let leaving: Bool

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        guard Self.drawnByLayer == nil else { return ProjectionTransform() }
        // Going forward it comes in from the right and leaves to the left; back, the reverse.
        let forward = leaving ? PageSlideDirection.leavingForward : PageSlideDirection.forward
        let side: CGFloat = forward == leaving ? -1 : 1
        return ProjectionTransform(CGAffineTransform(translationX: side * phase * size.width, y: 0))
    }
}

private struct PushedDestinationKey: EnvironmentKey {
    static let defaultValue: Destination? = nil
}

extension EnvironmentValues {
    /// The navigation entry a pushed page belongs to, even after it shows another platform's page.
    var pushedDestination: Destination? {
        get { self[PushedDestinationKey.self] }
        set { self[PushedDestinationKey.self] = newValue }
    }
}

extension View {
    /// Offers a detail page's songs to Cover Flow across iPhone, iPad, and Mac.
    func phoneCoverFlow(title: String, tracks: [Track], isLoading: Bool, cover: String?, source: PlaySource, context: PlayContext?) -> some View {
        modifier(CoverFlowSongsPublisher(songs: .init(title: title, tracks: tracks, isLoading: isLoading, cover: cover, source: source, context: context)))
    }
}

struct PhoneFlowSongs: Equatable {
    /// Shown centered above the row.
    let title: String
    let tracks: [Track]
    /// More than these may still come; without it an empty page has nothing to lay out.
    let isLoading: Bool
    /// Stands in for songs without a cover.
    let cover: String?
    let source: PlaySource
    let context: PlayContext?
}

/// The detail pages' songs, by navigation entry.
@MainActor
final class PhoneFlowCenter: ObservableObject {
    static let shared = PhoneFlowCenter()
    @Published private(set) var songs: [Destination: PhoneFlowSongs] = [:]
    #if os(iOS)
    /// Platform filter shared between `LikedSongsView` and its Cover Flow overlay (`nil` = all platforms).
    @Published var likedSongsProvider: MusicProvider?
    #endif
    /// Where each row stopped.
    var focus: [CoverFlowOverlay.Page: String] = [:]
    private var order: [Destination] = []
    private var cards: [Destination: [CoverFlowItem]] = [:]

    /// Laid out once per list, so turning a long one stays smooth.
    func cards(of destination: Destination) -> [CoverFlowItem] {
        if let known = cards[destination] { return known }
        guard let songs = songs[destination] else { return [] }
        let built = CoverFlowItem.songs(songs)
        cards[destination] = built
        return built
    }

    func publish(_ value: PhoneFlowSongs, for destination: Destination) {
        order.removeAll { $0 == destination }
        order.append(destination)
        // Only pages still on a navigation stack are asked for; the rest fade out of use.
        while order.count > 12 {
            let oldest = order.removeFirst()
            songs[oldest] = nil
            cards[oldest] = nil
        }
        guard songs[destination] != value else { return }
        if songs[destination]?.tracks != value.tracks || songs[destination]?.cover != value.cover { cards[destination] = nil }
        songs[destination] = value
    }
}

private struct CoverFlowSongsPublisher: ViewModifier {
    let songs: PhoneFlowSongs
    @Environment(\.pushedDestination) private var destination

    func body(content: Content) -> some View {
        content
            .onAppear { publish(songs) }
            .onChange(of: songs, perform: publish)
    }

    private func publish(_ songs: PhoneFlowSongs) {
        guard let destination else { return }
        PhoneFlowCenter.shared.publish(songs, for: destination)
    }
}

typealias PhoneCoverFlow = CoverFlowOverlay

/// Full-canvas Cover Flow over the active tab or pushed detail page:
/// the playlists of 音乐库, the albums of 我的收藏, or the songs of a playlist,
/// an album, 最近播放, 已下载, or 音乐云盘. Shared by iPhone landscape, iPad, and Mac.
struct CoverFlowOverlay: View {
    enum Page: Hashable {
        case playlists, albums
        case songs(Destination)

        init?(tab: IOSTab, path: [Destination]) {
            switch path.last {
            case nil:
                guard tab == .library else { return nil }
                self = .playlists
            case .collections?: self = .albums
            case .playlist?, .radarPlaylist?, .album?, .daily?, .likedSongs?, .recents?, .cloud?, .downloaded?,
                 .sidebar(.playlist)?, .sidebar(.daily)?, .sidebar(.likedSongs)?, .sidebar(.recents)?,
                 .sidebar(.cloud)?, .sidebar(.downloaded)?:
                self = .songs(path[path.count - 1])
            case .aggregate(let page)?:
                // 聚合首页的歌曲列表与歌单页一致；歌单、专辑和歌手宫格仍是普通页面。
                switch page {
                case .daily, .liked: self = .songs(path[path.count - 1])
                case .discovery(let provider, let slot) where provider.showsSongRows(slot): self = .songs(path[path.count - 1])
                default: return nil
                }
            default: return nil
            }
        }

        /// Whether the given navigation state currently has a Cover Flow row to show.
        @MainActor
        static func isAvailable(tab: IOSTab, path: [Destination], collectionsTab: CollectionsPage.Tab) -> Bool {
            guard let page = Page(tab: tab, path: path) else { return false }
            return page != .albums || collectionsTab == .albums
        }
    }

    let page: Page
    /// The page below this one, when it has a row of its own.
    let previous: Page?
    let onBack: (() -> Void)?
    /// The shortcut matching what is shown, drawn highlighted.
    var current: LandscapeShortcut? = nil
    /// Applies a shortcut whose row this view pushes in itself.
    var onShortcut: (LandscapeShortcut) -> Void = { _ in }
    /// Applies a shortcut that leads off Cover Flow: the whole view is pushed away with the page.
    var onLeaveShortcut: (LandscapeShortcut) -> Void = { _ in }
    /// The row a shortcut would lead to, if any.
    var pageAfter: (LandscapeShortcut) -> Page? = { _ in nil }
    /// iPhone only displays Cover Flow when turned sideways; iPad and Mac are width-driven.
    var requiresLandscape = true
    /// Hide status bar and home indicator on iPhone landscape; keep them visible on iPad.
    var hidesSystemOverlays = true
    /// Slide in on mount (navigation transition); set false for an in-place style toggle.
    var animatesEntrySlide = true
    /// Top padding for the centered page title, aligned with the top floating controls.
    var topInset: CGFloat = 6
    /// Horizontal margin reserved on each side of the title for top floating controls.
    var titleHorizontalInset: CGFloat = LandscapeChromeBar.sideInset + 56
    /// Height reserved below the row for the floating chrome bar.
    var bottomInset: CGFloat = LandscapeChromeBar.height + LandscapeChromeBar.bottomInset

    @ObservedObject private var center = PhoneFlowCenter.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var collectionsPage = CollectionsPage.shared
    @ObservedObject private var collections = AggregateCollections.shared
    @ObservedObject private var mode = AggregateMode.shared
    #if os(iOS)
    private enum PlaylistFilter: Hashable {
        case all
        case recent
        case platform(MusicProvider)

        var id: String {
            switch self {
            case .all: return "all"
            case .recent: return "recent"
            case .platform(let provider): return provider.rawValue
            }
        }
    }

    @ObservedObject private var recentCollections = RecentCollectionHistory.shared
    @AppStorage(LibraryPlaylistOrder.coverFlowStorageKey) private var coverFlowPlaylistOrder = ""
    @State private var playlistFilter: PlaylistFilter = .all
    @State private var isReorderingPlaylists = false
    #endif
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedPlaylistOrder = ""

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    /// The page whose row is mounted.
    @State private var shown: Page?
    @State private var flip = CoverFlowFlip()
    @State private var size = CGSize.zero
    @State private var isTurning = false
    @State private var isWaiting = false
    @State private var turn: Task<Void, Never>?
    /// The row being left, while its picture slides away.
    @State private var hidesRow = false
    /// Being pushed in over an ordinary page: Core Animation draws the floor too.
    @State private var hidesFloor = false
    @State private var controlsOwner = UUID()

    private var displayed: Page { shown ?? page }

    private func canDisplay(in size: CGSize) -> Bool {
        size.width > 0 && size.height > 0 && (!requiresLandscape || size.width > size.height)
    }

    var body: some View {
        GeometryReader { proxy in
            let active = canDisplay(in: proxy.size)
            ZStack {
                if active {
                    let items = items(of: displayed)
                    // Empty and loading rows stay in Cover Flow; only 我的收藏's other tabs have none.
                    if hasRow(displayed) || isTurning {
                        // Every update hands over this view as it is now: a copy kept from
                        // before would go back without the row below, and without the turn.
                        let _ = attachControls()
                        flow(items)
                    } else {
                        let _ = CoverFlowControls.shared.detach(controlsOwner)
                    }
                } else {
                    let _ = CoverFlowControls.shared.detach(controlsOwner)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .onAppear {
                size = proxy.size
                if animatesEntrySlide && !reduceMotion && turn == nil && !flip.isActive && canDisplay(in: proxy.size) {
                    shown = page
                    enter(in: proxy.size)
                }
            }
            .onChange(of: proxy.size) { next in
                // A turned phone or resized window lays everything out anew.
                size = next
                settle(on: displayed)
            }
        }
        .ignoresSafeArea()
        .onAppear {
            guard turn == nil && !flip.isActive else { return }
            settle(on: page)
            enter()
        }
        .onChange(of: page) { next in
            // During a turn this is the page it leads to; its row mounts behind the turning cover.
            if isTurning { mount(next) } else { settle(on: next) }
        }
        .onDisappear {
            CoverFlowControls.shared.detach(controlsOwner)
            // Pushed away by its own picture, which goes with this view; the push's
            // task lets go of the transition once it is over.
            guard CoverFlowPush.drawnByLayer != controlsOwner else { return }
            turn?.cancel()
            flip.end()
        }
    }

    @ViewBuilder
    private func flow(_ items: [CoverFlowItem]) -> some View {
        flowContent(items)
            .clipped()
            .modifier(CoverFlowSystemOverlayModifier(hides: hidesSystemOverlays))
            .transition(.opacity)
            .onAppear {
                // A search field underneath must not keep the keyboard up.
                dismissUnderlyingFocus()
            }
            .onDisappear { CoverFlowControls.shared.detach(controlsOwner) }
    }

    private func dismissUnderlyingFocus() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #elseif os(macOS)
        NSApp.keyWindow?.makeFirstResponder(nil)
        #endif
    }

    /// Hands the main window's bar and back button what they do while this row is up.
    private func attachControls() {
        CoverFlowControls.shared.attach(controlsOwner, select: select, back: onBack.map { back in { leave(back) } })
    }

    /// The floor and the row: what moves when Cover Flow comes or goes.
    private func flowContent(_ items: [CoverFlowItem]) -> some View {
        ZStack {
            Color(white: CoverFlowReflection.floor(colorScheme)).opacity(hidesFloor ? 0 : 1)
            ZStack {
                if hidesRow {
                    Color.clear
                } else if !items.isEmpty {
                    CoverFlowView(items: items, initial: initial(of: displayed), bottomInset: bottomInset,
                                  showsControls: !isTurning, onFocus: focus, onPlay: play, onOpen: open)
                        .allowsHitTesting(!isTurning)
                } else if !isTurning {
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(iOS)
            .id(rowIdentity)
            #else
            .id(displayed)
            #endif
            .transition(.opacity)
            // iOS 16 gives touches to the hosted view's container even when the view declines
            // them; the row below ignores its own while it turns.
            CoverFlowFlipHost(flip: flip).allowsHitTesting(false)
            if isWaiting { ProgressView().controlSize(.large) }
            titleBar
            #if os(iOS)
            if displayed == .playlists && (mode.providers.count > 1 || !recentCollections.items.isEmpty || playlists.count > 1) {
                playlistTopTrailingControl
            } else if isLikedSongsPage && likedProviders.count > 1 {
                likedSongsTopTrailingControl
            }
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $isReorderingPlaylists) {
            LibraryPlaylistOrderSheet(
                entries: playlists,
                showsPlatform: activePlaylistFilter == .all && mode.providers.count > 1
            ) { ordered in
                if let provider = activePlatformFilter {
                    let current = LibraryPlaylistOrder.decode(coverFlowPlaylistOrder)
                    let updated = LibraryPlaylistOrder.replacing(
                        provider: provider,
                        with: ordered?.map(\.id),
                        in: current
                    )
                    coverFlowPlaylistOrder = LibraryPlaylistOrder.encode(updated)
                } else {
                    coverFlowPlaylistOrder = ordered.map { LibraryPlaylistOrder.encode($0.map(\.id)) } ?? ""
                }
            }
        }
        #endif
    }

    /// The page's name, centered at the top, level with the main window's top floating controls.
    /// Shown and hidden with the caption under the covers: hidden while the picture is
    /// pushed or turned in, back in the same transaction that hands over to the live row.
    private var titleBar: some View {
        let rowHeight: CGFloat = FloatingGlassCircleButton.defaultDiameter
        return Text(title(of: displayed))
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: rowHeight)
            .padding(.horizontal, titleHorizontalInset)
            .padding(.top, topInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .opacity(hidesRow || isTurning ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isHeader)
    }

    private func title(of page: Page) -> String {
        switch page {
        case .playlists:
            #if os(iOS)
            switch activePlaylistFilter {
            case .all: return String(localized: "音乐库")
            case .recent: return String(localized: "继续播放")
            case .platform(let provider): return provider.name
            }
            #else
            return String(localized: "音乐库")
            #endif
        case .albums: return String(localized: "我的收藏")
        case .songs:
            #if os(iOS)
            if isLikedSongsPage(page), let provider = activeLikedProvider {
                return String(localized: "我喜欢的音乐 · \(provider.name)")
            }
            #endif
            return songs(of: page)?.title ?? ""
        }
    }

    #if os(iOS)
    private var rowIdentity: String {
        switch displayed {
        case .playlists: return "\(displayed)|\(activePlaylistFilter.id)"
        case .songs(.likedSongs), .songs(.sidebar(.likedSongs)):
            return "\(displayed)|\(activeLikedProvider?.rawValue ?? "all")"
        default: return "\(displayed)"
        }
    }

    private var isLikedSongsPage: Bool { isLikedSongsPage(displayed) }

    private func isLikedSongsPage(_ page: Page) -> Bool {
        switch page {
        case .songs(.likedSongs), .songs(.sidebar(.likedSongs)): return true
        default: return false
        }
    }

    private var likedProviders: [MusicProvider] {
        mode.providers.filter { mode.likedPlaylist(of: $0) != nil }
    }

    private var activeLikedProvider: MusicProvider? {
        guard let selected = center.likedSongsProvider, likedProviders.contains(selected) else { return nil }
        return selected
    }

    /// Top-right glass circle button on the Cover Flow liked-songs page:
    /// lets the user filter liked songs by platform (or all platforms).
    private var likedSongsTopTrailingControl: some View {
        let side: CGFloat = FloatingGlassCircleButton.defaultDiameter
        let active = activeLikedProvider
        let selection = Binding<MusicProvider?>(
            get: { active },
            set: { center.likedSongsProvider = $0 }
        )
        return Menu {
            Picker("筛选平台", selection: selection) {
                Label("全部平台", systemImage: "heart.fill")
                    .tag(MusicProvider?.none)
                ForEach(likedProviders) { provider in
                    PlatformMenuLabel(provider: provider)
                        .tag(MusicProvider?.some(provider))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Group {
                if let provider = active {
                    PlatformMark(provider: provider, size: 20)
                } else {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: side, height: side)
            .libraryGlass(in: Circle(), interactive: true)
        }
        .tint(.primary)
        .padding(.top, topInset)
        .padding(.trailing, LandscapeChromeBar.sideInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .opacity(hidesRow || isTurning ? 0 : 1)
        .allowsHitTesting(!(hidesRow || isTurning))
        .accessibilityLabel("筛选红心平台")
    }
    private var activePlaylistFilter: PlaylistFilter {
        switch playlistFilter {
        case .all: return .all
        case .recent: return .recent
        case .platform(let provider):
            return mode.providers.contains(provider) ? .platform(provider) : .all
        }
    }

    private var activePlatformFilter: MusicProvider? {
        if case .platform(let provider) = activePlaylistFilter { return provider }
        return nil
    }

    /// Top-right glass circle button on the Cover Flow library page:
    /// lets the user filter by Continue Playing / platform and customize Cover Flow's playlist order.
    private var playlistTopTrailingControl: some View {
        let side: CGFloat = FloatingGlassCircleButton.defaultDiameter
        let active = activePlaylistFilter
        let hasRecent = !recentCollections.items.isEmpty || active == .recent
        return Menu {
            if mode.providers.count > 1 || hasRecent {
                Picker("筛选平台", selection: $playlistFilter) {
                    Label("全部平台", systemImage: "square.grid.2x2")
                        .tag(PlaylistFilter.all)
                    if hasRecent {
                        Label("继续播放", systemImage: "clock")
                            .tag(PlaylistFilter.recent)
                    }
                    if mode.providers.count > 1 {
                        ForEach(mode.providers) { provider in
                            PlatformMenuLabel(provider: provider)
                                .tag(PlaylistFilter.platform(provider))
                        }
                    }
                }
                .pickerStyle(.inline)
                if active != .recent && playlists.count > 1 {
                    Divider()
                }
            }
            if active != .recent && playlists.count > 1 {
                Button {
                    isReorderingPlaylists = true
                } label: {
                    Label("调整歌单顺序…", systemImage: "arrow.up.arrow.down")
                }
            }
        } label: {
            Group {
                switch active {
                case .platform(let provider):
                    PlatformMark(provider: provider, size: 20)
                case .recent:
                    Image(systemName: "clock")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                case .all:
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: side, height: side)
            .libraryGlass(in: Circle(), interactive: true)
        }
        .tint(.primary)
        .padding(.top, topInset)
        .padding(.trailing, LandscapeChromeBar.sideInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .opacity(hidesRow || isTurning ? 0 : 1)
        .allowsHitTesting(!(hidesRow || isTurning))
        .accessibilityLabel("筛选平台与排序")
    }
    #endif

    // MARK: - Switching

    /// A shortcut pushes the row off to one side and the next in from the other,
    /// following the buttons' order, as switching tabs does. Core Animation draws both,
    /// so the page being opened underneath cannot hold the motion up.
    private func select(_ item: LandscapeShortcut) {
        guard !isTurning || isWaiting, item != current else { return onShortcut(item) }
        // 云盘 asks for a login first and opens nothing.
        if item == .library(.cloud) && !account.hasAuthCookie { return onShortcut(item) }
        // 推荐 and 探索 usually have no row: Cover Flow is pushed away whole, the page in with it.
        guard let next = pageAfter(item), hasRow(next) else {
            // Leading off Cover Flow altogether: its picture is pushed away by Core Animation.
            return pageAfter(item) == nil ? exit { onLeaveShortcut(item) } : onLeaveShortcut(item)
        }
        let order = LandscapeShortcut.leading + LandscapeShortcut.trailing
        let to = order.firstIndex(of: item) ?? 0
        let from = current.flatMap { order.firstIndex(of: $0) } ?? 0
        slide(forward: to >= from) { onShortcut(item) }
    }

    private func slide(forward: Bool, navigate: @escaping () -> Void) {
        turn?.cancel()
        isWaiting = false
        let row = items(of: displayed)
        let index = row.firstIndex { $0.id == lastFocus(on: displayed) } ?? 0
        guard canDisplay(in: size), !reduceMotion else {
            flip.end()
            return navigate()
        }
        // The row stays as it is until the next one is ready, then both move together.
        flip.holdOut(row: row, index: index, forward: forward, size: size,
                     bottomInset: bottomInset, scale: displayScale,
                     floor: CoverFlowReflection.floor(colorScheme))
        isTurning = true
        hidesRow = true
        turn = Task {
            // The page opens at once, behind the leaving picture.
            guard await pause(0.02) else { return }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still, navigate)
            guard await pause(0.02) else { return }
            await arrive(at: displayed)
        }
    }

    /// Cover Flow brought up over an ordinary page, as a tab or a page pushed on: the floor
    /// and row come in from the side the page does. The live row is hidden meanwhile and
    /// takes over, at the same place, once the picture is in.
    private func enter(in knownSize: CGSize? = nil) {
        guard !reduceMotion, animatesEntrySlide else { return }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            isTurning = true
            hidesRow = true
            hidesFloor = true
        }
        if let knownSize, canDisplay(in: knownSize) {
            let cards = items(of: displayed)
            flip.enter(row: cards, index: cards.isEmpty ? 0 : start(of: displayed, in: cards),
                       forward: PageSlideDirection.forward, size: knownSize,
                       bottomInset: bottomInset, scale: displayScale,
                       floor: CoverFlowReflection.floor(colorScheme))
            turn = Task {
                guard await pause(CoverFlowFlip.Timing.slide + 0.02) else { return }
                await handOver()
            }
            return
        }
        turn = Task {
            // The size is known once laid out.
            guard await pause(0) else { return }
            guard canDisplay(in: size) else { return await handOver() }
            let cards = items(of: displayed)
            flip.enter(row: cards, index: cards.isEmpty ? 0 : start(of: displayed, in: cards),
                       forward: PageSlideDirection.forward, size: size,
                       bottomInset: bottomInset, scale: displayScale,
                       floor: CoverFlowReflection.floor(colorScheme))
            guard await pause(CoverFlowFlip.Timing.slide + 0.02) else { return }
            await handOver()
        }
    }

    /// Hands over from the picture to the live row. The live row, with its caption and
    /// play button, is drawn under the picture first, and the picture, drawn to match it,
    /// then goes. Cutting straight over would leave a frame without the row; hiding the
    /// caption and button until the end would show them coming back.
    private func handOver() async {
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            hidesFloor = false
            hidesRow = false
            isTurning = false
        }
        guard flip.isActive, await pause(0.05) else { return }
        flip.fadeOut(duration: 0.1)
        guard await pause(0.11) else { return }
        flip.end()
    }

    /// Mounts the row behind the floor, pushes its picture in, then hands over to it.
    private func arrive(at next: Page) async {
        hidesRow = false
        guard await waitForCards(of: next) else { return }
        isWaiting = false
        let cards = items(of: next)
        if !cards.isEmpty {
            let index = start(of: next, in: cards)
            guard await loadCovers(of: cards, around: index, within: 0.3) else { return }
            isWaiting = false
            flip.pushOut(fades: false)
            let rest = flip.slideIn(row: cards, index: index)
            guard await pause(rest + 0.03) else { return }
        } else {
            // An empty row shows once the last one is out of the way.
            flip.pushOut(fades: true)
            guard await pause(CoverFlowFlip.Timing.slide) else { return }
        }
        await handOver()
    }

    /// The covers the pushed picture will show, loaded first so it does not come in gray
    /// and then change. Whatever is still on its way after `within` fills in later.
    /// False when the push was called off.
    private func loadCovers(of cards: [CoverFlowItem], around index: Int, within seconds: Double) async -> Bool {
        let urls = cards[max(0, index - 6)..<min(cards.count, index + 7)].compactMap(\.coverURL)
            .filter { ImageCache.shared.cachedImage(for: $0) == nil }
        guard !urls.isEmpty else { return true }
        for url in urls {
            Task { _ = await ImageCache.shared.image(for: url) }
        }
        let deadline = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < deadline {
            if urls.allSatisfy({ ImageCache.shared.cachedImage(for: $0) != nil }) { return true }
            guard await pause(0.02) else { return false }
        }
        return !Task.isCancelled
    }

    private func hasRow(_ page: Page) -> Bool {
        page != .albums || collectionsPage.tab == .albums
    }

    /// Songs not yet published, or still on their way.
    private var isLoadingRow: Bool {
        guard case .songs = displayed else { return false }
        return songs?.isLoading ?? true
    }

    @ViewBuilder
    private var emptyState: some View {
        if isLoadingRow {
            ProgressView().controlSize(.large)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 40, weight: .regular))
                    .foregroundStyle(.secondary)
                Text(emptyMessage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, bottomInset)
            .accessibilityElement(children: .combine)
        }
    }

    private var emptyMessage: String {
        switch displayed {
        case .playlists: return String(localized: "暂无歌单")
        case .albums: return String(localized: "暂无收藏的专辑")
        case .songs: return String(localized: "暂无歌曲")
        }
    }

    // MARK: - Turning

    /// The iPod's way into an album: the centered cover turns over while the rest move
    /// aside, and the next row gathers around its back. Going back turns it the other way.
    private func go(to next: Page, forward: Bool, navigate: @escaping () -> Void) {
        // While songs are awaited the cover rests, and may turn back.
        guard !isTurning || isWaiting else { return }
        turn?.cancel()
        isWaiting = false
        var row = items(of: displayed)
        var index = row.firstIndex { $0.id == lastFocus(on: displayed) } ?? 0
        if flip.isActive, let resting = flip.resting {
            row = [resting]
            index = 0
        }
        guard canDisplay(in: size), row.indices.contains(index) else { return navigate() }
        let known = items(of: next)
        let back = known.isEmpty ? row[index] : known[start(of: next, in: known)]
        if !reduceMotion {
            flip.begin(row: row, index: index, back: back, forward: forward, size: size,
                       bottomInset: bottomInset, scale: displayScale,
                       floor: CoverFlowReflection.floor(colorScheme))
        }
        isTurning = true
        turn = Task {
            // The turn is under way before the page below starts to open.
            guard await pause(0.02) else { return }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still, navigate)
            guard await pause(reduceMotion ? 0.05 : CoverFlowFlip.Timing.leave - 0.06),
                  await waitForCards(of: next) else { return }
            isWaiting = false
            let cards = items(of: next)
            if flip.isActive {
                var rest = flip.startedAt + CoverFlowFlip.Timing.flip - CACurrentMediaTime()
                if !cards.isEmpty {
                    flip.arrive(row: cards, index: start(of: next, in: cards))
                    rest = max(rest, CoverFlowFlip.Timing.arrive)
                }
                guard await pause(max(0, rest) + 0.03) else { return }
            }
            flip.end()
            // Without cards the row shows that it is empty, or still loading.
            withAnimation(.easeOut(duration: 0.22)) { isTurning = false }
        }
    }

    private func leave(_ navigate: @escaping () -> Void) {
        if let previous { go(to: previous, forward: false, navigate: navigate) } else { exit(navigate) }
    }

    /// Cover Flow going away over an ordinary page, as going back to 推荐 from 每日推荐.
    /// The page coming back is rebuilt on the main thread meanwhile; pushed by SwiftUI,
    /// the live row would stutter with it. Its picture, floor and all, is pushed off by
    /// Core Animation instead, while the live view, emptied, stays until it is removed.
    private func exit(_ navigate: @escaping () -> Void) {
        guard !isTurning || isWaiting else { return }
        turn?.cancel()
        isWaiting = false
        guard canDisplay(in: size), !reduceMotion else {
            flip.end()
            return navigate()
        }
        let row = items(of: displayed)
        let index = row.firstIndex { $0.id == lastFocus(on: displayed) } ?? 0
        flip.holdOut(row: row, index: index, forward: true, size: size,
                     bottomInset: bottomInset, scale: displayScale,
                     floor: CoverFlowReflection.floor(colorScheme))
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            isTurning = true
            hidesRow = true
            hidesFloor = true
        }
        let owner = controlsOwner
        CoverFlowPush.drawnByLayer = owner
        func release() {
            if CoverFlowPush.drawnByLayer == owner { CoverFlowPush.drawnByLayer = nil }
        }
        turn = Task {
            // The live row is hidden under its picture before the page below comes back.
            guard await pause(0.02) else { return release() }
            navigate()
            // `navigate` has set the push's direction.
            flip.slideAway(forward: PageSlideDirection.leavingForward)
            // Not cancelled by the removal, so the transition is always let go of.
            try? await Task.sleep(for: .seconds(CoverFlowFlip.Timing.slide + 1))
            release()
            // Still here, if nothing took the page away: the row comes back.
            settle(on: page)
        }
    }

    private func mount(_ page: Page) {
        var still = Transaction()
        still.disablesAnimations = !reduceMotion
        if reduceMotion { still.animation = .easeInOut(duration: 0.25) }
        withTransaction(still) { shown = page }
    }

    private func settle(on page: Page) {
        turn?.cancel()
        flip.end()
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            shown = page
            hidesFloor = false
            hidesRow = false
            isTurning = false
            isWaiting = false
        }
    }

    private func pause(_ seconds: Double) async -> Bool {
        (try? await Task.sleep(for: .seconds(seconds))) != nil
    }

    /// Songs just opened may still be on their way. False when the turn was called off.
    private func waitForCards(of next: Page) async -> Bool {
        guard case .songs(let destination) = next else { return true }
        let start = Date()
        while !Task.isCancelled {
            let waited = Date().timeIntervalSince(start)
            if let songs = PhoneFlowCenter.shared.songs[destination] {
                if !songs.tracks.isEmpty || !songs.isLoading { return true }
            } else if waited > 2 {
                return true
            }
            if waited > 10 { return true }
            if waited > 0.4 { isWaiting = true }
            guard await pause(0.03) else { return false }
        }
        return false
    }

    // MARK: - Cards

    private var songs: PhoneFlowSongs? { songs(of: displayed) }

    private func songs(of page: Page) -> PhoneFlowSongs? {
        guard case .songs(let destination) = page else { return nil }
        return center.songs[destination]
    }

    private func items(of page: Page) -> [CoverFlowItem] {
        switch page {
        case .playlists:
            #if os(iOS)
            if activePlaylistFilter == .recent {
                return recentCollectionFlowItems
            }
            #endif
            return playlists.map { entry in
                CoverFlowItem(id: entry.id, cover: entry.playlist.coverURL,
                              playlistID: entry.playlist.id, title: entry.playlist.name,
                              subtitle: "\(entry.provider.name) · \(String(localized: "\(entry.playlist.trackCount) 首歌"))",
                              providers: [entry.provider],
                              target: .playlist(entry.playlist.id, name: entry.playlist.name))
            }
        case .albums: return collectionsPage.tab == .albums ? collectionsPage.flowItems(collections.albums) : []
        case .songs(let destination):
            let cards = center.cards(of: destination)
            guard downloads.network.isKnown && !downloads.network.connected else { return cards }
            return cards.map { card in
                guard case .track(let trackID) = card.target,
                      !downloads.isAvailableOffline(trackID: trackID) else { return card }
                var copy = card
                copy.needsNetwork = true
                return copy
            }
        }
    }

    /// The lists of 音乐库.
    /// On iOS Cover Flow: recently played playlists (继续播放) lead automatically,
    /// followed by each platform's playlists (interleaved across platforms when
    /// showing all), and overridden by Cover Flow's own custom order if set.
    private var playlists: [LibraryPlaylistEntry] {
        #if os(iOS)
        let active = activePlatformFilter
        let providers = active.map { [$0] } ?? mode.providers
        let storedPerPlatform = LibraryPlaylistOrder.decode(storedPlaylistOrder)
        let perPlatform: [[LibraryPlaylistEntry]] = providers.map { provider in
            let likedID = provider == account.provider ? account.likedSongsPlaylist?.id : nil
            let raw = mode.orderedPlaylists(of: provider, likedID: likedID)
                .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
            return LibraryPlaylistOrder.apply(storedPerPlatform, to: raw)
        }

        // Interleave across platforms so no single platform dominates the front.
        var interleaved: [LibraryPlaylistEntry] = []
        let maxCount = perPlatform.map(\.count).max() ?? 0
        for index in 0..<maxCount {
            for list in perPlatform where index < list.count {
                interleaved.append(list[index])
            }
        }

        // Move recently played playlists (继续播放) to the very front in newest-first order.
        let recentIDs = recentCollections.items
            .filter { $0.kind == .playlist }
            .map { "\($0.provider.rawValue):\($0.itemID)" }
        let byID = Dictionary(interleaved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var defaultOrdered: [LibraryPlaylistEntry] = []
        for id in recentIDs {
            if let entry = byID[id], seen.insert(id).inserted {
                defaultOrdered.append(entry)
            }
        }
        for entry in interleaved where seen.insert(entry.id).inserted {
            defaultOrdered.append(entry)
        }

        let customOrder = LibraryPlaylistOrder.decode(coverFlowPlaylistOrder)
        guard !customOrder.isEmpty else { return defaultOrdered }
        return LibraryPlaylistOrder.apply(customOrder, to: defaultOrdered)
        #else
        let all = mode.providers.flatMap { provider in
            let likedID = provider == account.provider ? account.likedSongsPlaylist?.id : nil
            return mode.orderedPlaylists(of: provider, likedID: likedID)
                .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
        }
        func rank(_ entry: LibraryPlaylistEntry) -> Int {
            let likedID = entry.provider == account.provider ? account.likedSongsPlaylist?.id : nil
            if entry.playlist.isLikedSongsList || entry.playlist.id == likedID { return 0 }
            return mode.isCreated(entry.playlist, on: entry.provider) ? 1 : 2
        }
        let ranked = all.map { (entry: $0, rank: rank($0)) }
        let ordered = (0...2).flatMap { value in ranked.filter { $0.rank == value }.map(\.entry) }
        return LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedPlaylistOrder), to: ordered)
        #endif
    }

    private func initial(of page: Page) -> String? {
        // What is playing from here comes first, then where the row was left.
        if let songs = songs(of: page), PlayerService.shared.source == songs.source,
           let current = PlayerService.shared.currentTrack,
           songs.tracks.contains(where: { $0.id == current.id }) { return String(current.id) }
        return lastFocus(on: page)
    }

    private func lastFocus(on page: Page) -> String? {
        page == .albums ? collectionsPage.focusedAlbum : center.focus[page]
    }

    private func start(of page: Page, in cards: [CoverFlowItem]) -> Int {
        let id = initial(of: page)
        return cards.firstIndex { $0.id == id } ?? 0
    }

    private func focus(_ id: String) {
        if displayed == .albums { collectionsPage.focusedAlbum = id } else { center.focus[displayed] = id }
    }

    // MARK: - Actions

    private func play(_ item: CoverFlowItem) {
        guard !item.needsNetwork else { return }
        guard case .track(let id) = item.target else { return CoverFlowPlayback.shared.play(item.target) }
        guard let songs, let track = songs.tracks.first(where: { $0.id == id }) else { return }
        PlayerService.shared.play(tracks: songs.tracks, source: songs.source, startAt: track, context: songs.context)
    }

    #if os(iOS)
    /// Cards for the "继续播放" filter: includes playlists, albums, and aggregated liked songs.
    private var recentCollectionFlowItems: [CoverFlowItem] {
        recentCollections.items.map { item in
            switch item.kind {
            case .playlist:
                return CoverFlowItem(
                    id: item.id,
                    cover: item.coverURL,
                    playlistID: item.itemID,
                    title: item.name,
                    subtitle: "\(item.provider.name) · \(String(localized: "歌单"))",
                    providers: [item.provider],
                    target: .playlist(item.itemID, name: item.name)
                )
            case .album:
                return CoverFlowItem(
                    id: item.id,
                    cover: item.coverURL,
                    title: item.name,
                    subtitle: "\(item.provider.name) · \(String(localized: "专辑"))",
                    providers: [item.provider],
                    target: .album([item.itemID], name: item.name)
                )
            case .likedSongs:
                let countText = item.trackCount.map { String(localized: "\($0) 首歌") } ?? String(localized: "全部平台")
                return CoverFlowItem(
                    id: item.id,
                    cover: nil,
                    title: String(localized: "我喜欢的音乐"),
                    subtitle: countText,
                    providers: [],
                    target: .likedSongs
                )
            }
        }
    }
    #endif

    private func open(_ item: CoverFlowItem) {
        switch item.target {
        case .playlist(let id, _):
            go(to: .songs(.playlist(id)), forward: true) { openDestination(.playlist(id)) }
        case .album(let ids, _):
            guard let id = ids.first else { return }
            go(to: .songs(.album(id)), forward: true) { openDestination(.album(id)) }
        case .likedSongs:
            select(.library(.likedSongs))
        case .track(let id):
            guard !item.needsNetwork else { return }
            // The song already playing opens the player instead of starting over.
            if PlayerService.shared.currentTrack?.id == id { PlayerService.shared.showNowPlaying = true } else { play(item) }
        }
    }
}

private struct CoverFlowSystemOverlayModifier: ViewModifier {
    let hides: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if hides {
            content
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private extension CoverFlowItem {
    static func songs(_ songs: PhoneFlowSongs) -> [CoverFlowItem] {
        var seen: [Int: Int] = [:]
        return songs.tracks.map { track in
            let repeats = seen[track.id, default: 0]
            seen[track.id] = repeats + 1
            let cover = track.album.picUrl?.isEmpty == false ? track.album.picUrl : songs.cover
            return CoverFlowItem(id: repeats == 0 ? String(track.id) : "\(track.id)#\(repeats)", cover: cover,
                                 title: track.name, subtitle: track.artistNames, providers: [], target: .track(track.id))
        }
    }
}
