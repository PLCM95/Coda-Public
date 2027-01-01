import Combine
import SwiftUI

#if os(iOS)
// SPDX-License-Identifier: GPL-3.0-only
// Motion adapted from youshen2/MeloX at 09713edb847a0f0a3515a34f779cc630d4fe5985:
// NowPlayingMotionSpec.swift and the shared overlay in NowPlayingView.swift.
// See ThirdPartyNotices/MeloX.md for renderer adaptations.
private enum PortraitPageMotion {
    /// Artwork travel: 0.32s both directions (trimmed from Apple
    /// Music's measured ~0.37s; the sequenced clocks below shrink
    /// with it so every tail lands by ~0.35s).
    /// The other elements are deliberately NOT on this clock — Apple
    /// sequences them around the cover (see below), which is what keeps
    /// the header from flying across the lyrics.
    static func pageSwitch(reduced: Bool) -> Animation? {
        reduced ? nil : .spring(response: 0.24, dampingFraction: 1.0)
    }

    static func smooth(duration: Double) -> Animation {
        .spring(response: duration, dampingFraction: 1.0)
    }

    /// Mini header, Apple timing. Lyrics -> artwork: it rides the
    /// expanding cover's bottom edge down ~128pt and is fully faded
    /// within ~0.10s, long before the cover lands. Artwork -> lyrics:
    /// no travel at all — the offset snaps back while invisible and
    /// the header fades in place once the cover has nearly finished
    /// shrinking, so it never overlaps the artwork title block.
    // Header/panel offset+opacity are state-driven with explicit
    // withAnimation drives (see drivePortraitPageMotion), never implicit
    // .animation modifiers: stacked implicit animations share one update,
    // so the outer opacity animation (delayed fade-in) also animated the
    // offset's entry snap-back — lyrics visibly sat 300pt low while
    // fading in, and the header ghosted over them (fix35 screenshot).

    /// Lyrics panel, Apple timing. Exit: pushed down faster and
    /// farther than the header (~0.13s), so the header never crosses
    /// visible lyrics. Entry: zero displacement — the offset snaps
    /// back while invisible, then the panel fades in place starting
    /// ~0.14s into the cover shrink, overlapping its tail so the
    /// lyrics do not read as late.
    /// Artwork metadata row (title/favorite/…): Apple fades it out in
    /// ~0.10s as it rides up, and in near the end of the expansion.
    /// On the shared travel clock it lingered mid-screen as a second
    /// copy beside the mini header.
    static func artworkOpacity(showsArtwork: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return showsArtwork
            ? .easeOut(duration: 0.13).delay(0.20)
            : .easeOut(duration: 0.10)
    }
}

/// Single page-switch presentation state (S4 merge): header, panel,
/// artwork and upper-controls offset/opacity/mounting in one value, so
/// a switch invalidates the portrait body once per drive instead of
/// once per field. Defaults are the lyrics-page resting state.
private struct PortraitPagePresentation {
    var headerOffsetY: CGFloat = 0
    var headerOpacity: Double = 1
    var panelOffsetY: CGFloat = 0
    var panelOpacity: Double = 1
    var artworkOpacity: Double = 0
    var upperControlsMounted = true
    var upperControlsOpacity: Double = 1
    var upperControlsOffsetY: CGFloat = 0
    var upperControlsInteractive = true
}

/// Restarts the portrait lyrics entrance whenever any input to its reveal
/// decision changes — including returning to the lyrics page from queue /
/// comments / playlist, which the old id could not see.
/// Identity of the portrait page switch: artwork shown or not, plus
/// the content page. Behind-artwork tracking keys off this pair so
/// its onChange reads the new values, never a body-local capture of
/// the previous render (which flashed the lyrics column for a frame
/// or two when returning from queue/comments to the artwork).
private struct PortraitPageSwitchKey: Equatable {
    let showsArtwork: Bool
    let page: NowPlayingContentPage
}

private struct PortraitLyricsEntranceTaskID: Equatable {
    let expanded: Bool
    let trackID: Int?
    let prepared: Bool
    let onLyricsPage: Bool
}
#endif

