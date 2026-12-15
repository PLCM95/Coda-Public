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

/// Lock-screen banner: a compact control strip, not a song card — the
/// Now Playing card above it already shows title and artwork. Left: the
/// serving source and quality in small type. Right: lyrics, playback
/// mode and favorite buttons. Tapping anywhere else opens the app by
/// system default (no widget URL on the banner itself); the 词 button
/// deep-links to the lyrics page.
struct PlaybackLockScreenView: View {
    let state: PlaybackActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("当前音源")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(sourceLine)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            lyricsButton
            modeButton
            favoriteButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var sourceLine: String {
        if let quality = state.qualityLabel, !quality.isEmpty {
            return "\(state.sourceLabel) · \(quality)"
        }
        return state.sourceLabel
    }

    private var lyricsButton: some View {
        Link(destination: URL(string: "coda://lyrics")!) {
            Text("词")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.secondary.opacity(0.25)))
        }
    }

    @ViewBuilder
    private var modeButton: some View {
        if #available(iOS 17.0, *) {
            Button(intent: CyclePlaybackModeIntent()) { modeIcon }
                .buttonStyle(.plain)
        } else {
            modeIcon
        }
    }

    private var modeIcon: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: modeSymbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(state.mode == "sequential" ? Color.secondary : Color.primary)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.secondary.opacity(0.25)))
            if state.mode == "playlist" {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 8, height: 8)
                    .offset(x: -2, y: 2)
            }
        }
    }

    private var modeSymbol: String {
        switch state.mode {
        case "shuffle": return "shuffle"
        case "single": return "repeat.1"
        default: return "repeat"
        }
    }

    @ViewBuilder
    private var favoriteButton: some View {
        if #available(iOS 17.0, *) {
            Button(intent: ToggleFavoriteIntent()) { favoriteIcon }
                .buttonStyle(.plain)
        } else {
            favoriteIcon
        }
    }

    private var favoriteIcon: some View {
        Image(systemName: state.isFavorite ? "heart.fill" : "heart")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(state.isFavorite ? Color.red : Color.primary)
            .frame(width: 44, height: 44)
            .background(Circle().fill(Color.secondary.opacity(0.25)))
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
