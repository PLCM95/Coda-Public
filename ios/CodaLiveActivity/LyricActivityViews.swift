import SwiftUI
import UIKit
import WidgetKit

/// Shared pieces for the lyric Live Activity surfaces. Every view carries
/// the `coda://nowplaying` widget URL so a tap anywhere on the island or
/// the lock-screen banner opens the player page.
enum LyricActivityLink {
    static let url = URL(string: "coda://nowplaying")!
}

struct LyricArtworkView: View {
    let jpeg: Data?
    var size: CGFloat

    var body: some View {
        Group {
            if let jpeg, let image = UIImage(data: jpeg) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(colors: [.blue, .purple],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.45, weight: .medium))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

struct LyricProgressView: View {
    let state: LyricActivityAttributes.ContentState

    var body: some View {
        if state.isPlaying, let start = state.progressStart, let end = state.progressEnd, end > start {
            ProgressView(timerInterval: start...end, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.linear)
        } else {
            ProgressView(value: min(max(state.progressFraction, 0), 1))
                .progressViewStyle(.linear)
        }
    }
}

/// Lock-screen banner.
struct LyricLockScreenView: View {
    let state: LyricActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            LyricArtworkView(jpeg: state.artworkJPEG, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.lyricLine)
                    .font(.headline)
                    .lineLimit(2)
                if let translation = state.translationLine {
                    Text(translation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text("\(state.songTitle) - \(state.artist)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                LyricProgressView(state: state)
            }
        }
        .padding(12)
        .widgetURL(LyricActivityLink.url)
    }
}

/// Dynamic Island expanded center: the lyric line over the song credit.
struct LyricExpandedCenterView: View {
    let state: LyricActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.lyricLine)
                .font(.headline)
                .lineLimit(2)
            if let translation = state.translationLine {
                Text(translation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text("\(state.songTitle) - \(state.artist)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(LyricActivityLink.url)
    }
}

struct LyricCompactTrailingView: View {
    let state: LyricActivityAttributes.ContentState

    var body: some View {
        Text(state.lyricLine)
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
            .widgetURL(LyricActivityLink.url)
    }
}