/// Immersive full-window now-playing page: artwork-driven flowing backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void
    let backgroundColorScheme: ColorScheme

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingThenAction) private var dismissNowPlayingThenAction
    #endif

    @Environment(\.accessibilityReduceMotion) private var reducePlayerMotion
    @ScaledMetric(relativeTo: .title3) private var iPadMetadataHeight: CGFloat = 56
    #if os(iOS)
    // Restore the last explicit lyric/artwork choice across presentations and launches.
    @AppStorage("player.singleColumnLyricsVisible") private var showsSingleColumnLyrics = true
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    @StateObject private var motionCover = MotionCoverModel()
    /// Only `held` is read here (motion-cover pause); subscribing to
    /// that one publisher stops every gate flip re-running this body.
    @State private var blurGateHeld = LyricBlurGate.shared.held
    @State private var portraitLyricsEntrancePresented = true
    @State private var portraitLyricsEntranceStartedAt: ContinuousClock.Instant?
    @State private var portraitPreparedLyricsTrackID: Int?
    @State private var portraitControlsCollapsed = false
    @State private var portraitControlsActivityGeneration = 0
    @State private var portraitControlsInteractionActive = false
    /// The page kept behind the large artwork. Closing a panel to the artwork
    /// keeps that panel until its exit finishes; only then do the lyrics load
    /// behind the artwork, so no switch ever passes through them.
    @State private var portraitPageBehindArtwork: NowPlayingContentPage = .lyrics
    /// The artwork state before the current update; onChange refreshes it
    /// after the render, so a switch away from the artwork still reads true.
    @State private var portraitArtworkWasShown = false
    // Explicitly driven page-switch presentation (see PortraitPageMotion),
    // merged into one state value (S4): a page switch writes the whole
    // presentation once instead of fanning out across nine @State vars.
    @State private var portraitPresentation = PortraitPagePresentation()
    /// Presentation of the upper control layers (lyric line / scrubber /
    /// transport / volume) across the unified page switch. The utility
    /// bar is the resident anchor and never fades; only these layers
    /// enter and leave, on the panel's clock (see
    /// drivePortraitControlsPresentation). Mounted only while visible
    /// or transitioning, so the scrubber does not tick behind the
    /// comments/queue panels.
    @State private var portraitControlsPresentationGeneration = 0
    /// The last presentation target driven or synced. `onAppear` only
    /// syncs when this differs from the current target: re-appearing
    /// mid-transition (rotation, cover re-presentation) must not snap
    /// the upper layers to full opacity over the outgoing panel.
    @State private var portraitControlsPresentationTarget: Bool?
    @Environment(\.accessibilityVoiceOverEnabled) private var playerVoiceOverEnabled
    #endif
    @State private var showLyricsOnMobile = false
    @State private var qualityPopoverPresented = false
    /// Last 5% bucket felt on the fallback volume rail.
    @State private var volumeTickBucket: Int?
    @State private var volumeSnappedStep: Int?
    @State private var volumeDragging = false
    private enum IPadPanel: String { case lyrics, queue, comments }
    @AppStorage("player.activePanel") private var iPadPanelRaw: String = IPadPanel.lyrics.rawValue
    private var iPadPanel: IPadPanel {
        get { IPadPanel(rawValue: iPadPanelRaw) ?? .lyrics }
        nonmutating set { iPadPanelRaw = newValue.rawValue }
    }
    @State private var iPadComments: SongCommentsStore?
    @State private var playlistTrack: Track?

    #if os(iOS)
    private static let portraitMiniArtworkSize: CGFloat = 48
    #endif

    var body: some View {
        GeometryReader { geo in
            ZStack {
                #if os(iOS)
                NowPlayingTouchShield()
                    .ignoresSafeArea()
                #endif
                backdrop(size: geo.size)

                #if os(iOS)
                if usesPortraitLayout(size: geo.size) {
                    portraitLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #else
                if geo.size.width < WindowLayout.singleColumnPlayerWidth {
                    compactLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #endif
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width)
            .environment(\.playlistPanelSelected, playlistTrack != nil)
            #if os(macOS)
            .overlay(alignment: .top) {
                DesktopPlayerHandle(close: close)
                    .padding(.top, NowPlayingSplitGeometry.verticalInset(height: geo.size.height))
            }
            #endif

        }
        #if os(iOS)
        // The iPad player is an overlay. A preferredColorScheme would escape
        // to the app window, then flip the browsing page when this view exits.
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(UIDevice.current.userInterfaceIdiom == .pad ? nil : .dark)
        #else
        .environment(\.colorScheme, .dark)
        #endif
        #if os(iOS)
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openTrackDestination(.downloaded) },
            enabled: player.showNowPlaying))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying))
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        .task(id: player.currentTrack?.id) {
            await player.loadCurrentLyricsIfNeeded()
        }
        .task(id: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: motionCoverEnabled,
                                     presented: player.showNowPlaying)) {
            // Browsing never triggers a lookup, and the cover stays in place
            // while the closing page animates away.
            guard player.showNowPlaying else { return }
            await motionCover.load(motionCoverEnabled ? player.currentTrack : nil)
        }
        #endif
        .onAppear {
            if iPadPanel == .comments, let track = player.currentTrack, iPadComments?.trackID != track.id {
                iPadComments = SongCommentsStore(trackID: track.id)
            }
        }
        .onChange(of: player.currentTrack?.id) { _ in
            if playlistTrack != nil { playlistTrack = player.currentTrack }
            iPadComments = iPadPanel == .comments
                ? player.currentTrack.map { SongCommentsStore(track: $0) } : nil
        }
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func openTrackDestination(_ destination: Destination) {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad,
           player.showNowPlaying,
           let dismissThen = dismissNowPlayingThenAction {
            dismissThen.perform { onOpenDestination(destination) }
            return
        }
        #endif
        onOpenDestination(destination)
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL)
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        artworkImage == nil ? .fallback : loadedArtworkColors
        #endif
    }

    private func backdrop(size: CGSize) -> some View {
        #if os(iOS)
        let immersive = showsMotionCover(size: size)
        #else
        let immersive = false
        #endif
        // The flowing background rests while the motion cover hides it.
        return NowPlayingFluidBackground(artwork: artworkImage, artworkKey: player.currentTrack?.album.picUrl,
                                         colors: colors, playing: player.isPlaying && !immersive)
            .environment(\.colorScheme, backgroundColorScheme)
            #if os(iOS)
            .overlay {
                if let cover = motionCover.cover, usesPortraitLayout(size: size) {
                    // Mounted but paused behind the lyrics, so returning to the
                    // artwork shows a frame at once.
                    NowPlayingMotionCover(cover: cover, playing: immersive && player.isPlaying && player.showNowPlaying && !blurGateHeld,
                                          onReady: { motionCover.markReady(cover) })
                        .opacity(immersive ? 1 : 0)
                        .animation(.easeOut(duration: 0.32), value: immersive)
                        .id(cover.url)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.32), value: motionCover.cover)
            .onReceive(LyricBlurGate.shared.$held.removeDuplicates()) { held in
                blurGateHeld = held
            }
            #endif
    }

    #if os(iOS)
    private struct MotionCoverRequest: Equatable {
        let trackID: Int?
        let enabled: Bool
        let presented: Bool
    }

    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && settings.motionCoverEnabled && !reducePlayerMotion
    }

    /// The artwork page is filled by the motion cover. Until its first frame
    /// is ready the still cover stays.
    private func showsMotionCover(size: CGSize) -> Bool {
        motionCover.isReady(for: player.currentTrack) && portraitShowsArtwork && usesPortraitLayout(size: size)
    }

    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1200)
    }

    private func loadArtwork() async {
        loadedArtworkColors = .fallback
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtwork = CachedImageState()
            return
        }
        loadedArtwork = CachedImageState(url: url)
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image {
            let extracted = await ArtworkPalette.extractAsync(from: image, cacheKey: urlString)
            guard !Task.isCancelled, currentArtworkURL == url else { return }
            loadedArtwork.finish(image, for: url)
            loadedArtworkColors = extracted
        }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        loadedArtwork.finish(image, for: url)
        loadedArtworkColors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
    }
    #endif

    // MARK: - Layouts

    /// Slider dimensions shared across devices; the iPhone also uses this spacing rhythm.
    private struct ControlMetrics {
        let scale: CGFloat
        init(width: CGFloat) { scale = min(1.15, max(0.95, width / 356)) }
        init(scale: CGFloat) { self.scale = scale }
        var progressHeight: CGFloat { 52 * scale }
        var progressGap: CGFloat { 24 * scale }
        var transportHeight: CGFloat { 82 * scale }
        var transportGap: CGFloat { 36 * scale }
        var volumeHeight: CGFloat { 32 * scale }
        var utilityGap: CGFloat { 4 * scale }
        var utilityHeight: CGFloat { 50 * scale }
        var trackHeight: CGFloat { 7 * scale }
        var lyricLineHeight: CGFloat { 34 * scale }
        var totalHeight: CGFloat { 280 * scale }
    }

    #if os(iOS)
    private var upperControlsCollapsed: Bool { portraitControlsCollapsed }
    #else
    private var upperControlsCollapsed: Bool { false }
    #endif

    private func playbackControls<Utility: View>(width: CGFloat, animated: Bool = false,
                                                 metrics: ControlMetrics? = nil,
                                                 showsLyricLine: Bool = false,
                                                 upperMounted: Bool = true,
                                                 upperOpacity: Double = 1,
                                                 upperOffsetY: CGFloat = 0,
                                                 upperInteractive: Bool = true,
                                                 utilityCollapsed: Bool? = nil,
                                                 @ViewBuilder utility: () -> Utility) -> some View {
        let metrics = metrics ?? ControlMetrics(width: width)
        return VStack(spacing: 0) {
            if upperMounted {
                VStack(spacing: 0) {
                    // Apple Music style: current lyric line above the scrubber
                    // on the artwork page only, display-only. The row's height
                    // is reserved on both pages (empty on the lyrics page) so
                    // the controls sit at identical positions either way.
                    Group {
                        if showsLyricLine {
                            NowPlayingLyricLine(cursor: player.surfaceLyricsCursor, player: player)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(height: metrics.lyricLineHeight)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    controlLayer(animated: animated, offset: 180, showDelay: 0.025, hideDelay: 0.075) {
                        NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                                           trackHeight: metrics.trackHeight,
                                           onQualityPopoverChanged: { qualityPopoverPresented = $0 })
                    }
                    Color.clear.frame(height: metrics.progressGap * 0.4)
                    controlLayer(animated: animated, offset: 165, showDelay: 0.05, hideDelay: 0.05) {
                        PlayerTransportControls(width: width, height: metrics.transportHeight)
                    }
                    Color.clear.frame(height: metrics.transportGap * 0.45)
                    controlLayer(animated: animated, offset: 148, showDelay: 0.075, hideDelay: 0.025) {
                        volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
                    }
                    Color.clear.frame(height: metrics.utilityGap)
                }
                // Unified page-switch presentation: the upper layers fade
                // and rise on the panel's clock instead of popping in over
                // the outgoing comments/queue list. Hit testing follows
                // the target state with the fade's delay, never the
                // still-invisible layers.
                .opacity(upperOpacity)
                .offset(y: upperOffsetY)
                .allowsHitTesting(upperInteractive && !upperControlsCollapsed)
                .accessibilityHidden(!upperInteractive || upperControlsCollapsed)
            } else {
                // Reserve the upper layers' height so the utility bar
                // stays anchored at the bottom on every page.
                Color.clear.frame(height: metrics.totalHeight - metrics.utilityHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            controlLayer(animated: animated, offset: 128, showDelay: 0.10, hideDelay: 0,
                         collapsed: utilityCollapsed) {
                utility().frame(height: metrics.utilityHeight)
            }
            .allowsHitTesting(!(utilityCollapsed ?? false))
            .accessibilityHidden(utilityCollapsed ?? false)
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func controlLayer<Content: View>(animated: Bool, offset: CGFloat,
                                             showDelay: Double, hideDelay: Double,
                                             collapsed: Bool? = nil,
                                             @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        if animated {
            portraitControlLayer(offset: offset, showDelay: showDelay, hideDelay: hideDelay,
                                 collapsed: collapsed, content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }

    @ViewBuilder
    private func regularLayout(size: CGSize) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneRegularLayout(size: size)
        } else {
            iPadRegularLayout(size: size)
        }
        #else
        desktopRegularLayout(size: size)
        #endif
    }

    private func usesPortraitLayout(size: CGSize) -> Bool {
        #if os(iOS)
        return size.width < 600 || size.height > size.width
        #else
        return false
        #endif
    }

    private func singleColumnTrackHeader(width: CGFloat) -> some View {
        #if os(iOS)
        let artworkSize = Self.portraitMiniArtworkSize
        #else
        let artworkSize: CGFloat = 72
        #endif
        return HStack(alignment: .center, spacing: Theme.Spacing.control) {
            #if os(iOS)
            portraitArtworkLink(size: artworkSize, expanded: false)
            #else
            artworkView(size: artworkSize, cornerRadius: 12)
            #endif
            let actionsWidth: CGFloat = player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
            NowPlayingTrackInfoRow(
                onOpenDestination: openTrackDestination,
                largeMetadata: true,
                usesPortraitHeaderSizing: true,
                usesQueueRowSizing: true,
                movesMoreToDeviceRow: true,
                showsMoreBesideFavorite: true,
                metadataWidth: max(0, width - artworkSize - Theme.Spacing.control - actionsWidth),
                onAddToPlaylist: togglePlaylistPanel
            )
            .frame(maxWidth: .infinity)
        }
        .frame(width: width)
        .frame(minHeight: artworkSize)
        .fixedSize(horizontal: false, vertical: true)
    }

    #if os(iOS)
    /// Shared vertical composition for iPad portrait and iPhone. The viewport
    /// reuses the landscape panels while the controls keep their own space.
    private func portraitLayout(size: CGSize) -> some View {
        portraitControlsAutoHide(portraitLayoutContent(size: size), showsArtwork: portraitShowsArtwork)
    }

    private var portraitShowsArtwork: Bool {
        !showsSingleColumnLyrics && iPadPanel == .lyrics && playlistTrack == nil
    }

    /// The playback controls float over the lyrics and fade out after 3s of
    /// inactivity while playing. Shared by iPhone portrait and landscape.
    private func portraitControlsAutoHide<Content: View>(_ content: Content, showsArtwork: Bool) -> some View {
        content
            // Rotation swaps the layout subtree; keep the remembered collapse
            // state and only restart the idle timer. Artwork mode always shows them.
            .onAppear {
                if showsArtwork { registerPortraitControlsActivity() } else { restartPortraitControlsIdleTimer() }
            }
            .onChange(of: player.showNowPlaying) { shown in
                if shown { registerPortraitControlsActivity() }
            }
            .onChange(of: iPadPanel) { _ in registerPortraitControlsActivity() }
            .onChange(of: playlistTrack?.id) { _ in registerPortraitControlsActivity() }
            .onChange(of: usesPortraitLyricsInterface) { usesLyrics in
                // A track change clears lyrics while the next ones load; keep
                // collapsed controls hidden then. Reveal only for a song without lyrics.
                if usesLyrics || player.lyrics == nil {
                    restartPortraitControlsIdleTimer()
                } else {
                    registerPortraitControlsActivity()
                }
            }
            .onChange(of: player.currentTrack?.id) { _ in restartPortraitControlsIdleTimer() }
            .onChange(of: player.isPlaying) { _ in registerPortraitControlsActivity() }
            .onChange(of: playerVoiceOverEnabled) { _ in registerPortraitControlsActivity() }
            .onChange(of: settings.lyricsAutoFullscreen) { enabled in
                if enabled { restartPortraitControlsIdleTimer() } else { registerPortraitControlsActivity() }
            }
            .onChange(of: qualityPopoverPresented) { _ in registerPortraitControlsActivity() }
            .task(id: portraitControlsActivityGeneration) {
                guard !showsArtwork, settings.lyricsAutoFullscreen, player.isPlaying, usesPortraitLyricsInterface, !portraitControlsCollapsed,
                      !playerVoiceOverEnabled, !portraitControlsInteractionActive, !qualityPopoverPresented else { return }
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard !Task.isCancelled, usesPortraitLyricsInterface, !qualityPopoverPresented else { return }
                setPortraitControlsVisible(false)
            }
    }

    private func portraitLayoutContent(size: CGSize) -> some View {
        let isNarrow = size.width < 600
        let inset: CGFloat = isNarrow ? 24 : min(72, size.width * 0.06)
        let width = max(0, min(size.width - inset * 2, 960))
        // The header and panels share the progress bar's width, as on Mac.
        let contentWidth = portraitControlsWidth(availableWidth: width)
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        let showsArtwork = !showsSingleColumnLyrics && showsFullControls
        // The entrance gate applies to the lyrics page only; queue /
        // comments / playlist must never be hidden by it.
        let lyricsVisible = !showsArtwork
            && (!showsFullControls || portraitLyricsEntrancePresented)
        // Lyrics, comments, queue and playlist are independent pages: the
        // artwork switches straight to a panel and back, never via the lyrics.
        let contentPage = currentContentPage
        let displayedPage = showsArtwork ? portraitPageBehindArtwork : contentPage
        let trackID = player.currentTrack?.id
        // Prepared is meaningless off the lyrics page: counting it there
        // let the entrance present itself behind queue/comments, so the
        // return to lyrics revealed an uncentred column with no gate.
        let lyricsPrepared = showsFullControls
            && (player.lyrics?.isEmpty != false
                || portraitPreparedLyricsTrackID == trackID)
        let topPadding: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 64 : 34
        let bottomPadding: CGFloat = 8
        let availableHeight = max(0, size.height - topPadding - bottomPadding)
        let metrics = ControlMetrics(width: contentWidth)
        // Deterministic, never measured: the measured height lagged page
        // switches (utility bar in queue/comments, full controls on the
        // lyrics page), so the lyric mask's bottom edge sat inside the
        // control bar for the first frames after returning from a panel.
        // Full height and utility height are separate constants of the
        // page, known before the switch renders.
        let controlsHeight = metrics.totalHeight
        let artworkAreaHeight = max(0, availableHeight - controlsHeight - iPadMetadataHeight - 32)
        let expandedCoverSize = max(0, min(width, artworkAreaHeight))
        let expandedArtworkFrame = CGRect(
            x: (width - expandedCoverSize) / 2,
            y: (artworkAreaHeight - expandedCoverSize) / 2,
            width: expandedCoverSize,
            height: expandedCoverSize
        )
        return ZStack(alignment: .bottom) {
            // Keep the lyric viewport alive across artwork toggles. Recreating
            // its native text hosts during the transition stalls the first frames.
            VStack(spacing: isNarrow ? Theme.Spacing.small : Theme.Spacing.component) {
                singleColumnTrackHeader(width: contentWidth)
                // Apple: rides the cover's bottom edge down and fades
                // within 0.10s on exit; snaps back invisible and fades
                // in place on entry. Offset/opacity animate separately
                // so the entry snap is not itself animated.
                .offset(y: portraitPresentation.headerOffsetY)
                .opacity(portraitPresentation.headerOpacity)

                // Pages fade on the container clock only while the panel
                // is on screen; a page chosen from the artwork is in
                // place before the panel appears.
                playbackContentPanel(page: displayedPage,
                                     animated: !showsArtwork && !portraitArtworkWasShown
                                         && !reducePlayerMotion,
                                     unifiedClock: true)
                    .environment(\.nowPlayingLyricsPresented,
                                 !showsArtwork && player.showNowPlaying && displayedPage == .lyrics)
                    .environment(\.nowPlayingLyricsInitialFocusPrepared, {
                        guard player.currentTrack?.id == trackID else { return }
                        portraitPreparedLyricsTrackID = trackID
                    })
                    .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                        isVisible: !portraitControlsCollapsed,
                        // The panel always stops above the utility bar
                        // (padding below), so the overlay the lyrics
                        // anchor against is the controls above that bar.
                        // Anchor position is unchanged: viewport and
                        // overlay both shrink by utilityHeight.
                        bottomOverlayHeight: metrics.totalHeight - metrics.utilityHeight,
                        onVisibilityChange: { setPortraitControlsVisible($0) },
                        onInteraction: togglePortraitControlsFromTap
                    ) : nil)
                    // Constant geometry on every page: the panel frame
                    // never changes height across lyrics/comments/queue
                    // or artwork switches, so the lyric viewport and its
                    // 0.57 anchor cannot jump mid-transition (beta3
                    // keeps lyrics at the expected position throughout).
                    .padding(.bottom, metrics.utilityHeight)
                    // As on Mac, lyrics, comments, queue and playlist panels
                    // start at the header's leading edge with no own gutter.
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .environment(\.nowPlayingHeaderSpacing, isNarrow ? Theme.Spacing.small : Theme.Spacing.component)
                    .layoutPriority(-1)
                    // No scale on the panel: scaling the lyric text stack
                    // re-rasterises every row each frame. Apple timing:
                    // exit pushes down fast, entry is a delayed fade in
                    // place (offset snaps back while invisible).
                    .offset(y: portraitPresentation.panelOffsetY)
                    .opacity(portraitPresentation.panelOpacity)
            }
            .frame(width: contentWidth)
            .allowsHitTesting(!showsArtwork)
            .accessibilityHidden(showsArtwork)

            portraitArtworkContent(width: width, availableHeight: availableHeight, controlsHeight: controlsHeight, coverSize: expandedCoverSize)
                .offset(y: showsArtwork || reducePlayerMotion ? 0 : -300)
                .animation(PortraitPageMotion.pageSwitch(reduced: reducePlayerMotion), value: showsArtwork)
                // Opacity outside the offset's animation scope, state-driven
                // on Apple's fast fade (see PortraitPageMotion).
                .opacity(portraitPresentation.artworkOpacity)
                .allowsHitTesting(showsArtwork)
                .accessibilityHidden(!showsArtwork)

            // Annotation buttons live outside the moving panel: riding
            // its 300pt exit push carried them down into the control
            // bar while still visible. Anchored here they only fade,
            // on the panel's own opacity clock (0.2s out, delayed in).
            // Keyed to the displayed page for the same reason: mounting
            // on the instantaneous selection popped the buttons in at
            // full opacity over the outgoing comments/queue list.
            if displayedPage == .lyrics || portraitPresentation.upperControlsMounted {
                iPadLyricsAnnotationButtons
                    .offset(y: portraitControlsCollapsed ? 64 : -metrics.totalHeight)
                    .scaleEffect(portraitControlsCollapsed ? 0.82 : 1)
                    .opacity(portraitControlsCollapsed ? 0 : min(portraitPresentation.panelOpacity, portraitPresentation.upperControlsOpacity))
                    .allowsHitTesting(!portraitControlsCollapsed && !showsArtwork && displayedPage == .lyrics && portraitPresentation.upperControlsInteractive)
                    .accessibilityHidden(portraitControlsCollapsed || showsArtwork)
                    .animation(portraitInterfaceAnimation(duration: 0.24,
                        delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                    .frame(width: contentWidth, alignment: .trailing)
            }

            // One controls tree remains in place for every page: the
            // utility bar is the resident anchor, the upper layers
            // present on the unified clock. Swapping trees here popped
            // the full controls in over the outgoing panel.
            portraitPlaybackControls(width: width, allowsArtwork: true, showsLyricLine: showsArtwork,
                                     showsFullControls: showsFullControls)
        }
        .frame(width: width)
        .overlay {
            portraitSharedArtwork(
                expanded: showsArtwork,
                expandedFrame: expandedArtworkFrame,
                headerLeading: (width - contentWidth) / 2
            )
        }
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onChange(of: PortraitPageSwitchKey(showsArtwork: showsArtwork, page: contentPage)) { old, new in
            // The page behind the artwork only tracks switches that land
            // off the artwork; landing on it keeps the outgoing panel
            // behind the cover until its exit finishes.
            if !new.showsArtwork { portraitPageBehindArtwork = new.page }
            if old.page != new.page {
                // Leaving the lyrics page (queue/comments/playlist) invalidates
                // the entrance outright; returning starts a fresh gated entry
                // instead of revealing wherever the column was left.
                portraitLyricsEntrancePresented = false
                portraitPreparedLyricsTrackID = nil
                portraitLyricsEntranceStartedAt = new.page == .lyrics && !new.showsArtwork ? .now : nil
            }
            if old.showsArtwork != new.showsArtwork {
                drivePortraitPageMotion(showsArtwork: new.showsArtwork)
                // Blur/fluid unload outlasts the 0.32s switch (0.40s), so blur
                // restoration lands after the motion, never in its tail.
                LyricBlurGate.shared.beginArtworkTransition()
                portraitArtworkWasShown = new.showsArtwork
                registerPortraitControlsActivity()
                if !new.showsArtwork {
                    // No entrance gate on the artwork <-> lyrics switch: the
                    // column is resident and re-centres itself on entry within
                    // the first runloops, while the panel is still fading in
                    // on the shared clock. Gating here started the lyrics'
                    // motion mid-travel — the second velocity bump. The gate
                    // remains for reopening now-playing and returning from
                    // queue/comments, where no switch motion covers the entry.
                    portraitLyricsEntrancePresented = true
                    portraitLyricsEntranceStartedAt = nil
                }
            }
        }
        .onChange(of: player.showNowPlaying) { shown in
            // Closing drops the prepared marker; reopening on the lyrics
            // page is a fresh gated entry, so a swipe-down/reopen can
            // never reveal the position from before dismissal.
            portraitPreparedLyricsTrackID = nil
            if shown && !portraitShowsArtwork {
                portraitLyricsEntrancePresented = false
                portraitLyricsEntranceStartedAt = .now
            }
        }
        .onChange(of: trackID) { _ in
            // A prepared marker belongs to one track's centring only. The
            // column itself self-gates its remount reveal; this keeps the
            // next artwork return honest.
            portraitPreparedLyricsTrackID = nil
        }
        .onAppear {
            // Read the live computed values, never this render's local
            // lets: appearing after a switch has already been driven
            // would otherwise sync the stale page's presentation and
            // snap the controls in over the outgoing panel.
            let liveShowsArtwork = portraitShowsArtwork
            let liveShowsFullControls = iPadPanel == .lyrics && playlistTrack == nil
            portraitArtworkWasShown = liveShowsArtwork
            if !liveShowsArtwork { portraitPageBehindArtwork = currentContentPage }
            if portraitControlsPresentationTarget != liveShowsFullControls {
                syncPortraitPageMotion(
                    showsArtwork: liveShowsArtwork,
                    lyricsVisible: !liveShowsArtwork
                        && (!liveShowsFullControls || portraitLyricsEntrancePresented))
                syncPortraitControlsPresentation(showsFullControls: liveShowsFullControls)
            }
        }
        .onChange(of: showsFullControls) { showsFull in
            drivePortraitControlsPresentation(showsFullControls: showsFull)
        }
        .onChange(of: lyricsVisible) { visible in
            drivePortraitPanelOpacity(visible: visible)
        }
        .task(id: showsArtwork) {
            guard portraitShowsArtwork, portraitPageBehindArtwork != .lyrics else { return }
            do { try await Task.sleep(for: .seconds(0.6)) } catch { return }
            guard portraitShowsArtwork else { return }
            portraitPageBehindArtwork = .lyrics
        }
        .task(id: PortraitLyricsEntranceTaskID(
            expanded: showsArtwork, trackID: trackID,
            prepared: lyricsPrepared, onLyricsPage: showsFullControls
        )) {
            guard !showsArtwork, showsFullControls, !portraitLyricsEntrancePresented else { return }
            await Task.yield()
            let start = portraitLyricsEntranceStartedAt ?? .now
            // Prepared means the column has centred the current line; reveal
            // almost immediately so the fade runs with the artwork travel
            // instead of after it (the old 0.07s hold read as a brief
            // no-lyrics beat). 0.02s still lets the entry sync's deferred
            // follow land before the first visible frame. The unprepared
            // 0.35s is only a fallback: entry sync now reports prepared as
            // soon as it centres, which restarts this task past deadline.
            let deadline = start.advanced(by: .seconds(lyricsPrepared ? 0.02 : 0.35))
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining > .zero { try await Task.sleep(for: remaining) }
                try Task.checkCancellation()
            } catch { return }
            portraitLyricsEntrancePresented = true
        }
        .accessibilityIdentifier("portraitNowPlaying")
    }

    /// Explicit drives for the page-switch presentation state. Entry
    /// offsets animate back in 0.10s while their opacity fades are still
    /// in their delay (panel 0.14s, header 0.24s), so the return travel
    /// is invisible and rapid reversals retarget smoothly instead of
    /// snapping mid-fade.
    private func drivePortraitPageMotion(showsArtwork: Bool) {
        if reducePlayerMotion {
            portraitPresentation.headerOffsetY = 0
            portraitPresentation.panelOffsetY = 0
            portraitPresentation.headerOpacity = showsArtwork ? 0 : 1
            portraitPresentation.artworkOpacity = showsArtwork ? 1 : 0
            return
        }
        if showsArtwork {
            withAnimation(.easeOut(duration: 0.10)) {
                portraitPresentation.headerOffsetY = 128
                portraitPresentation.headerOpacity = 0
            }
            withAnimation(.easeOut(duration: 0.10)) {
                portraitPresentation.panelOffsetY = 300
            }
        } else {
            withAnimation(.easeOut(duration: 0.10)) {
                portraitPresentation.headerOffsetY = 0
                portraitPresentation.panelOffsetY = 0
            }
            withAnimation(.easeOut(duration: 0.10).delay(0.24)) {
                portraitPresentation.headerOpacity = 1
            }
        }
        withAnimation(PortraitPageMotion.artworkOpacity(showsArtwork: showsArtwork, reduced: false)) {
            portraitPresentation.artworkOpacity = showsArtwork ? 1 : 0
        }
    }

    private func drivePortraitPanelOpacity(visible: Bool) {
        if reducePlayerMotion {
            portraitPresentation.panelOpacity = visible ? 1 : 0
            return
        }
        withAnimation(visible ? .easeInOut(duration: 0.24).delay(0.14) : .easeInOut(duration: 0.2)) {
            portraitPresentation.panelOpacity = visible ? 1 : 0
        }
    }

    /// Unified transition for lyrics/comments/queue/playlist <-> artwork:
    /// one clock for every route, decided by whether the full controls
    /// belong on screen. Lyrics <-> artwork never flips this, so the
    /// Apple-timed cover switch is untouched. Entering, the upper
    /// layers wait out the panel's exit fade, then fade/rise in
    /// over 0.14s and land before the cover (0.32s), becoming
    /// interactive only once mostly visible; leaving, they
    /// fade out in 0.10s with the artwork metadata while the incoming
    /// panel fades in after its 0.14s delay — a crossfade around the
    /// resident utility bar, never controls stacked on a list and
    /// never a hole. State-driven, so rapid reversals retarget.
    private func drivePortraitControlsPresentation(showsFullControls: Bool) {
        portraitControlsPresentationGeneration += 1
        let generation = portraitControlsPresentationGeneration
        portraitControlsPresentationTarget = showsFullControls
        if reducePlayerMotion {
            syncPortraitControlsPresentation(showsFullControls: showsFullControls)
            return
        }
        if showsFullControls {
            portraitPresentation.upperControlsMounted = true
            portraitPresentation.upperControlsInteractive = false
            // A stale full opacity (interrupted exit, cancelled
            // unmount, an onAppear sync) would make the delayed fade
            // a no-op and stack the controls at full brightness over
            // the outgoing panel — the pre-unified-transition look.
            // Snap back to the entry state first; a genuine mid-exit
            // reversal (partial opacity) keeps animating from where
            // it is, so rapid switches do not flicker.
            if portraitPresentation.upperControlsOpacity > 0.85 {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    portraitPresentation.upperControlsOpacity = 0
                    portraitPresentation.upperControlsOffsetY = 16
                }
            }
            withAnimation(.easeOut(duration: 0.14).delay(0.06)) {
                portraitPresentation.upperControlsOpacity = 1
                portraitPresentation.upperControlsOffsetY = 0
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                guard generation == portraitControlsPresentationGeneration,
                      iPadPanel == .lyrics, playlistTrack == nil else { return }
                portraitPresentation.upperControlsInteractive = true
            }
        } else {
            portraitPresentation.upperControlsInteractive = false
            withAnimation(.easeOut(duration: 0.10)) {
                portraitPresentation.upperControlsOpacity = 0
                portraitPresentation.upperControlsOffsetY = 16
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(110))
                guard generation == portraitControlsPresentationGeneration,
                      !(iPadPanel == .lyrics && playlistTrack == nil) else { return }
                portraitPresentation.upperControlsMounted = false
            }
        }
    }

    private func syncPortraitControlsPresentation(showsFullControls: Bool) {
        portraitControlsPresentationGeneration += 1
        portraitControlsPresentationTarget = showsFullControls
        var presentation = portraitPresentation
        presentation.upperControlsMounted = showsFullControls
        presentation.upperControlsOpacity = showsFullControls ? 1 : 0
        presentation.upperControlsOffsetY = showsFullControls ? 0 : 16
        presentation.upperControlsInteractive = showsFullControls
        portraitPresentation = presentation
    }

    private func syncPortraitPageMotion(showsArtwork: Bool, lyricsVisible: Bool) {
        var presentation = portraitPresentation
        presentation.headerOffsetY = showsArtwork && !reducePlayerMotion ? 128 : 0
        presentation.headerOpacity = showsArtwork ? 0 : 1
        presentation.panelOffsetY = showsArtwork && !reducePlayerMotion ? 300 : 0
        presentation.panelOpacity = lyricsVisible ? 1 : 0
        presentation.artworkOpacity = showsArtwork ? 1 : 0
        portraitPresentation = presentation
    }

    /// Artwork occupies the space above metadata and the same playback controls.
    /// Its size is computed deterministically from the container size so no
    /// hidden duplicate view tree or PreferenceKey loop is needed.
    private func portraitArtworkContent(width: CGFloat, availableHeight: CGFloat, controlsHeight: CGFloat, coverSize: CGFloat) -> some View {
        let controlsWidth = portraitControlsWidth(availableWidth: width)
        return VStack(spacing: 0) {
            portraitArtworkLink(size: coverSize, expanded: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            NowPlayingTrackInfoRow(
                onOpenDestination: openTrackDestination,
                largeMetadata: true,
                usesPortraitHeaderSizing: true,
                movesMoreToDeviceRow: true,
                showsMoreBesideFavorite: true,
                metadataWidth: max(0, controlsWidth - portraitMetadataActionsWidth),
                onAddToPlaylist: togglePlaylistPanel
            )
            .frame(width: controlsWidth, alignment: .leading)
            .frame(minHeight: iPadMetadataHeight)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 20)
            .padding(.bottom, 12)
            Color.clear.frame(height: controlsHeight)
                .accessibilityHidden(true)
        }
        .frame(width: width, height: availableHeight)
    }

    /// One overlay travels between the expanded artwork frame and the 48pt song
    /// header; page details animate independently underneath it (original logic).
    @ViewBuilder
    private func portraitSharedArtwork(expanded: Bool, expandedFrame: CGRect, headerLeading: CGFloat) -> some View {
        if expandedFrame.width > 0 {
            let miniSize = Self.portraitMiniArtworkSize
            let frame = expanded ? expandedFrame : CGRect(x: headerLeading, y: 0, width: miniSize, height: miniSize)
            let pausedInset = expanded && !player.isPlaying ? frame.width * (1 - 0.74) / 2 : 0
            let displayedFrame = frame.insetBy(dx: pausedInset, dy: pausedInset)
            let motionReady = motionCover.isReady(for: player.currentTrack)
            // Travel as a pure layer transform: the artwork keeps its
            // expanded size and scales down to the header. Animating the
            // frame instead re-laid-out and re-sampled the full-size cover
            // and re-blurred its shadow every frame (the visible judder and
            // ghosting); a transform lets the compositor scale one texture.
            let travelScale = displayedFrame.width / expandedFrame.width
            NowPlayingPortraitArtwork(
                image: artworkImage,
                isArtworkPage: expanded,
                isPlaying: player.isPlaying,
                cornerRadius: expanded ? 12 : 5 / travelScale
            )
                .frame(width: expandedFrame.width, height: expandedFrame.height)
                .scaleEffect(travelScale)
                .position(x: displayedFrame.midX, y: displayedFrame.midY)
                .animation(PortraitPageMotion.pageSwitch(reduced: reducePlayerMotion), value: expanded)
                .animation(reducePlayerMotion ? nil : PortraitPageMotion.smooth(duration: 0.48),
                           value: player.isPlaying)
                // The motion cover takes over the page; the still cover comes
                // back as it travels to the lyrics header.
                .opacity(expanded && motionReady ? 0 : 1)
                .animation(PortraitPageMotion.pageSwitch(reduced: reducePlayerMotion), value: expanded && motionReady)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func portraitArtworkLink(size: CGFloat, expanded: Bool) -> some View {
        if !expanded {
            Button {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    portraitControlsCollapsed = false
                }
                showsSingleColumnLyrics = false
                playlistTrack = nil
                iPadPanel = .lyrics
            } label: {
                Color.clear
                    .frame(width: size, height: size)
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .noFocusRing()
            .accessibilityLabel("返回专辑封面")
            .accessibilityIdentifier("portraitSmallArtwork")
        } else {
            Button {
                close()
            } label: {
                Color.clear
                    .frame(width: size, height: size)
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .noFocusRing()
            .accessibilityLabel("收起正在播放")
            .accessibilityIdentifier("portraitLargeArtwork")
        }
    }

    private var portraitMetadataActionsWidth: CGFloat {
        player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
    }

    private var usesPortraitLyricsInterface: Bool {
        iPadPanel == .lyrics && playlistTrack == nil && player.lyrics?.isEmpty == false
    }

    private func portraitControlsWidth(availableWidth: CGFloat) -> CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad
            ? max(0, availableWidth) : max(0, min(availableWidth - 16, 420))
    }

    private func portraitPlaybackControls(width: CGFloat, allowsArtwork: Bool,
                                          metrics: ControlMetrics? = nil,
                                          showsLyricLine: Bool = false,
                                          showsFullControls: Bool = true) -> some View {
        let controlsWidth = portraitControlsWidth(availableWidth: width)
        return playbackControls(width: controlsWidth, animated: true, metrics: metrics,
                                showsLyricLine: showsLyricLine,
                                upperMounted: portraitPresentation.upperControlsMounted,
                                upperOpacity: portraitPresentation.upperControlsOpacity,
                                upperOffsetY: portraitPresentation.upperControlsOffsetY,
                                upperInteractive: portraitPresentation.upperControlsInteractive,
                                utilityCollapsed: showsFullControls && portraitControlsCollapsed) {
            portraitUtilityBar(allowsArtwork: allowsArtwork)
        }
        .background {
            // Only the presented upper layers own this tap shield; while
            // they are away the panel behind must keep its touches.
            if portraitPresentation.upperControlsInteractive && !portraitControlsCollapsed {
                Color.clear.contentShape(Rectangle()).onTapGesture {}
            }
        }
        .background {
            NowPlayingControlsTouchObserver(isEnabled: portraitPresentation.upperControlsInteractive && !portraitControlsCollapsed) { active in
                portraitControlsInteractionActive = active
            }
        }
        .onChange(of: portraitControlsInteractionActive) { _ in
            // Cancel the pending hide on touch-down; start a fresh idle interval
            // on release (including gesture cancellation), even after a long hold.
            registerPortraitControlsActivity()
        }
    }

    private func portraitControlLayer<Content: View>(
        offset: CGFloat, showDelay: Double, hideDelay: Double,
        collapsed: Bool? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        // The utility bar overrides this off the lyrics/artwork pages:
        // auto-hide belongs to the full controls, the anchor bar stays.
        let collapsed = collapsed ?? portraitControlsCollapsed
        return content()
            .offset(y: collapsed && !reducePlayerMotion ? offset : 0)
            .opacity(collapsed ? 0 : 1)
            .animation(portraitInterfaceAnimation(duration: 0.24,
                delay: collapsed ? hideDelay : showDelay), value: collapsed)
    }

    private func portraitInterfaceAnimation(duration: Double, delay: Double = 0) -> Animation? {
        guard !reducePlayerMotion else { return nil }
        return .spring(response: duration, dampingFraction: 1.0).delay(delay)
    }

    private func registerPortraitControlsActivity() {
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = false
        }
    }

    /// Restarts the 3s idle interval without revealing collapsed controls.
    private func restartPortraitControlsIdleTimer() {
        portraitControlsActivityGeneration &+= 1
    }

    /// A tap on blank lyric space toggles the controls. Hiding by hand also
    /// works while paused; VoiceOver keeps them visible.
    private func togglePortraitControlsFromTap() {
        guard !portraitControlsCollapsed, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
              !portraitControlsInteractionActive, !qualityPopoverPresented else {
            registerPortraitControlsActivity()
            return
        }
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = true
        }
    }

    private func setPortraitControlsVisible(_ visible: Bool) {
        if visible {
            registerPortraitControlsActivity()
        } else {
            guard player.isPlaying, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
                  !portraitControlsCollapsed, !portraitControlsInteractionActive, !qualityPopoverPresented else { return }
            portraitControlsActivityGeneration &+= 1
            withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
                portraitControlsCollapsed = true
            }
        }
    }

    private func portraitUtilityBar(allowsArtwork: Bool) -> some View {
        // Four equal slots: AirPlay + comments / queue / lyrics, evenly
        // spread like Apple Music's bottom row.
        HStack(spacing: 0) {
            CurrentPlaybackDeviceButton(showsName: false, iconSize: 21,
                                        symbolOverride: "airplayaudio")
                .frame(maxWidth: .infinity)
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil, iconSize: 20) {
                    Haptics.fire(.panel)
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                .frame(maxWidth: .infinity)
                iPadPanelButton("list.bullet", label: "待播清单", selected: iPadPanel == .queue && playlistTrack == nil, iconSize: 20) {
                    Haptics.fire(.panel)
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                .frame(maxWidth: .infinity)
                iPadPanelButton("quote.bubble", label: "歌词",
                                selected: iPadPanel == .lyrics && playlistTrack == nil
                                    && (!allowsArtwork || showsSingleColumnLyrics),
                                iconSize: 20) {
                    Haptics.fire(.panel)
                    // Only the resident page layers animate. Do not propagate
                    // a layout animation into the lyric glyphs or volume slider.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        portraitControlsCollapsed = false
                    }
                    if allowsArtwork {
                        showsSingleColumnLyrics = iPadPanel == .lyrics && playlistTrack == nil
                            ? !showsSingleColumnLyrics : true
                    }
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
                .accessibilityValue(iPadPanel == .lyrics && playlistTrack == nil
                    && (!allowsArtwork || showsSingleColumnLyrics) ? "已显示" : "已收起")
                .accessibilityHint(allowsArtwork ? "切换歌词与大封面" : "显示歌词")
                .accessibilityIdentifier("portraitLyricsToggle")
                .frame(maxWidth: .infinity)
        }
        .frame(height: 48)
    }

    #endif

    private var currentContentPage: NowPlayingContentPage {
        if let playlistTrack { return .playlist(playlistTrack) }
        switch iPadPanel {
        case .lyrics: return .lyrics
        case .queue: return .queue
        case .comments: return .comments
        }
    }

    private var playbackContentPanel: some View {
        playbackContentPanel(page: currentContentPage, animated: true)
    }

    /// Shows exactly one page. Only the outgoing and incoming pages take part
    /// in a switch; nothing else is mounted underneath.
    /// One fade clock for every portrait page switch: the outgoing page
    /// leaves over 0.2s, the incoming one fades in over 0.24s
    /// (beta3 panel timing, direct crossfade). Artwork switches pass animated=false and ride the
    /// container clock alone, so no path ever runs two clocks at once.
    private var unifiedPageTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeInOut(duration: 0.24)),
            removal: .opacity.animation(.easeInOut(duration: 0.2))
        )
    }

    private func playbackContentPanel(page: NowPlayingContentPage, animated: Bool,
                                      unifiedClock: Bool = false) -> some View {
        let transition: AnyTransition = unifiedClock
            ? (animated ? unifiedPageTransition : .identity)
            : .opacity
        return ZStack {
            switch page {
            case .playlist(let track):
                NowPlayingAddToPlaylistColumn(track: track) { playlistTrack = nil }
                    .id(track.id)
                    .transition(transition)
            case .comments:
                if let track = player.currentTrack, let comments = iPadComments,
                   comments.trackID == track.id {
                    SongCommentsColumn(track: track, model: comments)
                        .id(track.id)
                        .transition(transition)
                }
            case .queue:
                IOSInlinePlaybackQueueView()
                    .transition(transition)
            case .lyrics:
                lyricsPanelContent
                    .transition(transition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(unifiedClock ? nil : (animated ? .easeInOut(duration: 0.24) : nil),
                   value: page)
    }

    @ViewBuilder
    private var lyricsPanelContent: some View {
        if hasLyricsColumn || player.lyrics?.isInstrumental == true {
            lyricsColumn
        } else {
            VStack(spacing: Theme.Spacing.control) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 32, weight: .light))
                Text("暂无歌词")
                    .font(.subheadline)
            }
            .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func iPadRegularLayout(size: CGSize) -> some View {
        #if os(macOS)
        let allowsHidingVolume = true
        #else
        let allowsHidingVolume = false
        #endif
        // Cover, controls and gaps are solved together so tall viewports
        // scale and center the column instead of leaving a hole above the footer.
        let plan = NowPlayingSplitColumnPlan(size: size, metadataHeight: iPadMetadataHeight,
                                             allowsHidingVolume: allowsHidingVolume)
        let layout = plan.geometry
        let footerHeight = plan.footerHeight
        return HStack(spacing: 0) {
            playbackControlColumn(plan: plan, columnWidth: layout.halfWidth,
                                  onAddToPlaylist: togglePlaylistPanel)
                .frame(height: layout.contentHeight, alignment: .top)
            VStack(spacing: Theme.Spacing.small) {
                playbackContentPanel
                    .environment(\.nowPlayingLyricsPresented,
                                 player.showNowPlaying && currentContentPage == .lyrics)
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    Spacer(minLength: 0)
                    splitLyricsAnnotationButtons
                }
                .frame(height: footerHeight, alignment: .bottom)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("splitPlayerRightFooter")
            }
            .frame(width: layout.panelWidth, height: layout.contentHeight)
            .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: layout.contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    #if os(iOS)
    /// iPhone landscape: the left column only carries the artwork and song
    /// actions; the right column mirrors portrait, with the playback controls
    /// floating over the lyrics and fading out after 3s of inactivity.
    private func phoneRegularLayout(size: CGSize) -> some View {
        // Same split rules as iPad and Mac: the halves meet at the centered
        // handle, and the cover keeps equal margins on both sides.
        let metadataSpacing: CGFloat = 14
        func geometry(reserving reserved: CGFloat) -> NowPlayingSplitGeometry {
            NowPlayingSplitGeometry(size: size, reservedLeftHeight: reserved,
                                    handleWidth: NowPlayingPresentationMetrics.indicatorWidth,
                                    handleToContentSpacing: 16,
                                    preferredHorizontalInset: 20)
        }
        // Content height does not depend on the reserved height.
        let contentHeight = geometry(reserving: 0).contentHeight
        // Landscape height is scarce; size the controls by height so the
        // lyrics keep a usable band while the controls are showing.
        let metrics = ControlMetrics(scale: min(1, max(0.72, contentHeight * 0.62 / 280)))
        // The song row shares its center line with the right column's bottom
        // utility bar (device, comments, queue, lyrics), so the playlist and
        // favorite buttons sit level with them. A taller row may reach into
        // the bottom inset rather than shrink the cover.
        let rowBottomInset = max(-geometry(reserving: 0).verticalInset,
                                 (metrics.utilityHeight - iPadMetadataHeight) / 2)
        let rowHeight = iPadMetadataHeight + metadataSpacing + rowBottomInset
        let layout = geometry(reserving: rowHeight)
        let leftWidth = layout.halfWidth
        let rightWidth = layout.panelWidth
        let coverSize = max(0, min(layout.playerWidth, contentHeight - rowHeight))
        let content = HStack(spacing: 0) {
            VStack(spacing: 0) {
                artworkView(size: coverSize, swipesTracks: true)
                    .accessibilityIdentifier("landscapePlayerArtwork")
                Spacer(minLength: metadataSpacing)
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       metadataWidth: max(0, coverSize - portraitMetadataActionsWidth),
                                       metadataLineSpacing: 1,
                                       onAddToPlaylist: togglePlaylistPanel)
                    .frame(width: coverSize, height: iPadMetadataHeight)
                    .offset(y: -rowBottomInset)
            }
            .frame(width: leftWidth, height: contentHeight)

            landscapeLyricsColumn(width: rightWidth, metrics: metrics)
                .frame(width: rightWidth, height: contentHeight)
                .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
        .background {
            // All blank page space, including the margins and safe-area
            // edges, toggles the controls like blank lyric space. The
            // artwork, buttons and lyric lines keep their own taps.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePortraitControlsFromTap() }
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("landscapeNowPlaying")
        return portraitControlsAutoHide(content, showsArtwork: false)
    }

    private func landscapeLyricsColumn(width: CGFloat, metrics: ControlMetrics) -> some View {
        // portraitControlsWidth subtracts 16pt on iPhone; add it back so the
        // controls span the whole column.
        let controlsWidth = width + 16
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        return ZStack(alignment: .bottom) {
            playbackContentPanel
                .environment(\.nowPlayingLyricsPresented,
                             player.showNowPlaying && currentContentPage == .lyrics)
                .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                    isVisible: !portraitControlsCollapsed,
                    bottomOverlayHeight: metrics.totalHeight,
                    onVisibilityChange: { setPortraitControlsVisible($0) },
                    onInteraction: togglePortraitControlsFromTap
                ) : nil)
                .padding(.bottom, usesPortraitLyricsInterface ? 0 : metrics.utilityHeight)
                .environment(\.nowPlayingFlushPanelEdges, true)
                .overlay(alignment: .bottomTrailing) {
                    if (iPadPanel == .lyrics && playlistTrack == nil) || portraitPresentation.upperControlsMounted {
                        iPadLyricsAnnotationButtons
                            .offset(y: portraitControlsCollapsed ? 64 : -metrics.totalHeight)
                            .scaleEffect(portraitControlsCollapsed ? 0.82 : 1)
                            .opacity(portraitControlsCollapsed ? 0 : portraitPresentation.upperControlsOpacity)
                            .allowsHitTesting(!portraitControlsCollapsed && portraitPresentation.upperControlsInteractive && iPadPanel == .lyrics && playlistTrack == nil)
                            .accessibilityHidden(portraitControlsCollapsed || iPadPanel != .lyrics || playlistTrack != nil)
                            .animation(portraitInterfaceAnimation(duration: 0.24,
                                delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                    }
                }

            // Playlist, comments and queue panels keep only the bottom
            // bar, as in portrait — same resident tree, same clock.
            portraitPlaybackControls(width: controlsWidth, allowsArtwork: false, metrics: metrics,
                                     showsFullControls: showsFullControls)
        }
        .onAppear {
            let liveShowsFullControls = iPadPanel == .lyrics && playlistTrack == nil
            if portraitControlsPresentationTarget != liveShowsFullControls {
                syncPortraitControlsPresentation(showsFullControls: liveShowsFullControls)
            }
        }
        .onChange(of: showsFullControls) { showsFull in
            drivePortraitControlsPresentation(showsFullControls: showsFull)
        }
    }
    #endif

    private func lyricsPanelSelected(singleColumn: Bool) -> Bool {
        #if os(macOS)
        return iPadPanel == .lyrics && playlistTrack == nil
            && (!singleColumn || showLyricsOnMobile)
        #else
        return iPadPanel == .lyrics && playlistTrack == nil
        #endif
    }

    /// The three panel buttons as sibling slots of the caller's row, so
    /// AirPlay + these three divide the row into four equal columns.
    @ViewBuilder
    private func playbackPanelButtons(singleColumn: Bool = false) -> some View {
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil, iconSize: 20) {
                    Haptics.fire(.panel)
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                .frame(maxWidth: .infinity)
                iPadPanelButton("list.bullet", label: "播放队列", selected: iPadPanel == .queue && playlistTrack == nil, iconSize: 20) {
                    Haptics.fire(.panel)
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                .frame(maxWidth: .infinity)
                iPadPanelButton("quote.bubble", label: "歌词", selected: lyricsPanelSelected(singleColumn: singleColumn), iconSize: 20) {
                    Haptics.fire(.panel)
                    #if os(macOS)
                    // A second tap returns the single-column player to its large artwork.
                    showLyricsOnMobile = singleColumn ? !lyricsPanelSelected(singleColumn: true) : true
                    #else
                    showLyricsOnMobile = true
                    #endif
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
                .frame(maxWidth: .infinity)
    }

    private var splitLyricsAnnotationButtons: some View {
        HStack(spacing: Theme.Spacing.small) {
            if iPadPanel == .lyrics && playlistTrack == nil {
                lyricsAnnotationButtonContents
            }
        }
        .frame(height: 44)
        .accessibilityIdentifier("splitLyricsAnnotationControls")
    }

    private func togglePlaylistPanel() {
        playlistTrack = playlistTrack == nil ? player.currentTrack : nil
    }

    private var iPadLyricsAnnotationButtons: some View {
        VStack(spacing: Theme.Spacing.small) {
            lyricsAnnotationButtonContents
        }
    }

    @ViewBuilder
    private var lyricsAnnotationButtonContents: some View {
        if hasLyricsRomaji {
            iPadPanelButton("", label: "罗马音",
                            selected: settings.lyricsAnnotation == .romaji,
                            customIcon: Image("LyricsRomaji").renderingMode(.template)) {
                settings.lyricsAnnotation = settings.lyricsAnnotation == .romaji ? .off : .romaji
            }
            .accessibilityValue(settings.lyricsAnnotation == .romaji ? "已显示" : "已隐藏")
            .accessibilityHint("切换罗马音的显示")
            .accessibilityIdentifier("iPadLyricsRomajiButton")
        }
        if hasLyricsTranslation {
            iPadPanelButton("translate", label: "歌词翻译",
                            selected: settings.showLyricsTranslation,
                            customIcon: Image("LyricsLanguages").renderingMode(.template)) {
                settings.showLyricsTranslation.toggle()
            }
            .accessibilityValue(settings.showLyricsTranslation ? "已显示" : "已隐藏")
            .accessibilityHint("切换歌词翻译的显示")
            .accessibilityIdentifier("iPadLyricsTranslationButton")
        }
        if hasTraditionalLyrics {
            iPadPanelButton("textformat", label: "歌词转简体",
                            selected: settings.lyricsToSimplified) {
                settings.lyricsToSimplified.toggle()
            }
            .accessibilityValue(settings.lyricsToSimplified ? "已开启" : "已关闭")
            .accessibilityHint("切换歌词繁体转简体的显示")
            .accessibilityIdentifier("iPadLyricsSimplifiedButton")
        }
    }

    private var hasLyricsRomaji: Bool {
        player.lyrics?.hasRomaji == true
    }

    private var hasLyricsTranslation: Bool {
        player.lyrics?.hasTranslation == true
    }

    /// Like the translation button, the simplified-conversion button only
    /// appears when it would change something: the current lyrics carry
    /// traditional text. Shown regardless of the setting's value, so it
    /// can always be switched back on from the lyrics page.
    private var hasTraditionalLyrics: Bool {
        LyricSimplifiedDisplay.hasTraditionalText(player.lyrics)
    }

    private func iPadPanelButton(_ icon: String, label: String, selected: Bool,
                                 customIcon: Image? = nil,
                                 iconSize: CGFloat = 16,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let customIcon {
                    customIcon.resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 16)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: iconSize, weight: .medium))
                }
            }
                .foregroundStyle(.white.opacity(selected ? 1 : 0.65))
                .frame(width: 44, height: 44)
                .background {
                    Circle()
                        .fill(.white.opacity(selected ? 0.16 : 0))
                        .padding(3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func playbackControlColumn(plan: NowPlayingSplitColumnPlan, columnWidth: CGFloat,
                                       onAddToPlaylist: (() -> Void)? = nil) -> some View {
        let controlsWidth = plan.controlsWidth
        let trackHeight = 7 * min(1.1, plan.scale)
        return VStack(spacing: 0) {
            Color.clear.frame(height: plan.topPadding)
            artworkView(size: plan.coverSize, swipesTracks: true)
                .accessibilityIdentifier("splitPlayerArtwork")
                .padding(.bottom, plan.artworkGap)
            VStack(spacing: 0) {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       metadataScale: plan.scale * iPadMetadataHeight
                                           / NowPlayingSplitColumnPlan.baseMetadataHeight,
                                       onAddToPlaylist: onAddToPlaylist)
                    .frame(height: plan.metadataHeight)
                    .padding(.bottom, plan.metadataGap)
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: plan.progressHeight,
                                   trackHeight: trackHeight)
                    .padding(.bottom, plan.progressGap)
                PlayerTransportControls(width: controlsWidth, height: plan.transportHeight,
                                        maxGlyphScale: plan.scale)
                if plan.showsVolume {
                    volumeControl(rowHeight: plan.volumeHeight, trackHeight: trackHeight)
                        .padding(.top, plan.transportGap)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: controlsWidth)
            Spacer(minLength: NowPlayingSplitColumnPlan.minimumFooterGap)
            HStack(spacing: 0) {
                CurrentPlaybackDeviceButton(showsName: false, iconSize: 21,
                                            symbolOverride: "airplayaudio")
                    .frame(maxWidth: .infinity)
                playbackPanelButtons()
            }
            .frame(width: controlsWidth, height: 48)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("splitPlayerLeftFooter")
        }
        .frame(width: columnWidth)
    }

    private func volumeControl(rowHeight: CGFloat,
                               trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Image(systemName: "speaker.fill").font(.system(size: 13))
                .foregroundStyle(.white.opacity(volumeDragging ? 1 : 0.6))
                .scaleEffect(volumeDragging ? NowPlayingSliderStyle.labelScale : 1)
                .animation(volumeDragging ? NowPlayingSliderStyle.pressAnimation : NowPlayingSliderStyle.labelSpring, value: volumeDragging)
            #if os(iOS) && !targetEnvironment(simulator)
            IOSSystemVolumeSlider(trackHeight: trackHeight, showsLevelIcon: true, isDragging: $volumeDragging).frame(height: rowHeight)
            #else
            // The simulator has no system volume route (MPVolumeView shows
            // "No Volume Available"), so drive the in-app gain there instead.
            PlayerSlider(fraction: Double(player.volume), trackHeight: trackHeight,
                         expandsOnDrag: true,
                         onChanged: { value in
                             // 5% snap with hysteresis: enter within 1.2%,
                             // stay snapped until 2.0% away (no edge jitter).
                             let nearest = Int((value * 20).rounded())
                             if let held = volumeSnappedStep,
                                abs(value - Double(held) / 20) > 0.02 {
                                 volumeSnappedStep = nil
                             }
                             if volumeSnappedStep == nil,
                                abs(value - Double(nearest) / 20) <= 0.012 {
                                 volumeSnappedStep = nearest
                                 if volumeTickBucket != nil { Haptics.fire(.selectionTick) }
                             }
                             let snapped = volumeSnappedStep.map { Double($0) / 20 } ?? value
                             if volumeTickBucket == nil {
                                 volumeTickBucket = nearest
                                 Haptics.prepare()
                                 Haptics.fire(.scrubStart)
                             } else {
                                 volumeTickBucket = nearest
                             }
                             player.volume = Float(snapped)
                         },
                         onEnded: { value in
                             let snapped = volumeSnappedStep.map { Double($0) / 20 } ?? value
                             player.volume = Float(snapped)
                             volumeTickBucket = nil
                             volumeSnappedStep = nil
                             Haptics.fire(.scrubEnd)
                         },
                         onCancelled: { volumeTickBucket = nil; volumeSnappedStep = nil })
                .frame(height: rowHeight)
            PlayerVolumeIcon(volume: Double(player.volume))
            #endif
        }
        .foregroundStyle(.white.opacity(0.6))
        .frame(height: rowHeight)
        .onDisappear { volumeDragging = false; volumeTickBucket = nil; volumeSnappedStep = nil }
    }

    private func desktopRegularLayout(size: CGSize) -> some View {
        iPadRegularLayout(size: size)
    }

    private func compactLayout(size: CGSize) -> some View {
        let width = max(0, min(size.width - 64, 420))
        let artworkDim = max(0, min(width, size.height - 420))
        let metrics = ControlMetrics(width: width)
        let showsContentPanel = showLyricsOnMobile || playlistTrack != nil || iPadPanel != .lyrics
        return VStack(spacing: Theme.Spacing.small) {
            if showsContentPanel {
                singleColumnTrackHeader(width: width)
                playbackContentPanel
                    .environment(\.nowPlayingLyricsPresented,
                                 player.showNowPlaying && currentContentPage == .lyrics)
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .environment(\.nowPlayingHeaderSpacing, Theme.Spacing.small)
                    .frame(maxHeight: .infinity)
            } else {
                artworkView(size: artworkDim)
                    .frame(maxHeight: .infinity)
            }
            if !showsContentPanel {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, usesPortraitHeaderSizing: true,
                                       movesMoreToDeviceRow: true, showsMoreBesideFavorite: true,
                                       onAddToPlaylist: togglePlaylistPanel)
            }
            NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                               trackHeight: metrics.trackHeight)
                .frame(width: width)
            PlayerTransportControls(width: width)
            volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
            HStack(spacing: 0) {
                CurrentPlaybackDeviceButton(showsName: false, iconSize: 21,
                                            symbolOverride: "airplayaudio")
                    .frame(maxWidth: .infinity)
                playbackPanelButtons(singleColumn: true)
            }
            .frame(height: 48)
        }
        .frame(width: width)
        .padding(.top, 34)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Views

    private func artworkView(size: CGFloat, cornerRadius: CGFloat? = nil,
                             swipesTracks: Bool = false) -> some View {
        Group {
            #if os(iOS)
            if swipesTracks, player.currentTrack != nil {
                swipeableArtwork(size: size, cornerRadius: cornerRadius)
            } else {
                tappableArtwork(size: size, cornerRadius: cornerRadius)
            }
            #else
            tappableArtwork(size: size, cornerRadius: cornerRadius)
            #endif
        }
    }

    #if os(iOS)
    /// Landscape artwork: swipe left/right to skip, tap to minimize now playing.
    private func swipeableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        let canGoPrevious = PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count, currentIndex: player.currentIndex,
            isFM: player.isFMMode, repeatMode: player.repeatMode) != nil
        return NowPlayingArtworkSwipe(
            cardWidth: size,
            canGoPrevious: canGoPrevious,
            onOpen: { close() },
            onPrevious: { player.previous() },
            onNext: { player.next() }
        ) {
            artworkSurface(size: size, cornerRadius: cornerRadius)
        }
        .accessibilityLabel("收起正在播放")
        .accessibilityHint("左右滑动切换上一首或下一首")
    }
    #endif

    @ViewBuilder
    private func tappableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        Button {
            close()
        } label: {
            artworkSurface(size: size, cornerRadius: cornerRadius)
        }
        .buttonStyle(.plain)
        .noFocusRing()
        .accessibilityLabel("收起正在播放")
    }

    private func artworkSurface(size: CGFloat, cornerRadius: CGFloat? = nil) -> some View {
        Rectangle()
            .fill(.white.opacity(0.06))
            .overlay {
                Image(systemName: "music.note")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.white.opacity(0.3))
            }
            .overlay {
                if let artworkImage {
                    Image(platformImage: artworkImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size, height: size)
                        .clipped()
                        .transition(.opacity)
                }
            }
            .modifier(PlayerArtworkFrame(size: size, style: .detail, cornerRadius: cornerRadius))
        .shadow(color: .black.opacity(0.45), radius: 36, y: 18)
        .animation(.easeIn(duration: 0.25), value: artworkImage != nil)
        .scaleEffect(player.isPlaying ? 1 : 0.95)
        // beta3 two-stage cover bounce: easeOut 0.17 shrinking on pause,
        // spring(0.42, 0.76) growing back on play (was bouncy damping 0.6).
        .animation(player.isPlaying
                   ? .spring(response: 0.42, dampingFraction: 0.76)
                   : .easeOut(duration: 0.17),
                   value: player.isPlaying)
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            AppleMusicLyricsColumn(lyrics: lyrics)
                .id(player.currentTrack?.id)
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics != nil {
            Text("暂无歌词")
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: Theme.Spacing.control) {
                #if os(iOS)
                if player.lyricsLoadFailed {
                    Text("歌词加载失败")
                        .foregroundStyle(.white.opacity(0.6))
                    Button("重新加载") {
                        Task { await player.reloadCurrentLyrics() }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                } else {
                    ProgressView().controlSize(.small).tint(.white)
                }
                #else
                ProgressView().controlSize(.small).tint(.white)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }


}


