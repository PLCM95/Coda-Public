import SwiftUI
import Combine

#if os(iOS)
enum IPadChrome {
    case native
    case legacy
}

private struct IPadChromeKey: EnvironmentKey {
    static let defaultValue: IPadChrome = .native
}

private struct LegacyIPadSystemInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

private struct LegacyIPadKeyboardOverlapKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private struct NowPlayingTransitionNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var legacyIPadKeyboardOverlap: CGFloat {
        get { self[LegacyIPadKeyboardOverlapKey.self] }
        set { self[LegacyIPadKeyboardOverlapKey.self] = newValue }
    }

    var legacyIPadSystemInsets: EdgeInsets {
        get { self[LegacyIPadSystemInsetsKey.self] }
        set { self[LegacyIPadSystemInsetsKey.self] = newValue }
    }

    var nowPlayingTransitionNamespace: Namespace.ID? {
        get { self[NowPlayingTransitionNamespaceKey.self] }
        set { self[NowPlayingTransitionNamespaceKey.self] = newValue }
    }

    var iPadChrome: IPadChrome {
        get { self[IPadChromeKey.self] }
        set { self[IPadChromeKey.self] = newValue }
    }
}

struct IPadSplitStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationSplitViewStyle(.balanced)
    }
}

/// Detects the interactive dismissal drag of the system zoom presentation
/// and holds `LyricBlurGate` for its duration, so lyric blur, the fluid
/// background and the motion cover rest while the compositor only
/// transforms layers. Two independent paths, either is enough:
/// the embedded controller's transition coordinator (precise), and
/// transform polling of the presented surface (fallback if the
/// coordinator never reports interactive). The accessory and tab bar are
/// never touched, and the page is never snapshotted.
private struct NowPlayingDragProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    @MainActor
    final class Controller: UIViewController {
        private var link: CADisplayLink?
        private var displacedFrames = 0
        private var settledFrames = 0
        private var pollingHeld = false

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            startPolling()
            // A cancelled interactive dismissal lands back here; the
            // coordinator path already scheduled its delayed release.
            if let coordinator = transitionCoordinator, coordinator.isInteractive {
                holdCoordinator(coordinator)
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard let coordinator = transitionCoordinator else { return }
            if coordinator.isInteractive {
                holdCoordinator(coordinator)
            } else if animated {
                // Programmatic dismissal: brief hold over the zoom-out.
                LyricBlurGate.shared.hold("coordinator")
                LyricBlurGate.shared.release("coordinator", after: 0.6)
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            stopPolling()
            if pollingHeld {
                pollingHeld = false
                LyricBlurGate.shared.release("transform", after: 0.15)
            }
        }

        private func holdCoordinator(_ coordinator: UIViewControllerTransitionCoordinator) {
            LyricBlurGate.shared.hold("coordinator")
            coordinator.notifyWhenInteractionChanges { context in
                // Cancel: the page springs back; keep resting until it lands.
                // Commit: completion below releases sooner.
                if context.isCancelled {
                    LyricBlurGate.shared.release("coordinator", after: 0.25)
                }
            }
            coordinator.animate(alongsideTransition: nil) { context in
                LyricBlurGate.shared.release("coordinator", after: context.isCancelled ? 0.25 : 0.15)
            }
        }

        // MARK: Transform polling fallback

        private func startPolling() {
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(poll))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stopPolling() {
            link?.invalidate()
            link = nil
            displacedFrames = 0
            settledFrames = 0
        }

        private var surface: UIView? {
            var root: UIViewController = self
            while let parent = root.parent { root = parent }
            return root.view
        }

        private static func isDisplaced(_ transform: CGAffineTransform) -> Bool {
            let ty: CGFloat = transform.ty
            let a: CGFloat = transform.a
            let d: CGFloat = transform.d
            if abs(ty) > 2 { return true }
            if abs(a - 1) > 0.002 { return true }
            if abs(d - 1) > 0.002 { return true }
            return false
        }

        @objc private func poll() {
            guard let surface, surface.window != nil else { return }
            // The zoom transition drives the presented view's transform
            // (model or presentation layer depending on the phase).
            let model = surface.transform
            let presented = surface.layer.presentation()?.affineTransform() ?? model
            let displaced = Self.isDisplaced(model) || Self.isDisplaced(presented)
            if displaced {
                settledFrames = 0
                displacedFrames += 1
                // Two frames avoids holding for a one-frame layout blip;
                // the entrance zoom holding briefly is intended.
                if displacedFrames >= 2 {
                    if !pollingHeld {
                        pollingHeld = true
                        RunLog.info(.performance, "[下滑降载] transform 探针触发 ty=\(Int(presented.ty)) scale=\(String(format: "%.3f", presented.a))")
                    }
                    // Refresh every frame so the watchdog only fires for a
                    // dead source, never mid-drag.
                    LyricBlurGate.shared.hold("transform")
                }
            } else {
                displacedFrames = 0
                if pollingHeld {
                    settledFrames += 1
                    if settledFrames >= 3 {
                        pollingHeld = false
                        settledFrames = 0
                        LyricBlurGate.shared.release("transform", after: 0.5)
                    }
                }
            }
        }
    }
}

/// Rotation flag for the player's cover: while set, the fluid background
/// keeps its current frame stretched to the turning window instead of
/// resizing its drawable mid-rotation.
@MainActor
enum CoverRotation {
    static let didEnd = Notification.Name("CoverRotationDidEnd")
    /// Counted, so a turn that starts before the previous one finishes keeps
    /// the flag set until both have ended.
    private static var active = 0
    static var isActive: Bool { active > 0 }

