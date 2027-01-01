import SwiftUI

// MARK: - Lyrics panel

struct LyricsPanel: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager

    @State private var activeIndex: Int?
    @State private var isUserScrolling = false
    @State private var entrySyncGeneration = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.3)
            content
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .blocksTouchPassThrough(in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text("歌词")
                    .font(Theme.Typography.cardTitle)
                if let contributor = player.lyrics?.contributor {
                    Text("贡献者：\(contributor)")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button {
                player.activePanel = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.component)
    }

    @ViewBuilder
    private var content: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.component) {
                        Color.clear.frame(height: 120)
                        ForEach(lyrics.lines) { line in
                            lyricLine(line, isActive: lyricsCursor.activeIndices.contains(line.id))
                                .id(line.id)
                        }
                        Color.clear.frame(height: 160)
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                }
                .onChange(of: lyricsCursor.activeIndex) { index in
                    guard index != activeIndex else { return }
                    activeIndex = index
                    guard !isUserScrolling, let index else { return }
                    withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
                .onAppear {
                    adoptCursor(proxy: proxy)
                }
                .onDisappear {
                    entrySyncGeneration &+= 1
                }
                .onChange(of: isUserScrolling) { browsing in
                    if browsing { entrySyncGeneration &+= 1 }
                }
                .onChange(of: player.currentTrack?.id) { _ in
                    activeIndex = nil
                    proxy.scrollTo(0, anchor: .top)
                }
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                    guard let index = lyricsCursor.activeIndex else { return }
                    activeIndex = index
                    withAnimation(.spring(response: 0.7, dampingFraction: 0.85)) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
            }
        } else if player.lyrics?.isInstrumental == true {
            EmptyStateView(icon: "music.quarternote.3", title: "纯音乐", subtitle: "请欣赏")
        } else if player.hasCurrentTrack {
            VStack(spacing: Theme.Spacing.control) {
                ProgressView().controlSize(.small)
                Text("歌词加载中…")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyStateView(icon: "quote.bubble", title: "暂无歌词")
        }
    }


    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        entrySyncGeneration &+= 1
        let generation = entrySyncGeneration
        // Entry asks for the current line; drop any leftover browsing hold.
        isUserScrolling = false
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            guard generation == entrySyncGeneration, !isUserScrolling,
                  lyricsCursor.activeIndex == index else { return }
            proxy.scrollTo(index, anchor: .center)
            // The lazy stack estimates unmounted row heights, so the first
            // jump can land short of centre; repeat unanimated over the next
            // layout passes. A manual scroll or line change supersedes this
            // via the generation/target guards.
            settleAdoptCursor(generation: generation, index: index, proxy: proxy,
                              delays: [0.05, 0.12, 0.25, 0.45])
        }
    }

    private func settleAdoptCursor(
        generation: Int, index: Int, proxy: ScrollViewProxy, delays: [TimeInterval]
    ) {
        guard let delay = delays.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard generation == entrySyncGeneration, !isUserScrolling,
                  lyricsCursor.activeIndex == index else { return }
            proxy.scrollTo(index, anchor: .center)
            settleAdoptCursor(generation: generation, index: index, proxy: proxy,
                              delays: Array(delays.dropFirst()))
        }
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool) -> some View {
        // Display copy only; the stored line keeps its original text.
        // The panel observes `settings`, so flipping the toggle re-runs
        // this and the rows redraw converted (or back).
        let displayLine = LyricSimplifiedDisplay.line(
            line, enabled: settings.lyricsToSimplified)
        return Button {
            Haptics.fire(.lyricSeek)
            player.seek(to: line.time - player.lyricsTimeOffset)
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: isActive ? 12 : 11))
                        .foregroundStyle(isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                }
                LyricText(
                    line: displayLine,
                    size: isActive ? 16 : 14,
                    weight: isActive ? .bold : .medium,
                    // Core Text needs a resolved colour, so the hierarchical
                    // styles the other rows use are spelled out here.
                    color: isActive ? .primary : .secondary
                )
                if settings.showLyricsTranslation, let translation = displayLine.translation {
                    Text(translation)
                        .font(.system(size: isActive ? 13 : 12))
                        .foregroundStyle(isActive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(isActive ? 1 : 0.72)
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isActive)
    }
}

// MARK: - Queue panel

struct QueuePanel: View {
    @EnvironmentObject private var player: PlayerService
    @State private var rows: [QueuePanelItem]
    /// Bumped only by a successful jump-play selection, so natural
    /// advance and removal never scroll the panel.
    @State private var jumpScrollRequest = 0

    private static let topAnchorID = "queue-panel-top"

    init() {
        // Seed from the shared player so the first frame already shows the
        // queue; `onAppear`/`onChange` reconcile from then on, preserving
        // these identities.
        _rows = State(initialValue: PlayerService.shared.upcomingTracks.map { QueuePanelItem(track: $0) })
    }