/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var alignment: NSTextAlignment = .left
    var inactiveOpacity: Double = 0.45

    var body: some View {
        let words = line.words ?? []
        let wordTimed = verbatim && !words.isEmpty
        let karaoke = isActive && wordTimed
        // The same static Core Text typesetting owns row geometry in both
        // modes: SwiftUI's Text may wrap elsewhere, so the line would rewrap
        // when it activates. The resting ink also keeps one color; brightening
        // it while it fades out would flash the unsung words.
        LyricText(
            line: line, size: size, weight: weight,
            color: .white.opacity(isActive && !wordTimed ? 1 : (verbatim ? min(inactiveOpacity, 0.25) : inactiveOpacity)),
            alignment: alignment,
            coreTextLayout: wordTimed
        )
        .opacity(karaoke ? 0 : 1)
        .overlay(alignment: alignment == .right ? .topTrailing : .topLeading) {
            if karaoke {
                ActiveKaraokeLyricText(line: line, words: words, size: size, weight: weight, alignment: alignment)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityRepresentation { Text(line.text.isEmpty ? "♪" : line.text) }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim.
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let syllables = words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        }
        let timing = TimedLyricTextBuilder.attributes(from: syllables)
        let alphas = timing.map {
            let progress = LyricHighlightRevealProgress.progress(
                playbackTime: time, timing: $0, detectionMode: .character,
                durationThreshold: 0.95)
            return 0.28 + 0.72 * progress
        }
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return alphas }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(alphas.dropFirst(leading).prefix(line.text.count))
    }
}

