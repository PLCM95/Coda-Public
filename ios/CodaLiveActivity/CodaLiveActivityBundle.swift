import ActivityKit
import SwiftUI
import WidgetKit

@main
struct CodaLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        LyricLiveActivity()
    }
}

struct LyricLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyricActivityAttributes.self) { context in
            LyricLockScreenView(state: context.state)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LyricArtworkView(jpeg: context.state.artworkJPEG, size: 44)
                        .widgetURL(LyricActivityLink.url)
                }
                DynamicIslandExpandedRegion(.center) {
                    LyricExpandedCenterView(state: context.state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LyricProgressView(state: context.state)
                        .widgetURL(LyricActivityLink.url)
                }
            } compactLeading: {
                LyricArtworkView(jpeg: context.state.artworkJPEG, size: 24)
                    .widgetURL(LyricActivityLink.url)
            } compactTrailing: {
                LyricCompactTrailingView(state: context.state)
            } minimal: {
                LyricArtworkView(jpeg: context.state.artworkJPEG, size: 24)
                    .widgetURL(LyricActivityLink.url)
            }
        }
    }
}