    var body: some View {
        let upcoming = player.upcomingTracks
        VStack(spacing: 0) {
            header(upcomingCount: upcoming.count)
            Divider().opacity(0.3)
            if let current = player.currentTrack {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                            // Scroll target for jump-play. Its height plus
                            // the stack spacing equals the top padding the
                            // stack used to carry, so scrolling to it lands
                            // exactly at the natural top: handoff list,
                            // current track, then the new next song.
                            Color.clear
                                .frame(height: Theme.Spacing.control - Theme.Spacing.micro)
                                .id(Self.topAnchorID)
                                .accessibilityHidden(true)
                            PlaybackHandoffList()
                                .padding(.bottom, Theme.Spacing.small)
                            sectionLabel("正在播放")
                            QueueRow(track: current, isCurrent: true)

                            if !rows.isEmpty {
                                sectionLabel("即将播放")
                                    .padding(.top, Theme.Spacing.control)
                                ForEach(displayRows) { entry in
                                    QueueRow(track: entry.item.track, isCurrent: false,
                                             upcomingIndex: entry.index,
                                             onJump: { jumpToUpcoming(at: entry.index, matching: entry.item.track.id) })
                                }
                            }
                        }
                        .padding([.horizontal, .bottom], Theme.Spacing.control)
                    }
                    .onChange(of: jumpScrollRequest) { _ in
                        // Deferred a turn so the prefix rows the jump
                        // consumed are reconciled away before scrolling.
                        DispatchQueue.main.async {
                            withAnimation(.easeInOut(duration: 0.35)) {
                                proxy.scrollTo(Self.topAnchorID, anchor: .top)
                            }
                        }
                    }
                }
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: Theme.Spacing.control) {
                        PlaybackHandoffList()
                        EmptyStateView(icon: "list.bullet", title: "播放队列是空的",
                                       subtitle: "播放一些音乐吧")
                    }
                    .padding(Theme.Spacing.control)
                }
            }
        }
        .frame(width: 340)
        .frame(maxHeight: .infinity)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
        .onAppear { reconcile(player.upcomingTracks) }
        .onChange(of: player.upcomingTracks) { reconcile($0) }
    }

    private struct DisplayEntry: Identifiable {
        let index: Int
        let item: QueuePanelItem
        var id: UUID { item.id }
    }

    private var displayRows: [DisplayEntry] {
        rows.prefix(100).enumerated().map { DisplayEntry(index: $0.offset, item: $0.element) }
    }

    /// Keep a distinct identity per occurrence, including duplicate songs,
    /// so surviving rows keep their identity when a jump removes the
    /// prefix before them (offset identity would rebind every row).
    /// Reconciles the full upcoming list, not just the displayed prefix,
    /// so a row entering the prefix window already has its identity.
    private func reconcile(_ tracks: [Track]) {
        var available = Dictionary(grouping: rows, by: { $0.track.id })
        rows = tracks.map { track in
            if var matches = available[track.id], !matches.isEmpty {
                var item = matches.removeFirst()
                available[track.id] = matches
                item.track = track
                return item
            }
            return QueuePanelItem(track: track)
        }
    }

    /// Jump-play, then request a scroll to the top. `jumpToUpcoming`
    /// silently no-ops for a stale row, so only request the scroll when
    /// playback actually moved: a queue jump advances `currentIndex`, an
    /// inserted (play-next) jump consumes the head of `playNextList`.
    private func jumpToUpcoming(at index: Int, matching trackID: Int) {
        let queuePosition = player.currentIndex
        let insertedCount = player.playNextList.count
        player.jumpToUpcoming(at: index, matching: trackID)
        if player.currentIndex != queuePosition || player.playNextList.count != insertedCount {
            jumpScrollRequest += 1
        }
    }

    private func header(upcomingCount: Int) -> some View {
        HStack {
            Text("播放队列")
                .font(Theme.Typography.cardTitle)
            Text("\(upcomingCount + (player.hasCurrentTrack ? 1 : 0)) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.tertiary)
            Spacer()
            Button {
                player.activePanel = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.pressable)
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.component)
    }

    private func sectionLabel(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Theme.Typography.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.tight)
    }
}

private struct QueuePanelItem: Identifiable {
    let id = UUID()
    var track: Track
}

private struct QueueRow: View {
    let track: Track
    let isCurrent: Bool
    var upcomingIndex: Int? = nil
    /// Jump-play action supplied by the panel, which also scrolls to the
    /// top afterwards. Nil for the current row, which never jumps.
    var onJump: (() -> Void)? = nil

    private var player: PlayerService { .shared }
    @State private var isHovering = false
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, isCurrent: Bool, upcomingIndex: Int? = nil, onJump: (() -> Void)? = nil) {
        self.track = track
        self.isCurrent = isCurrent
        self.upcomingIndex = upcomingIndex
        self.onJump = onJump
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var needsNetwork: Bool { !isCurrent && downloadState.needsNetwork }

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Button {
                guard !isCurrent, !needsNetwork else { return }
                if let onJump { onJump() }
                else if let upcomingIndex { player.jumpToUpcoming(at: upcomingIndex, matching: track.id) }
                else { player.jumpTo(track) }
            } label: {
                HStack(spacing: Theme.Spacing.control) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                        Text(track.name)
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(track.artistNames)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(needsNetwork ? 0.38 : 1)
            .saturation(needsNetwork ? 0.25 : 1)
            .disabled(needsNetwork)
            .allowsHitTesting(!needsNetwork)

            #if os(macOS)
            TrackDownloadButton(track: track, isVisible: isHovering)
            #endif

            ZStack {
                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                } else if isHovering {
                    Button {
                        if let upcomingIndex { player.removeUpcoming(at: upcomingIndex, matching: track.id) }
                        else { player.removeFromUpcoming(track) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("移除")
                    .help("移除")
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.caption.monospacedDigit())
                        .foregroundStyle(.quaternary)
                }
            }
            .frame(width: 32)
        }
        .padding(.horizontal, Theme.Spacing.small)
        .padding(.vertical, Theme.Spacing.tight)
        .background(.primary.opacity(isHovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: Theme.Radius.standard))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}