private struct ActiveKaraokeLyricText: View {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var alignment: NSTextAlignment = .left
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @State private var blurGateSuppressed = LyricBlurGate.shared.suppressed
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.nowPlayingLyricsPresented) private var lyricsPresented

    private var allowsAnimation: Bool {
        #if os(iOS)
        // KaraokeLineView suspends on didEnterBackground and resumes on
        // didBecomeActive itself. On iPadOS 16 the scenePhase environment
        // inside the equatable lyric row stays `.background` after returning,
        // which froze the active line's wipe.
        return true
        #else
        // A visible Mac window keeps singing when another app takes focus.
        return scenePhase != .background
        #endif
    }

    var body: some View {
        // Native display-link drawing on iOS too: SwiftUI never receives a
        // playback tick or re-lays out LazyVStack during a karaoke wipe.
        KaraokeLyricLine(
            line: line, words: words, size: size, weight: weight,
            alignment: alignment,
            revision: cursor.seekRevision,
            playing: lyricsPresented && player.isPlaying && windowVisibility.isVisible && allowsAnimation && !blurGateSuppressed
        )
        .padding(-24) // Native drawing reserves room for glow and lifted ascenders.
        .onReceive(LyricBlurGate.shared.$suppressed.removeDuplicates()) { suppressed in
            blurGateSuppressed = suppressed
        }
    }
}