    static func begin() { active += 1 }

    static func end() {
        guard active > 0 else { return }
        active -= 1
        if active == 0 { NotificationCenter.default.post(name: didEnd, object: nil) }
    }
}

public struct IOSMainWindow: View {
    // The root observes neither the player nor its chrome flags, so playback
    // updates (buffering, quality, lyrics, queue, volume) do not re-diff the
    // entire iOS/iPadOS tree, and opening or closing the player leaves the tab
    // view alone: a pass that reconfigured it would hand UIKit a fresh, empty
    // mini player accessory mid-zoom, and the player would grow out of, or
    // land back with a flash in place of, the mini player. What follows the
    // flags reads them in the `PlayerChrome…` modifiers below.
    private var player: PlayerService { PlayerService.shared }
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var toasts = ToastCenter.shared
    @StateObject private var updater = IOSUpdater.shared
    @StateObject private var artworkStore = NowPlayingArtworkStore()
    @State private var pendingPlayerDestination: (() -> Void)?
    @State private var destinationRouter = DestinationRouter()
    @State private var loginRouter = ActionRouter()
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// A turned iPhone swaps the tab bar for `LandscapeChromeBar`.
    private var isPhoneLandscape: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass == .compact
    }

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @State private var selectedTab: IOSTab = .home
    @State private var slideCount = 0
    /// The TabView's own selection. A plain `@State` binding, like the one 0.1.4
    /// gave it: with a computed selection binding the Now Playing zoom lost the
    /// mini player as its source (see `iOS26TabInterface`).
    @State private var nativeTab: IOSTab = .home
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showLogin = false
    @State private var homePath: [Destination] = []
    @State private var explorePath: [Destination] = []
    @State private var libraryPath: [Destination] = []
    @State private var searchPath: [Destination] = []
    @State private var iPadPath: [Destination] = []

    public init() {}

    private static func applyWindowStyle(_ appearance: AppAppearance) {
        let style: UIUserInterfaceStyle = switch appearance {
        case .auto: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
    }

    public var body: some View {
        presentationRoot
            .environment(\.nowPlayingTransitionNamespace, nowPlayingTransition)
            .modifier(PlayerChromeGate { showsNowPlaying in
                OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }, enabled: !showsNowPlaying)
            })
            .modifier(PlayerChromeGate { MeteredDownloadAlert(enabled: !$0) })
            .modifier(AddToPlaylistPresentation())
            .environmentObject(player)
            .environmentObject(account)
        .onChange(of: account.sessionRevision) { _ in
            homePath = []; explorePath = []; libraryPath = []; searchPath = []; iPadPath = []
        }
            .environmentObject(settings)
            .environmentObject(toasts)
            .environmentObject(artworkStore)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
            // `.preferredColorScheme(nil)` does not reliably hand a fixed theme
            // back to the system; set the windows' own style too.
            .onAppear { Self.applyWindowStyle(settings.appearance) }
            .onChange(of: settings.appearance) { Self.applyWindowStyle($0) }
            .environment(\.openLogin, loginRouter.action { showLogin = true })
            .environment(\.openDestination, destinationRouter.action(openDestination))
            .modifier(PlaybackLifecycle())
            .modifier(PluginInterfaceHost())
            .modifier(ScreenAwake())
            .task {
                // Prepare independently of authentication/download setup and page transitions.
                _ = await ArtworkFlowRenderer.prepared()
            }
            .task {
                await DownloadManager.shared.start()
                await account.bootstrap()
                if settings.autoCheckUpdates {
                    IOSUpdater.shared.check(interactive: false)
                }
            }
            .task(id: needsSharedArtwork) {
                artworkStore.setArtworkNeeded(needsSharedArtwork)
            }
            .sheet(isPresented: $updater.showSheet) {
                IOSUpdaterSheet()
            }
            .loginSheet(isPresented: $showLogin)
            .modifier(FirstLaunchOnboarding())
            .modifier(PlayerChromeTopOverlay(toasts: toasts))
            .animation(.spring(duration: 0.3), value: toasts.current)
    }

    /// The player loads its own artwork; the shared copy serves the ambient background.
    private var needsSharedArtwork: Bool {
        settings.showMainWindowAmbientBackground
    }

    private var presentationRoot: some View {
        appContent
            .modifier(PlayerChromeCover(onDismiss: finishPlayerDismissal) { isPresented in
                systemNowPlayingPresentation(isPresented: isPresented)
                    .navigationTransition(
                        .zoom(
                            sourceID: NowPlayingTransitionID.surface,
                            in: nowPlayingTransition
                        )
                    )
            })
    }

    private func systemNowPlayingPresentation(isPresented: Binding<Bool>) -> some View {
        nowPlayingPresentation(isPresented: isPresented)
            .presentationBackground(.clear)
            .background(NowPlayingDragProbe())
    }

    private func openPlayerDestination(_ destination: Destination) {
        guard player.showNowPlaying else {
            openDestination(destination)
            return
        }
        pendingPlayerDestination = { openDestination(destination) }
        player.showNowPlaying = false
    }

    private func finishPlayerDismissal() {
        // Only when a destination waits: writing even `nil` to this closure
        // state re-renders the window as the zoom lands (see `player` above).
        guard let destination = pendingPlayerDestination else { return }
        pendingPlayerDestination = nil
        destination()
    }

    @ViewBuilder
    private var appContent: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            MainWindow(path: $iPadPath)
                .environment(\.iPadChrome, .native)
        } else {
            let activeCoverFlow = isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
            tabInterface
                .environment(\.isMainTabVisible, !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
                .overlay {
                    let path = binding(for: selectedTab)
                    Group {
                        if let page = PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue) {
                            PhoneCoverFlow(page: page,
                                           previous: path.wrappedValue.isEmpty ? nil
                                               : PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue.dropLast()),
                                           onBack: path.wrappedValue.isEmpty ? nil : { slide(forward: false) { _ = path.wrappedValue.popLast() } },
                                           current: coverFlowShortcut(path: path.wrappedValue),
                                           onShortcut: applyShortcut,
                                           onLeaveShortcut: openShortcut,
                                           pageAfter: coverFlowPage(after:))
                                .transition(coverFlowTransition)
                        }
                    }
                    // Cover Flow is pushed over ordinary pages as it comes and goes, as the pages below are.
                    .animation(reduceMotion ? AppAnimation.standard : AppAnimation.PageSlide.animation,
                               value: PhoneCoverFlow.Page(tab: selectedTab, path: path.wrappedValue) != nil)
                }
                .overlay {
                    if isPhoneLandscape {
                        // Above Cover Flow, so the bar and the back button stay put while it is
                        // pushed in and out; while a row is up they act through it.
                        ZStack {
                            Color.clear
                            // Like the portrait tab bar, the tab stays marked on pages pushed below it.
                            LandscapeChromeBar(current: coverFlowShortcut(path: binding(for: selectedTab).wrappedValue) ?? .tab(selectedTab),
                                               transitionNamespace: nowPlayingTransition,
                                               onSelect: selectLandscapeShortcut)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                            landscapeBackButton
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }
                        .ignoresSafeArea()
                    }
                }
                .overlay {
                    if settings.showMainWindowAmbientBackground {
                        MainWindowAmbientBackground(
                            colors: artworkStore.colors,
                            intensity: settings.mainWindowAmbientBackgroundIntensity
                        )
                        .ignoresSafeArea()
                    }
                }
        }
    }

    private func nowPlayingPresentation(
        isPresented: Binding<Bool>,
        showsDismissIndicator: Bool = true
    ) -> some View {
        IOSNowPlayingPresentation(
            isPresented: isPresented,
            showsDismissIndicator: showsDismissIndicator,
            deferDismissCompletion: { pendingPlayerDestination = $0 }
        ) {
            NowPlayingView(onOpenDestination: openPlayerDestination, backgroundColorScheme: resolvedColorScheme)
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
        }
        .modifier(NowPlayingLoginPresenter())
        // The cover sits above the root overlay, so it shows toasts itself.
        .modifier(ToastOverlay())
    }

    private var tabInterface: some View {
        iOS26TabInterface
            .modifier(MiniPlayerAccessoryModifier(
                transitionNamespace: nowPlayingTransition,
                isEnabled: !isPhoneLandscape
            ))
    }

    private var iOS26TabInterface: some View {
        iOS26TabView
            .tabBarMinimizeBehavior(.onScrollDown)
            .modifier(MiniPlayerAccessoryModifier(
                transitionNamespace: nowPlayingTransition,
                isEnabled: !isPhoneLandscape
            ))
            // Turned, the tab bar gives way to `LandscapeChromeBar`. Neither is done with
            // modifiers on the tabs themselves (`.toolbar(_:for: .tabBar)`,
            // `.safeAreaInset`): with those in place the bar's bottom accessory stopped
            // being found as the Now Playing zoom source, so the player grew out of, and
            // shrank back into, the middle of the screen.
            // Pass `nil` in portrait so SwiftUI keeps automatic scroll margins for
            // `.tabBarMinimizeBehavior(.onScrollDown)` instead of overriding them with 0.
            .contentMargins(.bottom, isPhoneLandscape ? LandscapeChromeBar.height : nil)
            .background(NativeTabBarVisibility(hidesBar: isPhoneLandscape))
    }

    private var iOS26TabView: some View {
        let activeCoverFlow = isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
        return TabView(selection: $nativeTab) {
            Tab("推荐", systemImage: "house", value: .home) {
                tabStack(.home) { HomeView() }
                    .environment(\.isMainTabVisible, nativeTab == .home && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            }
            Tab("探索", systemImage: "safari", value: .explore) {
                tabStack(.explore) { ExploreView().id(account.sessionRevision) }
                    .environment(\.isMainTabVisible, nativeTab == .explore && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            }
            Tab("搜索", systemImage: "magnifyingglass", value: .search) {
                tabStack(.search) { SearchView(query: "").id(account.sessionRevision) }
                    .environment(\.isMainTabVisible, nativeTab == .search && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            }
            Tab(value: .library, role: .search) {
                tabStack(.library) { LibraryView(showLogin: $showLogin) }
                    .environment(\.isMainTabVisible, nativeTab == .library && !activeCoverFlow && !PlayerChromeState.shared.showNowPlaying)
            } label: {
                Label {
                    Text("音乐库")
                } icon: {
                    Image(uiImage: LibraryStackIcon.tabBarImage)
                        .renderingMode(.template)
                }
            }
        }
        .tint(Theme.accent)
        .accentColor(Theme.accent)
        // Native portrait tab taps switch directly without offscreen CATransition capture;
        // changes made from code (the landscape bar, Cover Flow) are mirrored back.
        .onChange(of: nativeTab) { tab in
            // Only a tap in the native bar lands here with the tabs out of
            // step: a switch made in code (landscape bar, Cover Flow)
            // moves `selectedTab` first and is mirrored below with the
            // two already equal, so it is not reported twice. Re-tapping
            // the current tab changes nothing and stays silent.
            if tab != selectedTab {
                Haptics.fire(.tabSwitch)
                selectPortraitTab(tab)
            }
        }
        .onChange(of: selectedTab) { tab in
            if nativeTab != tab { nativeTab = tab }
        }
    }

    /// With the title bar hidden in landscape, pages below the root still need a way back.
    @ViewBuilder
    private var landscapeBackButton: some View {
        let path = binding(for: selectedTab)
        if !path.wrappedValue.isEmpty {
            Button {
                if isCoverFlowUp, let back = CoverFlowControls.shared.back { return back() }
                slide(forward: false) { _ = path.wrappedValue.popLast() }
            } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
            .padding(.leading, LandscapeChromeBar.sideInset)
            .padding(.top, 6)
        }
    }

    private func coverFlowShortcut(path: [Destination]) -> LandscapeShortcut? {
        guard let last = path.last else { return .tab(selectedTab) }
        guard selectedTab == .library, path.count == 1 else { return nil }
        let shortcut = LandscapeShortcut.library(last)
        return LandscapeShortcut.trailing.contains(shortcut) ? shortcut : nil
    }

    /// A Cover Flow row is up: it handles the bar's buttons itself.
    private var isCoverFlowUp: Bool {
        isPhoneLandscape && PhoneCoverFlow.Page(tab: selectedTab, path: binding(for: selectedTab).wrappedValue) != nil
    }

    private func selectLandscapeShortcut(_ shortcut: LandscapeShortcut) {
        if isCoverFlowUp, let select = CoverFlowControls.shared.select { return select(shortcut) }
        openShortcut(shortcut)
    }

    /// The landscape bar's buttons, pushing the next page in from the side the
    /// buttons' order points to. Between two Cover Flow rows the row pushes itself
    /// (`PhoneCoverFlow.select`).
    private func openShortcut(_ shortcut: LandscapeShortcut) {
        let order = LandscapeShortcut.leading + LandscapeShortcut.trailing
        let from = coverFlowShortcut(path: binding(for: selectedTab).wrappedValue).flatMap { order.firstIndex(of: $0) } ?? 0
        slide(forward: (order.firstIndex(of: shortcut) ?? 0) >= from) { applyShortcut(shortcut) }
    }

    /// The Cover Flow row a shortcut would lead to, as `applyShortcut` leaves the paths.
    private func coverFlowPage(after shortcut: LandscapeShortcut) -> PhoneCoverFlow.Page? {
        switch shortcut {
        case .tab(let tab):
            let poppedToRoot = tab == .library || tab == selectedTab
            return PhoneCoverFlow.Page(tab: tab, path: poppedToRoot ? [] : binding(for: tab).wrappedValue)
        case .library(let destination):
            return PhoneCoverFlow.Page(tab: .library, path: [destination])
        }
    }

    // MARK: - Pushing pages

    /// Portrait tab selection switches tabs immediately without full-screen
    /// slide/offscreen transition overhead, keeping the tab bar animation locked at 120Hz.
    private func selectPortraitTab(_ tab: IOSTab) {
        guard tab != selectedTab else { return }
        let forward = Self.order(of: tab) > Self.order(of: selectedTab)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selectedTab = tab
        }

        guard !reduceMotion else { return }
        NativeTabPush.glide(forward: forward)
    }

    private static func order(of tab: IOSTab) -> Int {
        IOSTab.barItems.firstIndex { $0.tab == tab } ?? 0
    }

    /// Landscape Cover Flow comes in from the side the next page does, and leaves towards
    /// the other. The bar above it stays put.
    private var coverFlowTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        // Coming in, and going back to an ordinary page, Cover Flow pushes its own picture
        // with Core Animation (`PhoneCoverFlow.enter`, `PhoneCoverFlow.exit`).
        return .asymmetric(
            insertion: .identity,
            removal: .modifier(active: CoverFlowPush(phase: 1, leaving: true), identity: CoverFlowPush(phase: 0, leaving: true)))
    }

    /// Makes a change of page as a push from one side: tabs, landscape shortcuts and
    /// Cover Flow coming or going all move the same way, with the same timing.
    /// `tapped`: the native tab bar chose the tab itself, before this runs.
    private func slide(forward: Bool, tapped: Bool = false, _ change: @escaping () -> Void) {
        PageSlideDirection.forward = forward
        PageSlideDirection.leavingForward = forward
        let from = selectedTab
        // A tab chosen from code (the landscape bar): the native tab view would fade the
        // pages over each other, so the shown page is covered with its own picture first.
        var prepared: NativeTabPush.Prepared?
        if !reduceMotion, !tapped { prepared = NativeTabPush.prepare() }
        let coverFlowBefore = isCoverFlowUp
        change()
        guard selectedTab != from else {
            prepared?.cancel()
            return settle()
        }
        if !reduceMotion {
            let tabForward = Self.order(of: selectedTab) > Self.order(of: from)
            // A page under Cover Flow is never shown in landscape: not the one it covered,
            // nor the one it is coming in over, which the tab view swaps in some frames
            // before Cover Flow's own push catches up.
            if let prepared {
                prepared.run(forward: tabForward, tab: Self.order(of: selectedTab),
                             hidesOld: coverFlowBefore, hidesNew: isCoverFlowUp)
            } else { NativeTabPush.push(forward: tabForward) }
        }
        settle()

        func settle() {
            slideCount += 1
            let count = slideCount
            // Well after the push has ended, so nothing still moving reads the reset.
            DispatchQueue.main.asyncAfter(deadline: .now() + AppAnimation.PageSlide.duration + 0.3) {
                guard count == slideCount else { return }
                PageSlideDirection.forward = true
            }
        }
    }

    private func applyShortcut(_ shortcut: LandscapeShortcut) {
        switch shortcut {
        case .tab(let tab):
            if tab == .library || selectedTab == tab { popToRoot(tab) }
            selectedTab = tab
        case .library(let destination):
            if destination == .cloud && !account.hasAuthCookie {
                showLogin = true
                return
            }
            selectedTab = .library
            libraryPath = [destination]
        }
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home: homePath = []
        case .explore: explorePath = []
        case .library: libraryPath = []
        case .search: searchPath = []
        }
    }

    private func openDestination(_ destination: Destination) {
        player.showNowPlaying = false
        if UIDevice.current.userInterfaceIdiom == .pad {
            iPadPath.appendIfNotCurrent(destination)
            return
        }

        let path = binding(for: selectedTab)
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        NavigationStack(path: binding(for: tab)) {
            content()
                .appDestinations()
        }
        // The title bar goes too; `landscapeBackButton` stands in for its back button.
        .environment(\.phoneLandscapeChrome, isPhoneLandscape)
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .library: return $libraryPath
        case .search: return $searchPath
        }
    }
}

