import ActivityKit
import SwiftUI
import WidgetKit

@main
struct CodaLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        PlaybackLiveActivity()
    }
}

/// Playback "entry ticket": no widget URL anywhere, so a tap on any
/// surface opens the app by system default and lands wherever the user
/// left off.
struct PlaybackLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PlaybackActivityAttributes.self) { context in
            PlaybackLockScreenView(state: context.state)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    IslandIconView(size: 44, cornerRadius: 12)
                }
                DynamicIslandExpandedRegion(.center) {
                    PlaybackExpandedCenterView(state: context.state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    PlaybackProgressView(state: context.state)
                }
            } compactLeading: {
                IslandIconView(size: 24, cornerRadius: 7)
            } compactTrailing: {
                PlaybackArtworkView(jpeg: context.state.artworkJPEG, size: 24, cornerRadius: 5.5)
            } minimal: {
                IslandIconView(size: 24, cornerRadius: 7)
            }
        }
    }
}