// MARK: - Track info row

private struct NowPlayingTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.playlistPanelSelected) private var playlistPanelSelected
    @ScaledMetric(relativeTo: .title3) private var portraitSubtitleFontSize: CGFloat = 17
    @State private var showAddToPlaylist = false
    let onOpenDestination: (Destination) -> Void
    var metadataOnly = false
    var actionsOnly = false
    var largeMetadata = false
    var usesPortraitHeaderSizing = false
    var usesQueueRowSizing = false
    var movesMoreToDeviceRow = false
    var showsMoreBesideFavorite = false
    var metadataWidth: CGFloat? = nil
    /// Split player: metadata text follows the cover scale (Dynamic Type included).
    var metadataScale: CGFloat? = nil
    var metadataLineSpacing: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil

    private var titleFont: Font {
        if usesQueueRowSizing { return Theme.Typography.body.weight(.medium) }
        if let metadataScale { return .system(size: 17 * metadataScale, weight: .semibold) }
        return usesPortraitHeaderSizing ? .title3.weight(.semibold) : (largeMetadata ? Theme.Typography.cardTitle : Theme.Typography.trackTitle)
    }

    private var subtitleFont: Font {
        if usesQueueRowSizing { return Theme.Typography.secondary }
        if let metadataScale { return .system(size: 15 * metadataScale) }
        return usesPortraitHeaderSizing ? .system(size: portraitSubtitleFontSize) : Theme.Typography.secondary
    }

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        NowPlayingTrackMoreMenu(track: track, circleBackgroundDiameter: 34, onOpenDestination: onOpenDestination)
                            .equatable()
                    }
                }
            } else {
                HStack(spacing: Theme.Spacing.small) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(width: metadataWidth, alignment: .leading)
                        .clipped()
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        HStack(spacing: 2) {
                            favoriteButton(for: track)
                            if !movesMoreToDeviceRow || showsMoreBesideFavorite {
                                NowPlayingTrackMoreMenu(track: track, circleBackgroundDiameter: 34, onOpenDestination: onOpenDestination)
                                    .equatable()
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        let trackID = player.currentTrack?.id ?? 0
        let trackName = player.currentTrack?.name ?? ""
        let artistNames = player.currentTrack?.artistNames ?? ""
        return Group {
            if let availableWidth = metadataWidth, availableWidth > 0 {
                SyncedMarqueePair(
                    resetKey: "\(trackID)-\(trackName)-\(artistNames)-\(usesQueueRowSizing)",
                    spacing: metadataLineSpacing ?? (usesQueueRowSizing ? Theme.Spacing.tight : 1),
                    alignment: alignment,
                    showsSecondary: player.currentTrack != nil
                ) {
                    Text(trackName)
                        .font(titleFont)
                        .foregroundStyle(.white.opacity(usesQueueRowSizing ? 0.95 : 1))
                        .lineLimit(1)
                } secondary: {
                    if let track = player.currentTrack {
                        NowPlayingTrackDestinationLinks(
                            track: track,
                            font: subtitleFont,
                            color: .white.opacity(usesQueueRowSizing ? 0.55 : 0.62),
                            onOpenDestination: onOpenDestination
                        )
                    }
                }
                .frame(width: availableWidth, alignment: Alignment(horizontal: alignment, vertical: .center))
            } else {
                VStack(alignment: alignment, spacing: metadataLineSpacing ?? (usesPortraitHeaderSizing ? 1 : Theme.Spacing.tight)) {
                    HStack(spacing: 6) {
                        Text(trackName)
                            .font(titleFont)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if let track = player.currentTrack {
                        NowPlayingTrackDestinationLinks(
                            track: track,
                            font: subtitleFont,
                            color: .white.opacity(0.62),
                            onOpenDestination: onOpenDestination
                        )
                    }
                }
            }
        }
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    /// 「收藏」 replaces the separate heart and add-to-playlist buttons; it
    /// opens every playlist of the user's, 「我喜欢」 included.
    private func favoriteButton(for track: Track) -> some View {
        PlayerFavoriteButton(
            track: track, size: 16, weight: .semibold, side: 44, tint: .white,
            isSelected: playlistPanelSelected || showAddToPlaylist,
            circleBackgroundDiameter: 34,
            onOpen: { if let onAddToPlaylist { onAddToPlaylist() } else { showAddToPlaylist = true } }
        )
        .accessibilityIdentifier("iPadAddToPlaylistButton")
    }
}

struct NowPlayingTrackMoreMenu: View, Equatable {
    // Do NOT observe `PlayerService` via `@EnvironmentObject` here: playback and
    // lyric ticks would invalidate this view while the iOS `UIMenu` is open,
    // causing UIKit to rebuild the menu, jump back to the top, and drop taps on
    // items like "下载…".
    private var player: PlayerService { .shared }
    let track: Track
    var tint: Color = .white
    var accessibilityID = "immersiveMoreMenu"
    var showsLyricsAdjustment = true
    var showsPlaybackControls = false
    var showsPlaybackPanels = false
    var usesPortraitStyle = true
    var compactButtonSize: CGFloat? = nil
    var circleBackgroundDiameter: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    var onOpenDestination: ((Destination) -> Void)? = nil

    #if os(macOS)
    @EnvironmentObject private var settings: SettingsManager
    @State private var showsMorePopover = false
    #endif

    static func == (lhs: NowPlayingTrackMoreMenu, rhs: NowPlayingTrackMoreMenu) -> Bool {
        lhs.track.id == rhs.track.id
            && lhs.track.name == rhs.track.name
            && lhs.track.provider == rhs.track.provider
            && lhs.track.album.id == rhs.track.album.id
            && lhs.tint == rhs.tint
            && lhs.accessibilityID == rhs.accessibilityID
            && lhs.showsLyricsAdjustment == rhs.showsLyricsAdjustment
            && lhs.showsPlaybackControls == rhs.showsPlaybackControls
            && lhs.showsPlaybackPanels == rhs.showsPlaybackPanels
            && lhs.usesPortraitStyle == rhs.usesPortraitStyle
            && lhs.compactButtonSize == rhs.compactButtonSize
            && lhs.circleBackgroundDiameter == rhs.circleBackgroundDiameter
    }

    var body: some View {
        menu
    }

    @ViewBuilder
    private var menu: some View {
        #if os(macOS)
        Button { showsMorePopover.toggle() } label: {
            moreButtonLabel
        }
        .buttonStyle(.pressable)
        .popover(isPresented: $showsMorePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                if showsPlaybackPanels {
                    Button {
                        player.activePanel = player.activePanel == .lyrics ? nil : .lyrics
                        showsMorePopover = false
                    } label: { Label("歌词", systemImage: "quote.bubble") }
                    Button {
                        settings.showDesktopLyrics.toggle()
                        showsMorePopover = false
                    } label: { Label("桌面歌词", systemImage: "inset.filled.bottomthird.square") }
                    Button {
                        player.activePanel = player.activePanel == .queue ? nil : .queue
                        showsMorePopover = false
                    } label: { Label("播放列表", systemImage: "list.bullet") }
                    .disabled(player.isFMMode)
                    Divider()
                }
                menuContents
            }
            .padding(12)
            .frame(width: 286)
            .buttonStyle(LyricsMoreMenuRowStyle())
            // Submenus reuse the row button style so they match the other rows.
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #else
        Menu {
            menuContents
        } label: {
            moreButtonLabel
        }
        .menuOrder(.fixed)
        .tint(.white)
        .preferredColorScheme(.dark)
        .buttonStyle(.pressable)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #endif
    }

    private var moreButtonLabel: some View {
        let side = circleBackgroundDiameter != nil ? 44 : (compactButtonSize ?? (usesPortraitStyle ? 40 : 44))
        return Image(systemName: "ellipsis")
            .font(circleBackgroundDiameter != nil
                  ? .system(size: 16, weight: .semibold)
                  : (compactButtonSize != nil
                     ? .system(size: 16.5, weight: .semibold)
                     : (usesPortraitStyle ? .title3.weight(.semibold) : .system(size: 22, weight: .medium))))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .background {
                if let diameter = circleBackgroundDiameter {
                    Circle()
                        .fill(.white.opacity(0.16))
                        .frame(width: diameter, height: diameter)
                }
            }
            .contentShape(Circle())
    }

    @ViewBuilder
    private var menuContents: some View {
        if usesPortraitStyle {
            portraitMenuContents
        } else {
            standardMenuContents
        }
    }

    @ViewBuilder
    private var portraitMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            lyricsTimingControls
        }
        #if os(iOS)
        Divider()
        SleepTimerMenu(player: player)
        #endif
        Divider()
        TrackDownloadActions(track: track, showsIcons: true, onOpenDestination: onOpenDestination)
        Divider()
        if track.album.id != 0 {
            let album = track.album
            Button { onOpenDestination?(.album(album.id)) } label: {
                Label("查看专辑", systemImage: "music.note.list")
            }
        }
        let validArtists = track.artists.filter { $0.id != 0 }
        if validArtists.count == 1, let artist = validArtists.first {
            Button { onOpenDestination?(.artist(artist.id)) } label: {
                Label("查看歌手", systemImage: "music.mic")
            }
        } else if !validArtists.isEmpty {
            Menu {
                ForEach(validArtists) { artist in
                    Button {
                        onOpenDestination?(.artist(artist.id))
                    } label: {
                        #if os(iOS)
                        Label(artist.name, systemImage: "music.mic")
                        #else
                        Text(artist.name)
                        #endif
                    }
                }
            } label: { Label("查看歌手", systemImage: "music.mic") }
        }
    }

    @ViewBuilder
    private var standardMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        if let onAddToPlaylist {
            Button {
                #if os(macOS)
                showsMorePopover = false
                #endif
                onAddToPlaylist()
            } label: {
                Label("添加到歌单", systemImage: "text.badge.plus")
            }
        }
        TrackDownloadActions(track: track, showsIcons: true, onOpenDestination: onOpenDestination)
        Divider()
        #if os(macOS)
        Button {
            Platform.copyToPasteboard(string: track.musicShareURL?.absoluteString ?? "")
            ToastCenter.shared.show(String(localized: "链接已复制"))
            showsMorePopover = false
        } label: {
            Label("复制链接", systemImage: "link")
        }

        Divider()
        #endif
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            Divider()
            lyricsTimingControls
        }
        #if os(iOS)
        if !showsLyricsAdjustment {
            Divider()
        }
        SleepTimerMenu(player: player)
        #endif
    }

    @ViewBuilder
    private var playbackControls: some View {
        if player.isFMMode {
            Button { player.fmTrash() } label: {
                Label("不喜欢，换一首", systemImage: "trash")
            }
        } else {
            #if os(macOS)
            Button { player.cycleQueueOrder() } label: {
                Label(player.queueOrder.controlHelp, systemImage: player.queueOrder.symbolName)
            }
            #else
            Toggle(isOn: Binding(get: { player.shuffleEnabled }, set: { _ in player.toggleShuffle() })) {
                Label("随机播放", systemImage: "shuffle")
            }
            #endif
            Button { player.cycleRepeatMode() } label: {
                Label(player.repeatMode == .one ? "单曲循环" : (player.repeatMode == .off ? "循环关闭" : "列表循环"),
                      systemImage: player.repeatMode == .one ? "repeat.1" : "repeat")
            }
        }
        #if os(iOS)
        Button {
            Haptics.fire(.panel)
            player.activePanel = player.activePanel == .queue ? nil : .queue
        } label: {
            Label("播放列表", systemImage: "list.bullet")
        }
        .disabled(player.isFMMode)
        #endif
    }

    @ViewBuilder
    private var lyricsTimingControls: some View {
        #if os(iOS)
        lyricsTimingButtons.menuActionDismissBehavior(.disabled)
        #else
        VStack(alignment: .leading, spacing: 10) {
            Text("歌词时间调节")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                timingButton("-0.2s", symbol: "arrow.left") {
                    player.adjustLyricsTiming(by: -2)
                }
                timingButton("还原", symbol: "arrow.counterclockwise") {
                    player.setLyricsTiming(steps: 0)
                }
                timingButton("+0.2s", symbol: "arrow.right") {
                    player.adjustLyricsTiming(by: 2)
                }
            }
        }
        .padding(.vertical, 4)
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
        #endif
    }

    #if os(macOS)
    private func timingButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .medium))
                    .frame(height: 25)
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(title)
    }
    #endif

    #if os(iOS)
    private var lyricsTimingButtons: some View {
        ControlGroup {
            Button {
                player.adjustLyricsTiming(by: -2)
            } label: {
                lyricsTimingLabel("-0.2s", image: "LyricsTimingEarlier")
            }
            .accessibilityLabel("歌词快了，延后零点二秒")

            Button {
                player.setLyricsTiming(steps: 0)
            } label: {
                lyricsTimingLabel("还原", image: "LyricsTimingReset")
            }
            .accessibilityLabel("还原歌词时间")

            Button {
                player.adjustLyricsTiming(by: 2)
            } label: {
                lyricsTimingLabel("+0.2s", image: "LyricsTimingLater")
            }
            .accessibilityLabel("歌词慢了，提前零点二秒")
        }
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
    }

    private func lyricsTimingLabel(_ title: String, image: String) -> some View {
        Label {
            Text(title)
                .font(.system(size: 12))
        } icon: {
            Image(image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .foregroundStyle(.white)
        }
    }
    #endif

}


