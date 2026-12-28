import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The iPad queue shares the player's backdrop and replaces its lyric column.
/// There is no navigation container, sheet chrome, or separate background.
struct IOSInlinePlaybackQueueView: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @Environment(\.nowPlayingHeaderSpacing) private var headerSpacing
    @State private var rows: [InlineQueueItem] = []
    /// Bumped only by a successful jump-play selection, so natural
    /// advance, reordering, and removal never scroll the list.
    @State private var jumpScrollRequest = 0

    private static let topAnchorID = "inline-queue-top"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(alignment: .lastTextBaseline, spacing: Theme.Spacing.small) {
                Text("待播清单")
                    .font(Theme.Typography.sectionTitle.weight(.bold))
                Spacer(minLength: 8)
                Text("\(player.upcomingTracks.count) 首歌曲")
                    .font(Theme.Typography.secondary.weight(.medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(minHeight: 32, alignment: .center)
            .padding(.horizontal, flushPanelEdges ? 0 : Theme.Spacing.small)

            ScrollViewReader { proxy in
                List {
                    // Scroll target for jump-play: a static row identity the
                    // List knows even when the first track row is off-screen.
                    // defaultMinListRowHeight below keeps it 1pt tall.
                    Color.clear
                        .frame(height: 1)
                        .id(Self.topAnchorID)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                        .accessibilityHidden(true)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                        InlineQueueTrackRow(
                            track: item.track,
                            upcomingIndex: index,
                            canMoveUp: index > 0,
                            canMoveDown: index + 1 < rows.count,
                            onJump: { jumpToUpcoming(at: index, matching: item.track.id) },
                            onRemove: { player.removeUpcoming(at: index, matching: item.track.id) },
                            onMoveUp: { moveRow(at: index, to: index - 1) },
                            onMoveDown: { moveRow(at: index, to: index + 2) }
                        )
                            .listRowInsets(EdgeInsets(top: 7, leading: flushPanelEdges ? 0 : 8, bottom: 7, trailing: flushPanelEdges ? 0 : 8))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            #if os(iOS)
                            .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .background(QueueReorderCellAppearance())
                            #endif
                    }
                    .onMove { offsets, destination in
                        if player.moveUpcoming(from: offsets, to: destination, matching: rows.map { $0.track.id }) {
                            rows.move(fromOffsets: offsets, toOffset: destination)
                        } else {
                            reconcile(player.upcomingTracks)
                        }
                    }
                    if rows.isEmpty {
                        Text(player.currentTrack == nil ? "播放队列是空的" : "没有待播歌曲")
                            .font(Theme.Typography.body)
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(maxWidth: .infinity, minHeight: 140)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    PlaybackHandoffList()
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 1)
                #if os(iOS)
                .environment(\.editMode, .constant(.active))
                #endif
                .mask {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.025),
                        .init(color: .black, location: 0.91),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .onChange(of: jumpScrollRequest) { _ in
                    // Deferred a turn so the prefix rows the jump consumed
                    // are reconciled away before scrolling; landing on the
                    // anchor then shows the new current track's next song.
                    DispatchQueue.main.async {
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(Self.topAnchorID, anchor: .top)
                        }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, flushPanelEdges ? 0 : Theme.Layout.trackListInset)
        .padding(.top, titleTopPadding)
        .accessibilityIdentifier("inlinePlaybackQueue")
        .onAppear { reconcile(player.upcomingTracks) }
        .onChange(of: player.upcomingTracks) { reconcile($0) }
    }

    private var titleTopPadding: CGFloat {
        if let headerSpacing {
            return max(0, Theme.Spacing.component + Theme.Spacing.control - headerSpacing)
        }
        return flushPanelEdges ? 0 : Theme.Spacing.component
    }

    /// Keep a distinct identity per occurrence, including duplicate songs,
    /// so native drag reordering moves the same row throughout the gesture.
    private func reconcile(_ tracks: [Track]) {
        var available = Dictionary(grouping: rows, by: { $0.track.id })
        rows = tracks.map { track in
            if var matches = available[track.id], !matches.isEmpty {
                var item = matches.removeFirst()
                available[track.id] = matches
                item.track = track
                return item
            }
            return InlineQueueItem(track: track)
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

    private func moveRow(at index: Int, to destination: Int) {
        let offsets = IndexSet(integer: index)
        if player.moveUpcoming(from: offsets, to: destination, matching: rows.map { $0.track.id }) {
            withAnimation(.easeInOut(duration: 0.2)) {
                rows.move(fromOffsets: offsets, toOffset: destination)
            }
        }
    }
}

private struct InlineQueueTrackRow: View {
    let track: Track
    let upcomingIndex: Int
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onJump: () -> Void
    let onRemove: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, upcomingIndex: Int, canMoveUp: Bool, canMoveDown: Bool,
         onJump: @escaping () -> Void, onRemove: @escaping () -> Void,
         onMoveUp: @escaping () -> Void, onMoveDown: @escaping () -> Void) {
        self.track = track
        self.upcomingIndex = upcomingIndex
        self.canMoveUp = canMoveUp
        self.canMoveDown = canMoveDown
        self.onJump = onJump
        self.onRemove = onRemove
        self.onMoveUp = onMoveUp
        self.onMoveDown = onMoveDown
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var needsNetwork: Bool { downloadState.needsNetwork }

    var body: some View {
        Button {
            guard !needsNetwork else { return }
            onJump()
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(144), animated: false)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(track.name)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(.white.opacity(0.95))
                    Text(track.artistNames)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.white.opacity(0.55))
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(needsNetwork ? 0.38 : 1)
        .saturation(needsNetwork ? 0.25 : 1)
        .disabled(needsNetwork)
        .allowsHitTesting(!needsNetwork)
        .contextMenu {
            Button(role: .destructive, action: onRemove) {
                Label("从待播清单移除", systemImage: "minus.circle")
            }
        }
        .accessibilityAction(named: Text("上移")) {
            if canMoveUp { onMoveUp() }
        }
        .accessibilityAction(named: Text("下移")) {
            if canMoveDown { onMoveDown() }
        }
    }
}

private struct InlineQueueItem: Identifiable {
    let id = UUID()
    var track: Track
}

#if os(iOS)
/// Replaces UIKit's default opaque dark-gray sharp-cornered lift/reorder cell
/// backdrop inside `List` with a soft translucent rounded pill that blends
/// naturally with the Now Playing artwork background.
private struct QueueReorderCellAppearance: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ uiView: ProbeView, context: Context) { uiView.configureCellIfNeeded() }

    final class ProbeView: UIView {
        private weak var configuredCell: UICollectionViewCell?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            configureCellIfNeeded()
        }

        func configureCellIfNeeded() {
            var current: UIView? = superview
            while let view = current {
                if let cell = view as? UICollectionViewCell {
                    guard configuredCell !== cell else { return }
                    configuredCell = cell
                    cell.backgroundColor = .clear
                    cell.layer.cornerRadius = 12
                    cell.layer.cornerCurve = .continuous
                    cell.clipsToBounds = true
                    cell.configurationUpdateHandler = { cell, state in
                        var bg = UIBackgroundConfiguration.clear()
                        bg.cornerRadius = 12
                        if state.isReordering || state.isSwiped {
                            bg.backgroundColor = UIColor.white.withAlphaComponent(0.16)
                        } else {
                            bg.backgroundColor = .clear
                        }
                        cell.backgroundConfiguration = bg
                    }
                    return
                }
                current = view.superview
            }
        }
    }
}
#endif