/// The native tab view swaps its pages with no motion. A system push
/// transition on the view holding the pages slides the next one in over the same
/// time and curve as everything else, while the floating tab bar stays put.
@MainActor
enum NativeTabPush {
    private static var lastGlideAt: CFTimeInterval = 0

    /// Lightweight render-server directional glide for portrait tab taps: avoids
    /// `CATransition(.push)`'s synchronous dual-page rasterization while keeping clear
    /// left/right directional feedback, and drops stacking during rapid bar scrubbing.
    static func glide(forward: Bool) {
        guard let (controller, container) = pages() else { return }
        if controller.view.backgroundColor == nil {
            controller.view.backgroundColor = .systemBackground
        }
        let now = CACurrentMediaTime()
        let delta = now - lastGlideAt
        lastGlideAt = now
        if delta < 0.09 {
            container.layer.removeAnimation(forKey: "coda.tabGlide")
            container.layer.removeAnimation(forKey: "coda.tabFade")
            return
        }
        let distance = min(42, max(28, container.bounds.width * 0.105))
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = (forward ? 1 : -1) * distance
        slide.toValue = 0
        slide.isAdditive = true
        slide.duration = 0.24
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        container.layer.add(slide, forKey: "coda.tabGlide")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.48
        fade.toValue = 1.0
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        container.layer.add(fade, forKey: "coda.tabFade")
    }

