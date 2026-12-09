import SwiftUI

/// Show the last resolved stream quality until the next stream resolves.
struct NowPlayingQualityControl: View {
    var onPopoverPresentationChanged: ((Bool) -> Void)? = nil

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var settings = SettingsManager.shared
    @State private var qualities: [AudioQualityOption] = []
    @State private var externalQualities: [AudioQualityOption] = []
    @State private var loading = false
    @State private var failed = false
    @State private var showQualityPopover = false

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the menu available without presenting the preference as fact.
        if player.audioQualityBadgeState == nil, player.currentTrack != nil {
            return String(localized: "音质")
        }
        switch player.audioQualityBadgeState {
        case .quality(let level):
            return AudioQuality(rawValue: level).map(qualityTitle) ?? String(localized: "音质")
        case .externalSource:
            return currentQuality.map(qualityTitle) ?? String(localized: "音质")
        case nil:
            return ""
        }
    }

    private func qualityTitle(_ quality: AudioQuality) -> String {
        account.provider(for: player.currentTrack?.id) == .qishui ? quality.displayName : AudioQualityOption.unifiedTitle(quality: quality)
    }

    private var badgeQuality: AudioQuality? {
        switch player.audioQualityBadgeState {
        case .quality(let level): return AudioQuality(rawValue: level)
        case .externalSource: return currentQuality
        case nil: return nil
        }
    }

    /// The track plays from another source, so the platform's tiers do not apply.
    private var playsExternalSource: Bool { player.unblockSource != nil }

    /// The serving source's own tiers once loaded; until then the served tier
    /// alone. The served tier always shows the stream actually playing.
    private var externalOptions: [AudioQualityOption] {
        var options = externalQualities
        if let currentQuality {
            let served = AudioQualityOption(quality: currentQuality, title: player.externalQualityTitle
                ?? AudioQualityOption.unifiedTitle(quality: currentQuality))
            if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                if player.externalQualityTitle != nil { options[index] = served }
            } else {
                options.append(served)
            }
        }
        return AudioQualityOption.unified(options)
    }

    private var options: [AudioQualityOption] {
        if playsExternalSource { return externalOptions }
        if account.provider(for: player.currentTrack?.id) == .qishui {
            var options = qualities
            if let currentQuality {
                let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == currentQuality ? $0 : nil }
                if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                    if let servedOption, options[index].title == currentQuality.displayName {
                        options[index] = servedOption
                    }
                } else {
                    options.append(servedOption ?? .init(quality: currentQuality, title: currentQuality.displayName))
                }
            }
            return options.sorted { (AudioQuality.allCases.firstIndex(of: $0.quality) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1.quality) ?? 0) }
        }
        return AudioQualityOption.unified(qualities)
    }

    var body: some View {
        Group {
            // Keep the trigger separate from the scrubber gesture.
            if !title.isEmpty { qualityMenu }
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(account.offlineScope):\(player.currentUnblockSourceID?.rawValue ?? "")") {
            await loadQualities()
        }
    }

    private var qualityMenu: some View {
        Button {
            showQualityPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if player.localAudioPlaybackKind == .downloaded {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                } else if player.localAudioPlaybackKind == .cached {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                } else if let badgeQuality,
                          [AudioQuality.lossless, .hires, .jyeffect, .sky, .jymaster].contains(badgeQuality) {
                    QualityWaveMark()
                        .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 11)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.70))
            .padding(.horizontal, 7)
            .frame(height: 21)
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(title.isEmpty || player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("选择当前歌曲音质")
        .accessibilityIdentifier("nowPlayingAudioQuality")
        .popover(isPresented: $showQualityPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            qualityPopoverContent
                .modifier(CompactQualityPopoverPresentation())
        }
        .onChange(of: showQualityPopover) { presented in
            onPopoverPresentationChanged?(presented)
        }
        .onDisappear {
            onPopoverPresentationChanged?(false)
        }
    }

    private func isOptionSelected(_ option: AudioQualityOption) -> Bool {
        if settings.alwaysHighestAudioQuality {
            return currentQuality == option.quality
        }
        return settings.audioQuality == option.quality
    }

    private var qualityPopoverContent: some View {
        VStack(alignment: .center, spacing: 2) {
            ForEach(options) { option in
                let selected = isOptionSelected(option)
                Button {
                    showQualityPopover = false
                    Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false) }
                } label: {
                    HStack(spacing: 0) {
                        Text(option.badgeText)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.88))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .frame(minWidth: 56)
                            .background {
                                if selected {
                                    Capsule()
                                        .fill(Color.white)
                                }
                            }
                            .overlay {
                                if !selected {
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
                                }
                            }
                        Spacer(minLength: 14)
                        if let sizeText = option.fileSizeText(duration: player.duration) {
                            Text(sizeText)
                                .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                                .monospacedDigit()
                                .multilineTextAlignment(.center)
                                .foregroundStyle(selected ? Color.white : Color.white.opacity(0.58))
                        }
                        Spacer(minLength: 14)
                        Image(systemName: "checkmark")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .frame(width: 16)
                            .opacity(selected ? 1 : 0)
                    }
                    .padding(.leading, 32)
                    .padding(.trailing, 24)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("正在获取音质…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
            }
            if failed && !playsExternalSource {
                Button {
                    Task { await loadQualities() }
                } label: {
                    Text("重新获取音质列表")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if !loading && options.isEmpty {
                Text("当前音源暂无可切换音质")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
            }
        }
        .padding(.vertical, 10)
        .frame(minWidth: 236)
        .preferredColorScheme(.dark)
    }

    @MainActor
    private func loadQualities() async {
        guard let track = player.currentTrack else { qualities = []; externalQualities = []; return }
        let id = track.id
        if let source = player.currentUnblockSourceID {
            externalQualities = []
            loading = true
            failed = false
            let result = await UnblockResolver.qualityOptions(for: track, source: source)
            guard !Task.isCancelled, player.currentTrack?.id == id,
                  player.currentUnblockSourceID == source else { return }
            externalQualities = result
            loading = false
            return
        }
        let scope = account.offlineScope
        qualities = []
        loading = true
        failed = false
        do {
            let result = try await NeteaseAPI.songAudioQualityOptions(id: id)
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            qualities = result
            loading = false
        } catch {
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            loading = false
            failed = true
        }
    }
}
/// Three flowing strokes identify lossless/high-resolution audio without a
private struct CompactQualityPopoverPresentation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
        }
    }
}

/// disclosure arrow. The mark remains crisp at the compact badge size.
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}
