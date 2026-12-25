import SwiftUI
import Combine

enum TrackRowStyle {
    /// Artwork + album column (playlists, search, daily).
    case full
    /// Track number, no artwork (album pages).
    case albumTrack
    /// Compact with artwork, no album column (artist hot songs, panels).
    case compact
    /// Spacious rows in the iPad liked music panel.
    case likedMusic

    var desktopRowHeight: CGFloat { Theme.Layout.trackRowHeight }
}

enum RecommendationContext {
    case daily
    case radar
}

/// Song rows need playback identity and indicator state, never the playback clock.
@MainActor
final class TrackRowPlaybackState: ObservableObject {
    struct Snapshot: Equatable {
        var trackID: Int?
        var isPlaying: Bool
        var showNowPlaying: Bool
    }

    static let shared = TrackRowPlaybackState()
    @Published private(set) var snapshot: Snapshot
    private var subscription: AnyCancellable?

    private init() {
        let player = PlayerService.shared
        snapshot = Snapshot(trackID: player.currentTrack?.id, isPlaying: player.isPlaying,
                            showNowPlaying: player.showNowPlaying)
        subscription = Publishers.CombineLatest3(
            player.$currentTrack.map { $0?.id }.removeDuplicates(),
            player.$isPlaying.removeDuplicates(),
            player.$showNowPlaying.removeDuplicates()
        )
        .map { Snapshot(trackID: $0.0, isPlaying: $0.1, showNowPlaying: $0.2) }
        .removeDuplicates()
        .sink { [weak self] in self?.snapshot = $0 }
    }
}

// MARK: - Row

private struct DenseTrackRowsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Song rows use the compact home metrics.
    var denseTrackRows: Bool {
        get { self[DenseTrackRowsKey.self] }
        set { self[DenseTrackRowsKey.self] = newValue }
    }
}

private struct TrackVersionsKey: EnvironmentKey {
    static let defaultValue: [Int: [AggregateSearch.Hit<Track>]] = [:]
}
extension EnvironmentValues {
    /// The platforms offering each listed song, the listed one first.
    var trackVersions: [Int: [AggregateSearch.Hit<Track>]] {
        get { self[TrackVersionsKey.self] }
        set { self[TrackVersionsKey.self] = newValue }
    }
}

private struct ShowsTrackPlatformMarksKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    /// Whether rows mark the platforms in `trackVersions`; the versions still
    /// drive the playing state and the version menu when hidden.
    var showsTrackPlatformMarks: Bool {
        get { self[ShowsTrackPlatformMarksKey.self] }
        set { self[ShowsTrackPlatformMarksKey.self] = newValue }
    }
}

/// What tapping a track row does: start the list as the queue, or
/// insert-play the single track ahead of the current queue.
enum TrackTapAction {
    case playQueue
    case insertPlay
}

struct TrackRow: View {
    /// Shared with the home chart header to keep its disclosure on the rank centerline.
    static let chartRankColumnWidth: CGFloat = 52
    /// Fixed so download and favorite icons never move between rows.
    static let durationColumnWidth: CGFloat = 36

    let track: Track
    let index: Int
    var style: TrackRowStyle = .full
    var showsLikeButton = true
    var highlightsTopRanks = false
    var chartRank: Int?
    var chartGrowthRatio: Double?
    var previousChartRank: Int?
    var showsDuration = true
    var showsTrailingActions = true
    var showsAlbumSubtitle = false
    var showsMoreMenu = false
    var omittedArtistName: String? = nil
    var playability: TrackPlayability = .playable
    /// Extra trailing text (e.g. play count for recents).
    var trailingText: String?
    /// Set when the row lives inside a user's own playlist (enables 删除).
    var removableFromPlaylistID: Int?
    var onRemoved: (() -> Void)?
    var onRecommendationReduced: ((Track) -> Void)?
    var onDeleteFromCloud: ((Track) -> Void)?
    var onUnlike: ((Track) -> Void)?
    var tapAction: TrackTapAction = .playQueue
    let onPlay: () -> Void