    /// A tab tapped in the native bar: the swap is still to be drawn, and a system push
    /// transition on the page container animates it.
    static func push(forward: Bool) {
        guard let container = pageContainer() else { return }
        let transition = CATransition()
        transition.type = .push
        transition.subtype = forward ? .fromRight : .fromLeft
        transition.duration = AppAnimation.PageSlide.duration
        transition.timingFunction = AppAnimation.PageSlide.timing
        container.layer.add(transition, forKey: "coda.tabPush")
    }

    /// A tab chosen from code. The native tab view fades the two pages over each other,
    /// which no push on top can hide, so this one is done by hand: the shown page's
    /// picture covers the swap and moves out, the container brings the next page in,
    /// and the tab view's own fade is dropped.
    @MainActor
    final class Prepared {
        private let controller: UITabBarController
        private let container: UIView
        private let picture: UIView?

        init(controller: UITabBarController, container: UIView, picture: UIView?) {
            self.controller = controller
            self.container = container
            self.picture = picture
        }

        func cancel() { picture?.removeFromSuperview() }

        /// The tab view puts the next page in place only once SwiftUI has built it, some
        /// frames later. The picture keeps the old page up until then; the push starts
        /// with the swap, together with Cover Flow, which comes in the same update.
        func run(forward: Bool, tab index: Int, hidesOld: Bool, hidesNew: Bool) {
            if hidesOld { picture?.isHidden = true }
            var waited = 0
            func check() {
                let shown = controller.selectedIndex == index
                    && controller.selectedViewController?.viewIfLoaded?.isDescendant(of: container) == true
                if shown || waited > 60 { return start(forward: forward, hidesNew: hidesNew) }
                waited += 1
                DispatchQueue.main.async(execute: check)
            }
            check()
        }