#if os(macOS)
struct LyricsMoreMenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(configuration.isPressed ? Color.primary.opacity(0.1) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
    }
}
#endif

// MARK: - Scrubber (white-on-dark variant)

/// What the scrubber's refresh task depends on; a change restarts it.
private struct ScrubberTick: Equatable {
    var interval: TimeInterval
    var running: Bool
}

struct NowPlayingScrubber: View {
    var showsRemainingTime = false
    var rowHeight: CGFloat = 44
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    var tint: Color = .white
    var showsQualityControl = true
    var alignsWithTrackSummary = false
    var onQualityPopoverChanged: ((Bool) -> Void)? = nil
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var clock = PlayerService.shared.clock
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @State private var blurGateSuppressed = LyricBlurGate.shared.suppressed
    @Environment(\.scenePhase) private var scenePhase

    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var dragDuration: TimeInterval = 0
    @State private var dragTrackID: Int?
    @State private var cancelledDuringGesture = false
    @State private var tick: UInt = 0
    /// Last 10-second bucket felt while scrubbing, for the tick haptic.
    @State private var scrubTickBucket: Int?

    private var updatesContinuously: Bool {
        player.isPlaying && !player.isBuffering && !isDragging && !blurGateSuppressed
            && windowVisibility.isVisible && scenePhase != .background
    }

