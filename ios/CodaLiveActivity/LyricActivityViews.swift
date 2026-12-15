import SwiftUI
import UIKit
import WidgetKit

/// Shared pieces for the playback Live Activity surfaces. The activity is
/// an entry ticket back into the app: song identity, artwork and progress
/// only — no lyrics, and no widget URL, so a tap anywhere opens the app
/// by system default.

/// The app icon, from the extension's asset catalog. The catalog carries
/// light and dark appearances, so the system picks the variant matching
/// the current appearance automatically.
struct IslandIconView: View {
    var size: CGFloat
    var cornerRadius: CGFloat

    var body: some View {
        Image("IslandIcon")
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct PlaybackArtworkView: View {
    let jpeg: Data?
    var size: CGFloat
    var cornerRadius: CGFloat

    var body: some View {
        Group {
            if let jpeg, let image = UIImage(data: jpeg) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                IslandIconView(size: size, cornerRadius: cornerRadius)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct PlaybackProgressView: View {
    let state: PlaybackActivityAttributes.ContentState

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
struct PlaybackLockScreenView: View {
    let state: PlaybackActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            PlaybackArtworkView(jpeg: state.artworkJPEG, size: 48, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.songTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text(state.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                PlaybackProgressView(state: state)
            }
        }
        .padding(12)
    }
}

/// Dynamic Island expanded center: the song title over the artist.
struct PlaybackExpandedCenterView: View {
    let state: PlaybackActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.songTitle)
                .font(.headline)
                .lineLimit(1)
            Text(state.artist)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