        private func start(forward: Bool, hidesNew: Bool) {
            let width = container.bounds.width
            let side: CGFloat = forward ? 1 : -1
            let duration = AppAnimation.PageSlide.duration
            CATransaction.begin()
            if hidesNew {
                let hide = CABasicAnimation(keyPath: "opacity")
                hide.fromValue = 0
                hide.toValue = 0
                // Until Cover Flow, a little behind, has covered it.
                hide.duration = duration + 0.3
                container.layer.add(hide, forKey: "coda.tabHide")
            }
            CATransaction.setCompletionBlock { [picture] in picture?.removeFromSuperview() }
            let incoming = CABasicAnimation(keyPath: "transform.translation.x")
            incoming.fromValue = side * width
            incoming.toValue = 0
            incoming.isAdditive = true
            incoming.duration = duration
            incoming.timingFunction = AppAnimation.PageSlide.timing
            container.layer.add(incoming, forKey: "coda.tabPush")
            NativeTabPush.dropFades(in: container, depth: 4)
            if let picture {
                let outgoing = CABasicAnimation(keyPath: "transform.translation.x")
                outgoing.fromValue = 0
                outgoing.toValue = -side * width
                outgoing.duration = duration
                outgoing.timingFunction = AppAnimation.PageSlide.timing
                outgoing.fillMode = .forwards
                outgoing.isRemovedOnCompletion = false
                picture.layer.add(outgoing, forKey: "coda.tabPush")
            }
            CATransaction.commit()
            // The tab view starts its fade as SwiftUI hands it the selection, in this pass
            // or the next; drop it in both.
            let container = container
            DispatchQueue.main.async {
                NativeTabPush.dropFades(in: container, depth: 4)
                DispatchQueue.main.async { NativeTabPush.dropFades(in: container, depth: 4) }
            }
        }
    }