    var body: some View {
        // Read the engine clock without publishing per-frame playback updates
        // to the rest of the player; see `refreshInterval(width:)` for the rate.
        // No TimelineView: on macOS a running one, whatever its schedule, kept
        // the hosting view re-laying out the whole window on every display
        // frame for as long as music played. A sleeping task bumps `tick`, and
        // reading it here re-runs this body, which samples the live clock.
        let _ = tick
        GeometryReader { geo in
            let interval = refreshInterval(width: geo.size.width)
            let duration = isDragging ? dragDuration : player.duration
            let position = isDragging ? dragProgress : player.livePlaybackTime
            let elapsed = position.isFinite ? max(position, 0) : clock.progress
            let fraction = duration.isFinite && duration > 0 ? min(elapsed / duration, 1) : 0
            scrubber(fraction: fraction, elapsed: elapsed, size: geo.size)
                #if os(iOS)
                // The row keeps its full hit area, so touches beside the
                // slider do not fall through to the page behind it.
                .contentShape(Rectangle())
                #endif
                .task(id: ScrubberTick(interval: interval, running: updatesContinuously)) {
                    guard updatesContinuously else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(interval))
                        guard !Task.isCancelled else { return }
                        self.tick &+= 1
                    }
                }
        }
        .frame(height: rowHeight)
        // Keep quality controls outside the seek gesture's subtree.
        .overlay(alignment: .bottom) {
            if showsQualityControl {
                NowPlayingQualityControl(
                    onPopoverPresentationChanged: onQualityPopoverChanged
                )
                    .frame(width: NowPlayingQualityControl.slotSize.width,
                           height: NowPlayingQualityControl.slotSize.height)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingProgress")
        .onReceive(LyricBlurGate.shared.$suppressed.removeDuplicates()) { suppressed in
            blurGateSuppressed = suppressed
        }
        .onChange(of: player.currentTrack?.id) { _ in
            if isDragging {
                cancelledDuringGesture = true
                cancelScrubbing()
            }
        }
        .onDisappear { cancelScrubbing(); cancelledDuringGesture = false }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                if isDragging { cancelledDuringGesture = true }
                cancelScrubbing()
            }
        }
    }

    private var streamingCacheProgress: Double? {
        guard player.localAudioPlaybackKind == nil,
              let progress = player.currentTrackCacheProgress,
              progress > 0, progress < 1 else {
            return nil
        }
        return progress
    }

    private func scrubber(fraction: Double, elapsed: TimeInterval, size: CGSize) -> some View {
        // While dragging, labels follow the duration captured at drag
        // start, not the player's live value.
        let duration = isDragging ? dragDuration : player.duration
        return VStack(spacing: 5) {
            PlayerSlider(fraction: fraction, bufferedFraction: streamingCacheProgress,
                         fillColor: tint,
                         bufferedColor: tint.opacity(0.32),
                         trackColor: tint.opacity(NowPlayingSliderStyle.trackOpacity),
                         trackHeight: trackHeight, expandsOnDrag: true,
                         onChanged: { value in
                guard !cancelledDuringGesture else { return }
                if !isDragging {
                    guard player.duration.isFinite, player.duration > 0 else { return }
                    dragDuration = player.duration
                    dragTrackID = player.currentTrack?.id
                    isDragging = true
                    player.isScrubbing = true
                    scrubTickBucket = Int((value * dragDuration) / 10)
                    Haptics.prepare()
                    Haptics.fire(.scrubStart)
                }
                guard dragTrackID == player.currentTrack?.id else {
                    cancelledDuringGesture = true
                    cancelScrubbing()
                    return
                }
                dragProgress = value * dragDuration
                let bucket = Int(dragProgress / 10)
                if let last = scrubTickBucket, bucket != last {
                    scrubTickBucket = bucket
                    Haptics.fire(.selectionTick)
                }
            }, onEnded: { value in
                if isDragging, dragTrackID == player.currentTrack?.id {
                    Haptics.fire(.scrubEnd)
                    player.seek(to: value * dragDuration)
                }
                cancelScrubbing()
                cancelledDuringGesture = false
            }, onCancelled: {
                cancelScrubbing()
                cancelledDuringGesture = false
            })
            .frame(height: 24)
            // The dock title is centered 9.5pt above the summary's midpoint.
            .offset(y: alignsWithTrackSummary ? -(16 + 3) / 2 : 0)

            if !alignsWithTrackSummary {
                timeLabels(elapsed: elapsed, duration: duration)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            if alignsWithTrackSummary {
                // Match the dock's 18pt title + 3pt gap above its 16pt artist line.
                timeLabels(elapsed: elapsed, duration: duration).offset(y: (18 + 3) / 2)
            }
        }
    }

    /// Steps the fill about half a point (a pixel on Retina) at a time: a
    /// four-minute song on a 400 pt bar moves under 2 pt a second, so a fixed
    /// 30 Hz spent most ticks re-rendering and re-laying out the window for no
    /// visible change. Never slower than the time labels need, never faster
    /// than 30 Hz.
    private func refreshInterval(width: CGFloat) -> TimeInterval {
        let duration = player.duration
        guard duration.isFinite, duration > 0, width > 0 else { return 1.0 / 30 }
        return min(max(duration / Double(width) * 0.5, 1.0 / 30), 0.25)
    }

    private func timeLabels(elapsed: TimeInterval, duration: TimeInterval) -> some View {
        HStack {
            Text(Formatters.duration(elapsed))
                .accessibilityIdentifier("nowPlayingElapsedTime")
                .scaleEffect(isDragging ? NowPlayingSliderStyle.labelScale : 1, anchor: .leading)
            Spacer()
            Group {
                if showsRemainingTime {
                    Text("−" + Formatters.duration(max(0, duration - elapsed)))
                        .accessibilityIdentifier("nowPlayingRemainingTime")
                } else {
                    Text(Formatters.duration(duration))
                }
            }
            .scaleEffect(isDragging ? NowPlayingSliderStyle.labelScale : 1, anchor: .trailing)
        }
        .font(Theme.Typography.caption.monospacedDigit())
        .foregroundStyle(tint.opacity(isDragging ? 1 : 0.55))
        .animation(isDragging ? NowPlayingSliderStyle.pressAnimation : NowPlayingSliderStyle.labelSpring, value: isDragging)
    }

    private func cancelScrubbing() {
        guard isDragging else { return }
        isDragging = false
        scrubTickBucket = nil
        dragTrackID = nil
        dragDuration = 0
        player.isScrubbing = false
    }


}