    private let player = PlayerService.shared
    @ObservedObject private var playback = TrackRowPlaybackState.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @ScaledMetric(relativeTo: .body) private var compactArtworkSize: CGFloat = Theme.Layout.trackArtworkSize
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = Theme.Layout.trackRowHeight
    @ScaledMetric(relativeTo: .body) private var denseArtworkSize: CGFloat = Theme.Layout.denseTrackArtworkSize
    @ScaledMetric(relativeTo: .body) private var denseRowHeight: CGFloat = Theme.Layout.denseTrackRowHeight
    @Environment(\.denseTrackRows) private var denseRows
    @Environment(\.trackVersions) private var trackVersions
    @Environment(\.showsTrackPlatformMarks) private var showsPlatformMarks
    @ScaledMetric(relativeTo: .body) private var compactAlbumRowHeight: CGFloat = 50
    // Native cells retain this view graph when rebound to another song. Scope
    // transient state and asynchronous completions to the song they belong to.
    @State private var hoveredTrackID: Int?
    #if os(iOS)
    /// The song whose row is showing the tap highlight (cell-reuse safe).
    @State private var tapHighlightTrackID: Int?
    @State private var tapHighlightTask: Task<Void, Never>?
    #endif
    @State private var reducingRecommendationIDs: Set<Int> = []
    /// Only this track's download state, so another row's transfer cannot
    /// re-evaluate this body four times a second.
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, index: Int, style: TrackRowStyle = .full, playability: TrackPlayability = .playable,
         highlightsTopRanks: Bool = false, showsDuration: Bool = true, showsTrailingActions: Bool = true, showsLikeButton: Bool = true, showsAlbumSubtitle: Bool = false,
         showsMoreMenu: Bool = false, omittedArtistName: String? = nil,
         chartRank: Int? = nil, previousChartRank: Int? = nil, chartGrowthRatio: Double? = nil,
         trailingText: String? = nil, removableFromPlaylistID: Int? = nil, onRemoved: (() -> Void)? = nil,
         onRecommendationReduced: ((Track) -> Void)? = nil, onDeleteFromCloud: ((Track) -> Void)? = nil,
         onUnlike: ((Track) -> Void)? = nil,
         tapAction: TrackTapAction = .playQueue, onPlay: @escaping () -> Void) {
        self.chartGrowthRatio = chartGrowthRatio
        self.chartRank = chartRank
        self.previousChartRank = previousChartRank
        self.onDeleteFromCloud = onDeleteFromCloud
        self.onUnlike = onUnlike
        self.track = track
        self.index = index
        self.style = style
        self.showsTrailingActions = showsTrailingActions
        self.showsDuration = showsDuration
        self.highlightsTopRanks = highlightsTopRanks
        self.showsLikeButton = showsLikeButton
        self.showsAlbumSubtitle = showsAlbumSubtitle
        self.showsMoreMenu = showsMoreMenu
        self.omittedArtistName = omittedArtistName
        self.playability = playability
        self.trailingText = trailingText
        self.removableFromPlaylistID = removableFromPlaylistID
        self.onRemoved = onRemoved
        self.onRecommendationReduced = onRecommendationReduced
        self.tapAction = tapAction
        self.onPlay = onPlay
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var versions: [AggregateSearch.Hit<Track>] { trackVersions[track.id] ?? [] }
    private var isCurrent: Bool {
        guard let playing = playback.snapshot.trackID else { return false }
        return playing == track.id || versions.contains { $0.item.id == playing }
    }
    private var isHovering: Bool { hoveredTrackID == track.id }
    private var isReducingRecommendation: Bool { reducingRecommendationIDs.contains(track.id) }
    private var hasOfflineVersion: Bool {
        downloadState.isOffline || versions.contains { DownloadManager.shared.isAvailableOffline(trackID: $0.item.id) }
    }
    private var isOffline: Bool { hasOfflineVersion }
    private var isPlayable: Bool { playability == .playable || isOffline }
    private var needsNetwork: Bool { downloadState.needsNetwork && !hasOfflineVersion }
    private var showsArtwork: Bool {
        style != .albumTrack
    }

    private var hidesLeadingIndex: Bool {
        if chartRank != nil { return true }
        if style == .albumTrack { return false }
        return !highlightsTopRanks
    }

    private var showsSubtitleLine: Bool {
        guard style == .albumTrack else { return true }
        if showsPlatformMarks && !versions.isEmpty { return true }
        let trackArtist = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trackArtist.isEmpty else { return false }
        if track.artists.count > 1 { return true }
        guard let albumArtist = omittedArtistName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !albumArtist.isEmpty else {
            return true
        }
        return trackArtist.caseInsensitiveCompare(albumArtist) != .orderedSame
    }

    private var isCompact: Bool { true }
    private var displaysAlbumSubtitle: Bool {
        guard showsAlbumSubtitle, !track.album.name.isEmpty else { return false }
        #if os(iOS)
        return horizontalSizeClass == .regular
        #else
        return true
        #endif
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            if !hidesLeadingIndex {
                leadingIndicator
            }

            if showsArtwork {
                artwork
            }

            VStack(alignment: .leading, spacing: denseRows ? Theme.Spacing.micro : Theme.Spacing.tight) {
                HStack(spacing: 5) {
                    songTitle
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if showsSubtitleLine {
                    HStack(spacing: Theme.Spacing.tight + 2) {
                        if showsPlatformMarks { PlatformMarkRow(providers: versions.map(\.provider), size: 14) }
                        if displaysAlbumSubtitle {
                            Text("\(track.artistNames)\(!isCompact && style == .likedMusic ? " · " : " - ")\(track.album.name)")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            artistLinks
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if style == .full && !isCompact {
                if track.album.id != 0, !track.album.name.isEmpty {
                    Button {
                        openDestination(.album(track.album.id))
                    } label: {
                        Text(track.album.name)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开专辑：\(track.album.name)")
                    .frame(maxWidth: 220, alignment: .leading)
                } else {
                    Text(track.album.name)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                }
            }

            if let reason = playability.reason, !isOffline {
                Text(reason)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            }

            if let trailingText {
                Text(trailingText)
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            if showsTrailingActions {
                likeAndDuration
                    .padding(.leading, Theme.Spacing.control)
            }
        }
        .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
        .padding(.vertical, denseRows ? Theme.Spacing.tight : Theme.Spacing.small)
        // Keep the row and its virtual scroll extent in agreement (#3).
        .frame(height: style == .albumTrack ? nil : rowHeight)
        .opacity(needsNetwork ? 0.38 : (isPlayable ? 1 : 0.45))
        .saturation(needsNetwork ? 0.25 : 1)
        #if os(iOS)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(.primary.opacity(!needsNetwork && tapHighlightTrackID == track.id ? 0.08 : 0))
        )
        #endif
        .contentShape(Rectangle())
        .scrollAwareHover { hovering in
            // Scrolling moves many rows beneath the pointer. Avoid starting a
            // new implicit animation for every row crossed during a scroll.
            hoveredTrackID = hovering && !needsNetwork ? track.id : nil
        }
        #if os(macOS)
        .onTapGesture(count: 2) {
            playSelectedTrack()
        }
        #else
        .onTapGesture {
            guard !needsNetwork, isPlayable else { return }
            flashTapHighlight()
            playSelectedTrack()
        }
        #endif
        .contextMenu { contextMenuItems.tint(.primary) }
        .disabled(needsNetwork)
        .allowsHitTesting(!needsNetwork)
        .onChange(of: needsNetwork) { offlineBlocked in
            guard offlineBlocked else { return }
            hoveredTrackID = nil
            #if os(iOS)
            tapHighlightTask?.cancel()
            tapHighlightTask = nil
            tapHighlightTrackID = nil
            #endif
        }
        .onChange(of: track.id) { _ in
            hoveredTrackID = nil
            #if os(iOS)
            tapHighlightTask?.cancel()
            tapHighlightTask = nil
            tapHighlightTrackID = nil
            #endif
        }
    }

    #if os(iOS)
    /// Table-cell style select-then-fade, since the row is a tap gesture and
    /// has no pressed state of its own.
    private func flashTapHighlight() {
        let id = track.id
        tapHighlightTask?.cancel()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { tapHighlightTrackID = id }
        tapHighlightTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            withAnimation(.easeOut(duration: 0.4)) {
                if tapHighlightTrackID == id { tapHighlightTrackID = nil }
            }
        }
    }
    #endif

    private func playSelectedTrack() {
        guard !needsNetwork, isPlayable else { return }
        if tapAction == .insertPlay {
            player.insertAndPlay(track)
        } else {
            onPlay()
        }
    }

    @ViewBuilder
    private var artwork: some View {
        #if os(iOS)
        Button(action: playSelectedTrack) {
            artworkImage
        }
        .buttonStyle(PressableButtonStyle(pressScale: 0.92))
        .disabled(needsNetwork || !isPlayable)
        .accessibilityLabel("播放：\(track.name)")
        #else
        if track.album.id != 0, !track.album.name.isEmpty {
            Button {
                openDestination(.album(track.album.id))
            } label: {
                artworkImage
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开专辑：\(track.album.name)")
        } else {
            artworkImage
        }
        #endif
    }

    @ViewBuilder
    private var artworkImage: some View {
        if isCompact {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        } else {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                .frame(width: style == .likedMusic ? 48 : 42, height: style == .likedMusic ? 48 : 42)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        }
    }

    @ViewBuilder
    private var artistLinks: some View {
        #if os(iOS)
        Text(track.artistNames)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        #else
        if track.artists.count == 1, let artist = track.artists.first, artist.id != 0, !artist.name.isEmpty {
            Button {
                openDestination(.artist(artist.id))
            } label: {
                Text(artist.name)
            }
            .buttonStyle(.plain)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityLabel("打开歌手：\(artist.name)")
        } else {
            let artists = track.artists.filter { $0.id != 0 && !$0.name.isEmpty }
            if artists.isEmpty {
                Text(track.artistNames)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                HStack(spacing: 0) {
                    ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                        if index > 0 {
                            Text(" / ")
                        }
                        Button {
                            openDestination(.artist(artist.id))
                        } label: {
                            Text(artist.name)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开歌手：\(artist.name)")
                    }
                }
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        #endif
    }

    private var artworkSize: CGFloat { denseRows ? denseArtworkSize : compactArtworkSize }

    private var rowHeight: CGFloat {
        if style == .albumTrack {
            return showsSubtitleLine ? compactRowHeight : compactAlbumRowHeight
        }
        if denseRows { return denseRowHeight }
        if isCompact { return compactRowHeight }
        if style == .likedMusic { return 64 }
        return isCompact ? compactRowHeight : style.desktopRowHeight
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        ZStack {
            if isCurrent && !highlightsTopRanks {
                PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(playback.snapshot.isPlaying ? "正在播放" : "已暂停")
            } else if isHovering, isPlayable, !highlightsTopRanks {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
            } else {
                Text(String(index))
                    .font(style == .albumTrack ? Theme.Typography.secondary.monospacedDigit() : .system(size: 12).monospacedDigit())
                    .foregroundStyle(highlightsTopRanks && index <= 3 ? AnyShapeStyle(Color.red) : (style == .likedMusic || style == .albumTrack ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
            }
        }
        .frame(width: 28)
    }

    private var songTitle: Text {
        let title = Text(track.name)
            .font(Theme.Typography.trackTitle)
            .foregroundColor(isCurrent ? (!isCompact && style == .likedMusic ? Theme.LikedMusic.accent(colorScheme) : Theme.accent) : .primary)
        guard let subtitle = track.subtitle, !subtitle.isEmpty, !isCompact else { return title }
        // One text run truncates once, after giving the main title its full width.
        return title + Text("  (\(subtitle))")
            .font(.system(size: 12))
            .foregroundColor(Color.secondary.opacity(0.6))
    }

    private var likeAndDuration: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            // A saved track already keeps the button visible through its own state.
            TrackDownloadButton(track: track, state: downloadState, isVisible: isHovering)
                // Keep download confirmation and in-flight button state bound
                // to their original song without replacing the whole row.
                .id(track.id)
            if !showsMoreMenu && showsLikeButton {
                TrackRowFavoriteIcon(track: track)
            }
            if !downloadState.isDownloaded && downloadState.isCached {
                localAudioStatusIcon
            }
            #else
            TrackDownloadButton(track: track, state: downloadState, isVisible: false, showsCompleted: false)
            if !showsMoreMenu && showsLikeButton {
                TrackRowFavoriteIcon(track: track)
            }
            if !showsMoreMenu {
                localAudioStatusIcon
            }
            #endif

            if let chartRank {
                ZStack(alignment: .center) {
                    if isCurrent {
                        PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel(playback.snapshot.isPlaying ? "正在播放" : "已暂停")
                    } else {
                        VStack(alignment: .center, spacing: 3) {
                            Text(String(chartRank))
                                .font(.system(size: 13, weight: .medium).monospacedDigit())
                                .foregroundStyle(chartRank <= 3 ? Color.red : Color.secondary)
                            chartMovement(rank: chartRank)
                        }
                    }
                }
                .frame(width: Self.chartRankColumnWidth, alignment: .center)
            } else if showsMoreMenu {
                if isCurrent && style != .albumTrack {
                    PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel(playback.snapshot.isPlaying ? "正在播放" : "已暂停")
                }
                if showsLikeButton {
                    TrackRowFavoriteIcon(track: track)
                }
                #if os(iOS)
                localAudioStatusIcon
                #endif
                moreMenuButton
            } else if showsDuration {
                // End the duration and its playback replacement on the row's
                // trailing inset, mirroring the artwork on the leading inset,
                // so both columns of a two-column list look the same width.
                ZStack {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.caption.monospacedDigit())
                        .foregroundStyle(!isCompact && style == .likedMusic ? .secondary : .tertiary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .opacity(isCompact && isCurrent ? 0 : 1)
                        .accessibilityHidden(isCompact && isCurrent)
                    if isCompact && isCurrent {
                        PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel(playback.snapshot.isPlaying ? "正在播放" : "已暂停")
                    }
                }
                .frame(width: Self.durationColumnWidth)
            }
        }
    }

    @ViewBuilder
    private var localAudioStatusIcon: some View {
        if downloadState.isDownloaded {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel("已下载")
        } else if downloadState.isCached {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel("已缓存")
        }
    }

    private var moreMenuButton: some View {
        Menu {
            contextMenuItems
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        #else
        .buttonStyle(.plain)
        .tint(.primary)
        #endif
        .accessibilityLabel("更多操作")
    }

    @ViewBuilder
    private func chartMovement(rank: Int) -> some View {
        if let ratio = chartGrowthRatio, ratio.isFinite {
            HStack(spacing: 2) {
                if ratio != 0 {
                    Image(systemName: ratio > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                        .font(.system(size: 7))
                }
                Text("\(abs(ratio).formatted(.number.precision(.fractionLength(0...1))))%")
                    .font(.system(size: 10).monospacedDigit())
            }
            .foregroundStyle(ratio > 0 ? Color.red : ratio < 0 ? Color.green : Color.secondary)
            .accessibilityLabel("涨跌幅 \(ratio.formatted())%")
        } else if let previousChartRank {
            if previousChartRank <= 0 {
                Text("NEW")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("新上榜")
            } else {
                let change = previousChartRank - rank
                HStack(spacing: 2) {
                    if change != 0 {
                        Image(systemName: change > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                            .font(.system(size: 7))
                    }
                    Text(change == 0 ? "—" : String(abs(change)))
                        .font(.system(size: 10).monospacedDigit())
                }
                .foregroundStyle(change > 0 ? Color.red : change < 0 ? Color.green : Color.secondary)
                .accessibilityLabel(change == 0 ? "排名不变" : "\(change > 0 ? "上升" : "下降") \(abs(change)) 名")
            }
        } else {
            Text("—")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .accessibilityLabel("暂无排名变化数据")
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        let account = AccountStore.shared
        Button { onPlay() } label: {
            Label("播放", systemImage: "play")
        }
        .disabled(needsNetwork || !isPlayable)
        TrackDownloadActions(track: track, showsIcons: true)
        Button {
            player.addToPlayNext(track)
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(needsNetwork || !isPlayable)
        if versions.count > 1 {
            Menu {
                ForEach(versions, id: \.provider) { version in
                    Button(version.provider.name) { player.play(tracks: [version.item], source: .none) }
                }
            } label: {
                Label("播放平台", systemImage: "square.stack")
            }
        }
        Divider()
        if account.provider(for: track).descriptor.offersSongRelatedPage {
            Button {
                openDestination(.qqBrowse(.songRelated(track.id)))
            } label: {
                Label("歌曲相关内容", systemImage: "sparkles")
            }
        }
        let trackProvider = account.provider(for: track)
        if trackProvider.supportsFavoriteChanges || trackProvider.supports(.playlistTrackAddition) {
            Button {
                AddToPlaylistPresenter.shared.track = track
            } label: {
                Label("收藏…", systemImage: "text.badge.plus")
            }
        }
        // Local favorites need no account, so this shows even where the
        // platform offers no favorite or playlist route at all.
        // On the local liked page (onUnlike set) the removal item below
        // already covers this on iOS; macOS has no such item, so keep it.
        #if os(iOS)
        if onUnlike == nil { LocalFavoriteMenuItem(track: track) }
        #else
        LocalFavoriteMenuItem(track: track)
        #endif
        if let onDeleteFromCloud {
            Button(role: .destructive) {
                onDeleteFromCloud(track)
            } label: {
                Label("从云盘中删除", systemImage: "trash")
            }
        }
        #if os(iOS)
        // Only the local liked page passes onUnlike, and removing there
        // removes just the local favorite — never a platform red-heart.
        if let onUnlike {
            Button(role: .destructive) {
                onUnlike(track)
            } label: {
                Label(String(localized: "移除本地喜欢"), systemImage: "heart.slash")
            }
        }
        #endif
        if let pid = removableFromPlaylistID {
            Button(role: .destructive) {
                Task {
                    do {
                        try await MusicLibrary.playlistTracks(op: "del", playlistID: pid, trackIDs: [track.id])
                        onRemoved?()
                        ToastCenter.shared.show(String(localized: "已从歌单中删除"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            } label: {
                Label("从歌单中删除", systemImage: "trash")
            }
        }
        #if os(macOS)
        if !account.isLiked(track.id), let onRecommendationReduced {
            Button(role: .destructive) {
                guard !isReducingRecommendation else { return }
                let trackID = track.id
                reducingRecommendationIDs.insert(trackID)
                Task {
                    defer { reducingRecommendationIDs.remove(trackID) }
                    do {
                        let replacement = try await MusicLibrary.dislikeRecommendedSong(id: track.id)
                        onRecommendationReduced(replacement)
                        ToastCenter.shared.show(String(localized: "已减少推荐"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            } label: {
                Label(String(localized: "减少推荐"), systemImage: "hand.thumbsdown")
            }
            .disabled(isReducingRecommendation)
        }
        #endif
        Divider()
        if track.album.id != 0 {
            Button {
                openDestination(.album(track.album.id))
            } label: {
                Label("查看专辑", systemImage: "music.note.list")
            }
        }
        let validArtists = track.artists.filter { $0.id != 0 && !$0.name.isEmpty }
        if validArtists.count == 1, let artist = validArtists.first {
            Button {
                openDestination(.artist(artist.id))
            } label: {
                Label("查看歌手", systemImage: "music.mic")
            }
        } else if !validArtists.isEmpty {
            Menu {
                ForEach(validArtists) { artist in
                    Button {
                        openDestination(.artist(artist.id))
                    } label: {
                        #if os(iOS)
                        Label(artist.name, systemImage: "music.mic")
                        #else
                        Text(artist.name)
                        #endif
                    }
                }
            } label: {
                Label("查看歌手", systemImage: "music.mic")
            }
        }
        #if os(macOS)
        Divider()
        Button {
            Platform.copyToPasteboard(string: "https://music.163.com/#/song?id=\(track.id)")
            ToastCenter.shared.show(String(localized: "链接已复制"))
        } label: {
            Label("复制链接", systemImage: "link")
        }
        #endif
    }
}

/// 「Coda 本地喜欢」 toggle for track menus. Observes the store itself so
/// rows never rebuild when a local favorite changes elsewhere.
private struct LocalFavoriteMenuItem: View {
    let track: Track
    @ObservedObject private var localFavorites = LocalFavoritesStore.shared

    var body: some View {
        let contains = localFavorites.contains(track.id)
        Button(role: contains ? .destructive : nil) {
            Haptics.fire(.favorite)
            let favorited = localFavorites.toggle(track)
            ToastCenter.shared.show(favorited
                ? String(localized: "已收藏到「Coda 本地喜欢」")
                : String(localized: "已从「Coda 本地喜欢」中移除"))
        } label: {
            Label(contains ? String(localized: "移除本地收藏")
                           : String(localized: "收藏到本地"),
                  systemImage: contains ? "heart.slash" : "heart")
        }
    }
}

/// Observes `AccountStore` only for rows that actually display the favorite icon,
/// so shelves with `showsLikeButton == false` never rebuild on library refreshes.
/// The local favorites store is observed here too, in this leaf view, for
/// the same reason: a local toggle rebuilds only the icons, never rows.
private struct TrackRowFavoriteIcon: View {
    let track: Track
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var localFavorites = LocalFavoritesStore.shared

    var body: some View {
        // Same rule as the player star: account red heart or local
        // favorite, either one lights it.
        if (account.provider(for: track).supportsFavoriteChanges && account.isLiked(track.id))
            || localFavorites.contains(track.id) {
            PlayerFavoriteIcon(liked: true, size: 16, tint: Theme.accent)
                .frame(width: 20, height: 20)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已收藏")
        }
    }
}

// MARK: - Playing indicator

/// The four bars beside the row that's playing.
///
/// Deliberately not a SwiftUI animation. Driving these from `TimelineView` —
/// as this did for a long time — makes SwiftUI re-evaluate and re-lay-out the
/// enclosing tree on every tick, and with the now-playing page presented as an
/// overlay that tree is the entire window. Profiling put the cost at roughly
/// 30% of a core, for four 14pt bars.
///
/// Scaling plain `CALayer`s instead is a compositing change: no `draw`, no
/// layout invalidation, nothing above it in the tree ever learns a frame
/// happened.
struct PlayingIndicator: View {
    var animating: Bool
    var color: Color
    @Environment(\.isMainTabVisible) private var isMainTabVisible

    init(animating: Bool, color: Color = Theme.accent) {
        self.animating = animating
        self.color = color
    }

    var body: some View {
        SpectrumBars(animating: animating && isMainTabVisible, color: color)
            .frame(width: SpectrumBarsView.width, height: SpectrumBarsView.maxHeight)
    }
}

#if os(macOS)
private struct SpectrumBars: NSViewRepresentable {
    var animating: Bool
    let color: Color
    func makeNSView(context: Context) -> SpectrumBarsView { SpectrumBarsView(color: color) }
    func updateNSView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleNSView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#else
private struct SpectrumBars: UIViewRepresentable {
    var animating: Bool
    let color: Color
    func makeUIView(context: Context) -> SpectrumBarsView { SpectrumBarsView(color: color) }
    func updateUIView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleUIView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#endif

final class SpectrumBarsView: PlatformView {
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2
    static let width =
        CGFloat(AudioSpectrum.bandCount) * barWidth
        + CGFloat(AudioSpectrum.bandCount - 1) * spacing

    private var bars: [CALayer] = []
    private var timer: Timer?
    private var startedAt = CACurrentMediaTime()
    private let spectrumConsumerID = UUID()
    #if os(macOS)
    private var visibilityObserver: AnyCancellable?
    #else
    private var backgroundObservers: [NSObjectProtocol] = []
    #endif

    var animating = false {
        didSet {
            guard animating != oldValue else { return }
            syncTimerState()
        }
    }

    init(color: Color = Theme.accent) {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: Self.maxHeight))
        #if os(macOS)
        wantsLayer = true
        visibilityObserver = MainWindowVisibility.shared.$isVisible
            .removeDuplicates()
            .sink { [weak self] _ in self?.syncTimerState() }
        #else
        let center = NotificationCenter.default
        backgroundObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
        ]
        #endif
        buildBars(color: color)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        timer?.invalidate()
        AudioSpectrum.setConsumer(spectrumConsumerID, active: false)
        #if os(iOS)
        let center = NotificationCenter.default
        for observer in backgroundObservers { center.removeObserver(observer) }
        #endif
    }

    #if os(macOS)
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTimerState()
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncTimerState()
    }
    #endif

    private func syncTimerState() {
        #if os(macOS)
        let visible = window != nil && MainWindowVisibility.shared.isVisible
        #else
        let visible = window != nil && UIApplication.shared.applicationState != .background
        #endif
        AudioSpectrum.setConsumer(spectrumConsumerID, active: animating && visible)
        if animating && visible {
            start()
        } else {
            stop()
        }
    }

    /// `NSView.layer` is optional; `UIView.layer` is not.
    private var hostLayer: CALayer? { layer }

    private func buildBars(color: Color) {
        guard let host = hostLayer else { return }
        let color = PlatformColor(color).cgColor
        for _ in 0..<AudioSpectrum.bandCount {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = 1
            // Centered anchor so a scale grows the bar symmetrically.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.maxHeight)
            host.addSublayer(bar)
            bars.append(bar)
        }
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        positionBars()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        positionBars()
    }
    #endif

    private func positionBars() {
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
                y: bounds.midY)
        }
    }

    private func start() {
        guard timer == nil else { return }
        startedAt = CACurrentMediaTime()
        AudioSpectrum.setConsumer(spectrumConsumerID, active: true)
        // Common mode so the bars keep moving while a list is being scrolled.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        AudioSpectrum.setConsumer(spectrumConsumerID, active: false)
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    @MainActor
    private func tick() {
        let spectrum = AudioSpectrum.shared
        let live: Bool
        switch spectrum.tapState {
        case .tapped:
            // Samples may still be a few hundred milliseconds out while the
            // source buffers. Hold still through that rather than animating,
            // which reads as a glitch right as a song starts.
            live = spectrum.isLive
            guard live else {
                apply(scaleForAll: Self.minHeight / Self.maxHeight)
                return
            }
        case .untappable:
            live = false
        case .idle, .preparing:
            // Not yet known whether this source can be tapped.
            apply(scaleForAll: Self.minHeight / Self.maxHeight)
            return
        }

        let elapsed = CACurrentMediaTime() - startedAt
        let span = Self.maxHeight - Self.minHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            // Real band levels when the tap is feeding us; otherwise the old
            // decorative sine, so untappable sources still look alive.
            let level = live
                ? CGFloat(spectrum.level(at: i))
                : CGFloat(abs(sin(elapsed * 2.4 + Double(i) * 0.9)))
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }

    private func apply(scaleForAll scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.transform = CATransform3DMakeScale(1, scale, 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Track list

struct TrackListView: View {
    struct HorizontalLayout {
        let rows: Int
        let columnWidth: CGFloat
        let rowHeight: CGFloat
    }

    enum Layout {
        case stack
        #if os(macOS)
        /// One reusable native table cell, retaining the complete playback queue.
        case singleRow(Int)
        #endif
    }

    private let rowSpacing: CGFloat = 1

    let tracks: [Track]
    var displayLimit: Int?
    /// History can contain the same song more than once; retain each record's identity.
    var rowIDs: [String]? = nil
    var style: TrackRowStyle = .full
    var showsLikeButton = true
    var showsAlbumSubtitle = false
    var showsMoreMenu = false
    var omittedArtistName: String? = nil
    var columns = 1
    /// Defaults to the shared iPad library style, including horizontal song shelves.
    var showsRowSeparators: Bool? = nil
    var source: PlaySource = .none
    /// The place this list belongs to, for the Dock menu's recents.
    var context: PlayContext?
    /// Queue started by tapping a row; defaults to the displayed tracks, so a
    /// filtered list can still play its whole collection.
    var playbackQueue: [Track]?
    var removableFromPlaylistID: Int?
    var onRemoved: ((Track) -> Void)?
    var onDeleteFromCloud: ((Track) -> Void)?
    var onUnlike: ((Track) -> Void)?
    var recommendationContext: RecommendationContext?
    var onRecommendationReduced: ((Track, Track) -> Void)?
    var trailingText: ((Track) -> String?)?
    var onLastTrackAppear: (() -> Void)?
    var selection: Binding<Set<Int>>?
    var layout: Layout = .stack
    var horizontalLayout: HorizontalLayout?
    /// What tapping a row does; search lists insert-play instead of
    /// replacing the queue.
    var tapAction: TrackTapAction = .playQueue
    var onPlayTrack: (() -> Void)? = nil
    /// Opt-in "locate current track": the first row matching this ID carries
    /// the scroll anchor. Nil (every other list) leaves rows untouched.
    var locateTrackID: Int? = nil
    var locateState: CurrentTrackLocateState? = nil

    // Playback state belongs to TrackRow; the list only starts playback.
    private let player = PlayerService.shared
    var libraryLayout = MusicLibraryTrackLayout()
    #if os(iOS)
    private static let bodyFontMetrics = UIFontMetrics(forTextStyle: .body)
    #endif

    private var showsColumnSeparator: Bool {
        libraryLayout.usesPanel && (style == .likedMusic || style == .albumTrack) && columns == 2 && tracks.count > 1
    }

    @ViewBuilder
    var body: some View {
        if horizontalLayout != nil {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.group) {
                horizontalColumns
            }
        } else {
            switch layout {
            case .stack:
                if columns > 1 {
                    // One column geometry for every multi-column song list and
                    // its loading skeleton, whatever the track count.
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MusicLibraryTrackLayout.dividedColumnSpacing), count: columns),
                              alignment: .leading, spacing: rowSpacing) {
                        rows(in: tracks.indices, locateAnchorIndex: locateAnchorIndex)
                    }
                    .overlay {
                        if showsColumnSeparator {
                            // Keep the divider inside the scrolling song grid, away from the header.
                            // Rows are symmetric, so the gap's center is also the visual center.
                            Rectangle()
                                .fill(Color.primary.opacity(0.05))
                                .frame(width: 0.5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                } else {
                    LazyVStack(spacing: rowSpacing) {
                        rows(in: tracks.indices, locateAnchorIndex: locateAnchorIndex)
                    }
                }
            #if os(macOS)
            case .singleRow(let index):
                // The native table already provides one reusable cell. A keyed
                // ForEach here would discard the entire row graph on every reuse.
                row(at: index)
            #endif
            }
        }
    }

    /// The horizontal shelf's columns as bare items, so
    /// `HorizontalPagingScrollView` can own the one lazy stack they sit in
    /// instead of this view nesting a second stack inside its own.
    @ViewBuilder
    var horizontalColumns: some View {
        if let horizontalLayout {
            let rows = max(1, horizontalLayout.rows)
            let count = min(tracks.count, displayLimit ?? tracks.count)
            let columns = (count + rows - 1) / rows
            ForEach(0..<columns, id: \.self) { column in
                let start = column * rows
                let end = min(start + rows, count)
                VStack(alignment: .leading, spacing: rowSpacing) {
                    ForEach(start..<end, id: \.self) { index in
                        row(at: index)
                    }
                }
                .frame(width: horizontalLayout.columnWidth, alignment: .topLeading)
            }
        }
    }

    private struct LazyIndexedRows: RandomAccessCollection {
        struct Element: Identifiable {
            let index: Int
            let id: TrackRowScrollID
        }
        let tracks: [Track]
        let rowIDs: [String]?
        let range: Range<Int>
        var startIndex: Int { range.lowerBound }
        var endIndex: Int { range.upperBound }
        subscript(position: Int) -> Element {
            if let custom = rowIDs?[position] {
                return Element(index: position, id: TrackRowScrollID(custom: custom, trackID: 0))
            }
            return Element(index: position, id: TrackRowScrollID(trackID: tracks[position].id))
        }
    }

    /// First occurrence of the current track, resolved once per list body so
    /// visible rows never scan the list to decide who carries the anchor.
    private var locateAnchorIndex: Int? {
        guard locateState != nil, let locateTrackID else { return nil }
        return tracks.firstIndex { $0.id == locateTrackID }
    }

    private func rows(in range: Range<Int>, locateAnchorIndex: Int?) -> some View {
        ForEach(LazyIndexedRows(tracks: tracks, rowIDs: rowIDs, range: range)) { element in
            // Locating lists put the element's own ID on the row root, where
            // scrollTo can resolve it before the lazy stack materializes
            // the row; other lists keep their rows exactly as before.
            row(at: element.index,
                scrollID: locateState == nil ? nil : element.id,
                isLocateAnchor: element.index == locateAnchorIndex)
        }
    }

    private func row(at index: Int, scrollID: TrackRowScrollID? = nil,
                     isLocateAnchor: Bool = false) -> some View {
        let track = tracks[index]
        let recommendationHandler = onRecommendationReduced
        let row = TrackRow(
            track: track,
            index: style == .albumTrack ? (track.trackNo > 0 ? track.trackNo : index + 1) : index + 1,
            style: style,
            showsLikeButton: showsLikeButton,
            showsAlbumSubtitle: showsAlbumSubtitle,
            showsMoreMenu: showsMoreMenu,
            omittedArtistName: omittedArtistName,
            trailingText: trailingText?(track),
            removableFromPlaylistID: removableFromPlaylistID,
            onRemoved: { onRemoved?(track) },
            onRecommendationReduced: recommendationContext == nil || recommendationHandler == nil
                ? nil
                : { replacement in recommendationHandler?(track, replacement) },
            onDeleteFromCloud: onDeleteFromCloud,
            onUnlike: onUnlike,
            tapAction: tapAction
        ) {
            player.play(tracks: playbackQueue ?? tracks, source: source, startAt: track,
                        context: context)
            onPlayTrack?()
        }
        return VStack(spacing: 0) {
            if let selection {
                let selected = selection.wrappedValue.contains(track.id)
                Button {
                    if selected { selection.wrappedValue.remove(track.id) }
                    else { selection.wrappedValue.insert(track.id) }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(selected ? Theme.accent : Color.secondary)
                            .frame(width: 32)
                        row.disabled(true).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("\(track.name), \(track.artistNames)"))
                .accessibilityValue(selected ? Text("已选择") : Text("未选择"))
                .accessibilityIdentifier("select-download-\(track.id)")
            } else { row }
        }
        .background {
            if isLocateAnchor, let locateState {
                CurrentTrackAnchorBackground(state: locateState, trackID: track.id)
            }
        }
        .onAppear {
            if index == tracks.count - 1 { onLastTrackAppear?() }
        }
        .overlay(alignment: .bottom) {
            if (showsRowSeparators ?? (libraryLayout.usesPanel && (style == .likedMusic || style == .albumTrack))),
               hasFollowingRow(at: index) {
                MusicLibrarySeparator(
                    leadingInset: separatorLeadingInset + (selection == nil ? 0 : 32),
                    trailingInset: Theme.Layout.trackRowHorizontalInset)
            }
        }
        .modifier(TrackRowScrollIDModifier(id: scrollID))
    }

    private var separatorLeadingInset: CGFloat {
        if style == .albumTrack {
            return Theme.Layout.trackRowHorizontalInset + 28 + Theme.Spacing.control
        }
        #if os(iOS)
        return Theme.Layout.trackRowHorizontalInset + Theme.Layout.trackArtworkSize * Self.bodyFontMetrics.scaledValue(for: 1) + Theme.Spacing.control
        #else
        return 10 + 48 + 12
        #endif
    }

    private func hasFollowingRow(at index: Int) -> Bool {
        if let horizontalLayout {
            // A horizontal grid fills each column from top to bottom.
            let rows = max(1, horizontalLayout.rows)
            return index % rows < rows - 1 && index + 1 < tracks.count
        }
        return index + max(1, columns) < tracks.count
    }

}

// MARK: - Add to playlist

/// One window-level sheet for every song row. A `.sheet` on each row gives
/// dozens of on-screen rows their own presentation host.
@MainActor
final class AddToPlaylistPresenter: ObservableObject {
    static let shared = AddToPlaylistPresenter()
    @Published var track: Track?
}

struct AddToPlaylistPresentation: ViewModifier {
    @ObservedObject private var presenter = AddToPlaylistPresenter.shared

    func body(content: Content) -> some View {
        content.sheet(item: $presenter.track) { track in
            AddToPlaylistSheet(track: track)
        }
    }
}

struct AddToPlaylistSheet: View {
    let track: Track
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        sheetContent
            #if os(iOS)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #endif
    }

    @ViewBuilder
    private var sheetContent: some View {
        #if os(iOS)
        content.presentationBackground(Theme.barMaterial)
        #else
        content.background(Theme.barMaterial)
        #endif
    }

    private var content: some View {
        AddToPlaylistContent(track: track) { dismiss() }
            #if os(iOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #else
            .frame(width: 440, height: 540)
            #endif
    }
}