    static func prepare() -> Prepared? {
        guard let (controller, container) = pages(), let host = container.superview else { return nil }
        let picture = container.snapshotView(afterScreenUpdates: false)
        if let picture {
            picture.frame = container.frame
            picture.isUserInteractionEnabled = false
            host.insertSubview(picture, aboveSubview: container)
        }
        return Prepared(controller: controller, container: container, picture: picture)
    }

    /// Removes cross-fades only: opacity animations and transitions, not the page's own motion.
    fileprivate static func dropFades(in view: UIView, depth: Int) {
        let layer = view.layer
        for key in layer.animationKeys() ?? [] where !key.hasPrefix("coda.") {
            guard let animation = layer.animation(forKey: key) else { continue }
            if animation is CATransition || (animation as? CAPropertyAnimation)?.keyPath == "opacity" {
                layer.removeAnimation(forKey: key)
            }
        }
        guard depth > 0 else { return }
        for subview in view.subviews { dropFades(in: subview, depth: depth - 1) }
    }

    /// The tab bar controller's child holding the pages (`UITransitionView`), beside the
    /// tab bar's own. Found by layout, not by the shown page: by the time the selection
    /// reaches SwiftUI the next page is chosen but not yet added, and the swap is still
    /// to be drawn, which is what the push animates.
    private static func pageContainer() -> UIView? { pages()?.container }

    private static func pages() -> (controller: UITabBarController, container: UIView)? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter(\.isKeyWindow)
        for window in windows {
            guard let controller = tabBarController(in: window.rootViewController) else { continue }
            let container = controller.view.subviews.first { view in
                !view.isHidden && view.bounds.size == controller.view.bounds.size
                    && !controller.tabBar.isDescendant(of: view)
            }
            return container.map { (controller, $0) }
        }
        return nil
    }

    private static func tabBarController(in controller: UIViewController?) -> UITabBarController? {
        guard let controller else { return nil }
        if let tabs = controller as? UITabBarController { return tabs }
        for child in controller.children {
            if let tabs = tabBarController(in: child) { return tabs }
        }
        return nil
    }
}

/// Applies a modifier that depends on whether the player is shown, observing
/// the flag here rather than in `IOSMainWindow.body` (see its `player`).
private struct PlayerChromeGate<Gated: ViewModifier>: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    let gated: (_ showsNowPlaying: Bool) -> Gated

    func body(content: Content) -> some View {
        content.modifier(gated(chrome.showNowPlaying))
    }
}

/// The player's cover, bound to `PlayerChromeState` here so presenting and
/// dismissing it re-renders only this modifier, not the window.
private struct PlayerChromeCover<Cover: View>: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    let onDismiss: () -> Void
    @ViewBuilder let cover: (_ isPresented: Binding<Bool>) -> Cover

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $chrome.showNowPlaying, onDismiss: onDismiss) {
            cover($chrome.showNowPlaying)
        }
    }
}

/// Toasts and the hand-off banner over the window, hidden while the player is up.
private struct PlayerChromeTopOverlay: ViewModifier {
    @ObservedObject private var chrome = PlayerChromeState.shared
    @ObservedObject var toasts: ToastCenter

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if !chrome.showNowPlaying, let toast = toasts.current {
                        ToastView(toast: toast)
                            .frame(maxWidth: 460)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if !chrome.hasCurrentTrack {
                        PlaybackHandoffBanner()
                    }
                }
                .padding(.top, 8)
            }
            .animation(.spring(duration: 0.35), value: chrome.hasCurrentTrack)
    }
}

/// Holds off auto-lock only while the setting is on, the player (cover or
/// lyrics panel — both live inside the presented Now Playing page) is shown
/// and the app is active. Exiting the player, disabling the setting or
/// backgrounding restores the system auto-lock behaviour.
///
/// Reporting does not go through any view lifecycle: previous versions
/// reported from the root view (`onChange`, then `task(id:)`), but that
/// view is covered by the player's full-screen presentation, and the
/// `false` report on exit evidently never landed — the idle timer stayed
/// disabled app-wide and even on the home screen. The coordinator instead
/// subscribes directly to the two published inputs and to app-active
/// notifications, so every transition writes synchronously while the app
/// is still active.
private struct ScreenAwake: ViewModifier {
    func body(content: Content) -> some View {
        content.onAppear { ScreenAwakeCoordinator.shared.start() }
    }
}

/// Single owner of `UIApplication.isIdleTimerDisabled`, driven by Combine
/// subscriptions rather than view updates. Applying is idempotent and every
/// input change recomputes from current values, so no transition can stick.
@MainActor
private final class ScreenAwakeCoordinator {
    static let shared = ScreenAwakeCoordinator()