// MARK: - Mini lyrics (compact now-playing)


/// Shared by the iPad/iPhone detail controls and the desktop detail menu.
private struct LyricsSourceMenu: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var plugins = PluginManager.shared

    private var selectedSourceTitle: String {
        let mode = LyricsSource.saved(for: player.currentTrack?.id ?? 0)
        if mode == .automatic && player.lyricsSourceLoading { return "自动优选中…" }
        guard let source = player.resolvedLyricsSource else { return "" }
        let wordTimed = player.lyrics?.lines.contains { ($0.words?.count ?? 0) > 1 } == true
        let format = player.lyrics?.isInstrumental == true ? "纯音乐" : (wordTimed ? "逐字歌词" : "逐行歌词")
        return "当前：\(source.title) · \(format)"
    }

    private var sources: [LyricsSource] {
        _ = plugins.lyricProviders
        return LyricsSource.menuSources(including: [player.lyricsSource, player.resolvedLyricsSource].compactMap { $0 })
    }

    var body: some View {
        Menu {
            ForEach(sources) { source in
                Button {
                    Task { await player.selectLyricsSource(source) }
                } label: {
                    if source == player.lyricsSource {
                        Label(source.title, systemImage: "checkmark")
                    } else {
                        Text(source.title)
                    }
                }
                .disabled(player.lyricsSourcesWithoutLyrics.contains(source))
            }
            if !selectedSourceTitle.isEmpty {
                Divider()
                Text(selectedSourceTitle)
            }
        } label: {
            Label("歌词来源", systemImage: "quote.bubble")
        }
        .disabled(player.currentTrack == nil)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}

enum NowPlayingContentPage: Equatable {
    case lyrics, queue, comments
    case playlist(Track)
}

private struct PlaylistPanelSelectedKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var playlistPanelSelected: Bool {
        get { self[PlaylistPanelSelectedKey.self] }
        set { self[PlaylistPanelSelectedKey.self] = newValue }
    }
}

#if os(macOS)
/// The player's top handle: click to close, or drag down to pull the player
/// away and release past the threshold to close it.
private struct DesktopPlayerHandle: View {
    let close: () -> Void
    @Environment(\.desktopNowPlayingDrag) private var drag
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        Capsule().fill(.white.opacity(isDragging || isHovering ? 0.6 : 0.38))
            .frame(width: 44, height: NowPlayingSplitGeometry.handleHeight)
            .frame(width: 120, height: 24, alignment: .top)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: isDragging || isHovering)
            .onHover { isHovering = $0 }
            .gesture(
                // Global space: the surface moves under the pointer while dragging.
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let moved = abs(value.translation.height) > 3 || abs(value.translation.width) > 3
                        guard isDragging || moved else { return }
                        isDragging = true
                        drag?.changed(value.translation.height)
                    }
                    .onEnded { value in
                        guard isDragging else {
                            close()
                            return
                        }
                        isDragging = false
                        let shouldClose = drag?.ended(value.translation.height,
                                                      value.predictedEndTranslation.height) ?? false
                        if shouldClose { close() }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("收起播放页")
            .accessibilityHint("向下拖动或点按以收起")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
    }
}
#endif

#if DEBUG
#Preview("正在播放") {
    let player = PlayerService.shared
    let _ = player.configurePreviewIfNeeded()
    #if os(macOS)
    NowPlayingView(onOpenDestination: { _ in }, backgroundColorScheme: .dark)
        .environmentObject(player)
        .environmentObject(AccountStore.shared)
        .environmentObject(SettingsManager.shared)
        .environmentObject(ToastCenter.shared)
        .environmentObject(NowPlayingArtworkStore())
        .tint(Theme.accent)
        .frame(width: 1000, height: 680)
    #else
    NowPlayingView(onOpenDestination: { _ in }, backgroundColorScheme: .dark)
        .environmentObject(player)
        .environmentObject(AccountStore.shared)
        .environmentObject(SettingsManager.shared)
        .environmentObject(ToastCenter.shared)
        .environmentObject(NowPlayingArtworkStore())
        .tint(Theme.accent)
    #endif
}
#endif


/// Current lyric line for the artwork page. Observes the cursor
/// directly so line flips re-render only this row.
private struct NowPlayingLyricLine: View {
    @ObservedObject var cursor: LyricsCursor
    let player: PlayerService

    var body: some View {
        Text(player.currentLyricLineText ?? " ")
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .animation(.easeInOut(duration: 0.25), value: cursor.activeIndex)
            .accessibilityHidden(player.currentLyricLineText == nil)
    }
}