    private var started = false
    private var settingOn = false
    private var playerShown = false
    private var appIsActive = true
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        appIsActive = UIApplication.shared.applicationState == .active
        // Clear any flag a previous version left behind.
        UIApplication.shared.isIdleTimerDisabled = false
        SettingsManager.shared.$keepNowPlayingAwake
            .sink { [weak self] value in
                MainActor.assumeIsolated { self?.settingOn = value; self?.apply() }
            }
            .store(in: &cancellables)
        PlayerChromeState.shared.$showNowPlaying
            .sink { [weak self] value in
                MainActor.assumeIsolated { self?.playerShown = value; self?.apply() }
            }
            .store(in: &cancellables)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appIsActive = false; self?.apply() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appIsActive = false; self?.apply() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appIsActive = true; self?.apply() }
            },
        ]
        RunLog.info(.app, "[常亮] 启动 setting=\(settingOn) player=\(playerShown) active=\(appIsActive) idleTimerDisabled=\(UIApplication.shared.isIdleTimerDisabled)")
        apply()
    }

    private func apply() {
        let awake = settingOn && playerShown && appIsActive
        if UIApplication.shared.isIdleTimerDisabled != awake {
            UIApplication.shared.isIdleTimerDisabled = awake
            RunLog.info(.app, "[常亮] idleTimerDisabled=\(awake) setting=\(settingOn) player=\(playerShown) active=\(appIsActive)")
        }
    }
}

private enum NowPlayingTransitionID {
    static let surface = "now-playing-surface"
}

/// Login requested from the player must be presented by the player itself:
/// the main window is already presenting its full-screen cover.
/// Keeping this state here also makes cancellation return to the same player.
private struct NowPlayingLoginPresenter: ViewModifier {
    @State private var showLogin = false
    @State private var loginRouter = ActionRouter()

    func body(content: Content) -> some View {
        content
            .environment(\.openLogin, loginRouter.action { showLogin = true })
            .loginSheet(isPresented: $showLogin)
    }
}

// MARK: - Mini player bar for iOS

/// Shows or hides the system tab bar through its `UITabBarController`, from outside the
/// `TabView`, so the tabs carry no `.toolbar(_:for: .tabBar)` (see `iOS26TabInterface`).
/// Also keeps the mini player's glass in step with the bar's (`TabAccessoryGlassSync`).
private struct NativeTabBarVisibility: UIViewRepresentable {
    let hidesBar: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        guard probe.hidesBar != hidesBar || !probe.didApplyOnce else { return }
        probe.hidesBar = hidesBar
        probe.apply()
    }

    final class Probe: UIView {
        var hidesBar = false
        var didApplyOnce = false
        private let glassSync = TabAccessoryGlassSync()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            guard window != nil else { return glassSync.stop() }
            // At launch this view arrives before the tab bar controller does, so the
            // sync keeps looking for it by itself; launched turned, the bar hides once found.
            glassSync.start { [weak self] in self?.updatedTabBarController() }
            updatedTabBarController()
        }

        @discardableResult
        private func updatedTabBarController() -> UITabBarController? {
            guard let tabs = window?.rootViewController.flatMap(Self.tabBarController) else { return nil }
            didApplyOnce = true
            let accent = UIColor(Theme.accent)
            if tabs.tabBar.tintColor != accent {
                tabs.tabBar.tintColor = accent
            }
            if tabs.view.tintColor != accent {
                tabs.view.tintColor = accent
            }
            if let window, window.tintColor != accent {
                window.tintColor = accent
            }
            if tabs.tabBarMinimizeBehavior != .onScrollDown {
                tabs.tabBarMinimizeBehavior = .onScrollDown
            }
            if tabs.isTabBarHidden != hidesBar { tabs.setTabBarHidden(hidesBar, animated: false) }
            return tabs
        }

        private static func tabBarController(in controller: UIViewController) -> UITabBarController? {
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let tabs = tabBarController(in: child) { return tabs }
            }
            return nil
        }
    }
}

/// The color of the tab bar's own (unselected) titles right now: black, or white
/// while the bar sits over something dark. The mini player above it uses the same.
@MainActor
private final class TabBarInk: ObservableObject {
    static let shared = TabBarInk()
    /// Nil until the bar's titles have been found.
    @Published fileprivate(set) var isLight: Bool?

    var color: Color? { isLight.map { $0 ? .white : .black } }
}

/// Over dark content iOS gives the container holding both the tab bar and the
/// accessory a dark style. The bar keeps its own titles out of that until its glass
/// really is dark; the accessory has no such exception, so its content turned white
/// beside black titles. This copies the bar's title color to `TabBarInk` for the mini
/// player's content, and gives the accessory's glass the matching style.
@MainActor
private final class TabAccessoryGlassSync {
    private weak var tabs: UITabBarController?
    private var locate: (() -> UITabBarController?)?
    private weak var label: UILabel?
    private var registration: (any UITraitChangeRegistration)?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start(locating locate: @escaping () -> UITabBarController?) {
        self.locate = locate
        if observers.isEmpty {
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stop() }
                },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.resume() }
                },
            ]
        }
        resume()
    }

    deinit {
        timer?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Trait changes report a switch at once. The bar also rebuilds its titles,
    /// which ends that registration silently, so a slow check finds the new ones.
    private func resume() {
        guard locate != nil else { return }
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.refresh() }
        }
        timer.tolerance = 0.1
        // Common modes: the bar switches while the page is being scrolled.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        // Off screen (turned, or under a full-screen player) the last color stands.
        if tabs == nil { tabs = locate?() }
        guard let tabs, !tabs.isTabBarHidden, tabs.tabBar.window != nil else { return }
        if label.map({ !Self.isPlainTitle($0) }) ?? true {
            guard let found = Self.plainTitle(in: tabs.tabBar) else { return }
            if let label, let registration { label.unregisterForTraitChanges(registration) }
            label = found
            registration = found.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UILabel, _) in
                self?.refresh()
            }
        }
        guard let label, let white = Self.gray(of: label) else { return }
        let isLight = white > 0.5
        let ink = TabBarInk.shared
        if ink.isLight != isLight {
            #if DEBUG
            RunLog.info(.app, "[玻璃] 标签栏文字灰度 \(white)，样式 \(label.traitCollection.userInterfaceStyle.rawValue)，播放条文字改为\(isLight ? "白" : "黑")，播放条玻璃\(accessoryGlass.map { String(describing: type(of: $0)) } ?? "未找到")")
            #endif
            withAnimation(.easeInOut(duration: 0.25)) { ink.isLight = isLight }
        }
        let style: UIUserInterfaceStyle = isLight ? .dark : .light
        if let glass = accessoryGlass, glass.overrideUserInterfaceStyle != style {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                glass.overrideUserInterfaceStyle = style
            }
        }
    }

    /// The accessory's outermost own view, which its glass sits in: the last one
    /// on the way up that does not hold the tab bar as well.
    private var accessoryGlass: UIView? {
        guard let tabs, let content = tabs.bottomAccessory?.contentView, content.window != nil else { return nil }
        var view = content
        while let parent = view.superview, parent !== tabs.view, !tabs.tabBar.isDescendant(of: parent) {
            view = parent
        }
        // Reached the window without meeting the tab bar: not a hierarchy we know.
        return view is UIWindow ? nil : view
    }

    private static func plainTitle(in view: UIView) -> UILabel? {
        for child in view.subviews where !child.isHidden {
            if let label = child as? UILabel, isPlainTitle(label) { return label }
            if let label = plainTitle(in: child) { return label }
        }
        return nil
    }

    private static func isPlainTitle(_ label: UILabel) -> Bool {
        label.window != nil && !label.isHidden && label.text?.isEmpty == false && gray(of: label) != nil
    }

    /// How light the title is drawn, or nil for the selected one in the accent color.
    private static func gray(of label: UILabel) -> CGFloat? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard let color = label.textColor?.resolvedColor(with: label.traitCollection),
              color.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              max(red, green, blue) - min(red, green, blue) < 0.12 else { return nil }
        return (red + green + blue) / 3
    }
}

/// Holds the mini player as the tab bar's own bottom accessory, with Liquid
/// Glass and the system zoom into the player.
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let transitionNamespace: Namespace.ID
    /// Off while the phone is turned: `LandscapeChromeBar` carries the mini player.
    let isEnabled: Bool

    /// Always attached so the TabView keeps its identity: adding the
    /// accessory later would rebuild every tab on first playback.
    ///
    /// Nothing here may change when the player opens or closes: a different
    /// accessory value makes SwiftUI hand UIKit a fresh, still empty accessory
    /// view in that update, and the zoom, finding no source in it, grows out
    /// of the middle of the screen. The same happens when any tab's root view
    /// differs on each body pass (see `SettingsDestinationRouting` in LibraryView.swift).
    ///
    /// As in MeloX, a turned phone has no accessory content at all on iOS 26.0,
    /// which has no `isEnabled:`; otherwise its zoom source would share its ID
    /// with `LandscapeChromeBar`'s while out of sight.
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) { accessory }
        } else {
            content.tabViewBottomAccessory {
                if isEnabled { accessory }
            }
        }
    }

    /// No `colorScheme` override: the content takes the tab bar's title color, which
    /// Liquid Glass switches to stay legible over what scrolls beneath (white over
    /// a dark artist hero, black otherwise); see `TabAccessoryGlassSync`.
    private var accessory: some View {
        IOSMiniPlayerAccessory(transitionNamespace: transitionNamespace)
    }
}

private struct IOSMiniPlayerAccessory: View {
    private final class PlacementMemory {
        var isInline = false
    }

    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let transitionNamespace: Namespace.ID
    /// Preserve the last resolved placement across transient `nil` intervals
    /// without mutating `@State` (which would trigger a second SwiftUI pass
    /// mid-morph and make the iOS 26 Liquid Glass tab bar icons flash).
    @State private var memory = PlacementMemory()
    @ObservedObject private var ink = TabBarInk.shared

    var body: some View {
        IOSMiniPlayerBar(presentation: presentation, ink: ink.color)
            .nowPlayingTransitionSource(in: transitionNamespace)
    }

    private var presentation: IOSMiniPlayerBar.Presentation {
        if let placement {
            memory.isInline = placement == .inline
        }
        return memory.isInline ? .inlineAccessory : .bottomAccessory
    }
}

extension View {
    @ViewBuilder
    func nowPlayingTransitionSource(in namespace: Namespace.ID?) -> some View {
        if let namespace {
            // Unclipped: a clip applies at rest too and would cut off the bar's shadow,
            // leaving Liquid Glass without an edge over a white page.
            matchedTransitionSource(id: NowPlayingTransitionID.surface, in: namespace)
        } else {
            self
        }
    }
}

#endif
