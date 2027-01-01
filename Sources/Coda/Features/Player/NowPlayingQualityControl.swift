import SwiftUI
import Combine

/// Show the last resolved stream quality until the next stream resolves.
struct NowPlayingQualityControl: View {
    /// The overlay slot the badge is centred in at the row's bottom edge.
    static let slotSize = CGSize(width: 148, height: 24)

    var onPopoverPresentationChanged: ((Bool) -> Void)? = nil

    private enum PopoverPage: Equatable { case quality, sources }

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var autoMix = PlayerService.shared.autoMixStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    @StateObject private var sourceProbe = InlineSourceProbeModel()
    @State private var qualities: [AudioQualityOption] = []
    @State private var externalQualities: [AudioQualityOption] = []
    @State private var loading = false
    @State private var failed = false
    @State private var showQualityPopover = false
    @State private var popoverPage: PopoverPage = .quality
    @State private var cachedQualities: Set<AudioQuality> = []
    @State private var downloadedQualities: Set<AudioQuality> = []
    @State private var cachedQualityOptions: [AudioQualityOption] = []
    @State private var qualityLoadTask: Task<Void, Never>?
    @State private var capProbeTask: Task<Void, Never>?
    @State private var probedCapKey: String?

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    /// The one tier every quality surface reads: the stream actually
    /// playing (`servedQuality`), falling back to the badge's last resolved
    /// tier only while no served tier is known. Capsule, popover check and
    /// the white selected badge all derive from this, so they cannot point
    /// at different tiers when one of the player's fields lags the switch.
    private var displayedQuality: AudioQuality? {
        if let currentQuality { return currentQuality }
        if case .quality(let level)? = player.audioQualityBadgeState {
            return AudioQuality(rawValue: level)
        }
        return nil
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the menu available without presenting the preference as fact.
        if let displayedQuality { return qualityTitle(displayedQuality) }
        return player.currentTrack != nil ? String(localized: "音质") : ""
    }

    private func qualityTitle(_ quality: AudioQuality) -> String {
        AudioQualityOption(quality: quality, title: "").badgeText
    }

    private var badgeQuality: AudioQuality? { displayedQuality }

    /// The track plays from another source, so the platform's tiers do not apply.
    private var playsExternalSource: Bool { player.externalSource != nil }

    private var activeCustomSourceID: String? {
        if let pinned = player.pinnedSource, pinned.trackID == player.currentTrack?.id {
            return pinned.pin.sourceID
        }
        if let name = player.externalSource, !name.isEmpty {
            if let matched = customSources.enabledSources.first(where: { $0.name == name }) {
                return matched.id
            }
            if let matched = customSources.sources.first(where: { $0.name == name }) {
                return matched.id
            }
        }
        return nil
    }

    private var activeExternalPlatformSourceID: AudioSourceID? {
        if let source = player.currentExternalSourceID, source != .custom {
            return source
        }
        guard activeCustomSourceID == nil, let name = player.externalSource, !name.isEmpty else { return nil }
        return MusicProvider.allCases
            .compactMap(AudioSourceID.init(platform:))
            .first { $0.displayName == name }
    }

    private var isLoadingQualities: Bool {
        if loading { return true }
        if let sourceID = activeCustomSourceID {
            return sourceProbe.isLoading(sourceID: sourceID)
        }
        return false
    }

    /// The serving source's own tiers once loaded; until then the served tier
    /// alone. The served tier always shows the stream actually playing.
    private var externalOptions: [AudioQualityOption] {
        var options = externalQualities
        if let sourceID = activeCustomSourceID {
            let probed = sourceProbe.optionsAndPins(for: sourceID).options
            if !probed.isEmpty {
                options = probed
            }
        }
        if let currentQuality {
            let served = AudioQualityOption(quality: currentQuality, title: player.externalQualityTitle
                ?? AudioQualityOption.unifiedTitle(quality: currentQuality))
            if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                if player.externalQualityTitle != nil && options[index].byteCount == nil {
                    options[index] = served
                }
            } else {
                options.append(served)
            }
        }
        return AudioQualityOption.unified(options)
    }

    private var options: [AudioQualityOption] {
        var base: [AudioQualityOption]
        if playsExternalSource {
            base = externalOptions
        } else if account.provider(for: player.currentTrack?.id) == .qishui {
            var qishuiOptions = qualities
            if let currentQuality {
                let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == currentQuality ? $0 : nil }
                if let index = qishuiOptions.firstIndex(where: { $0.quality == currentQuality }) {
                    if let servedOption, qishuiOptions[index].title == currentQuality.displayName {
                        qishuiOptions[index] = servedOption
                    }
                } else {
                    qishuiOptions.append(servedOption ?? .init(quality: currentQuality, title: currentQuality.displayName))
                }
            }
            base = qishuiOptions.sorted { (AudioQuality.allCases.firstIndex(of: $0.quality) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1.quality) ?? 0) }
        } else {
            base = AudioQualityOption.unified(qualities)
        }
        let existing = Set(base.map(\.quality))
        let missingCached = cachedQualityOptions.filter { !existing.contains($0.quality) }
        if !missingCached.isEmpty {
            base = AudioQualityOption.unified(base + missingCached)
        }
        // The playing tier always has a row to carry the check, even when
        // the source's list (or a stale cache list) does not name it.
        if let displayedQuality,
           !base.contains(where: { AudioQualityOption.sameBadge($0.quality, displayedQuality) }) {
            base.append(AudioQualityOption(
                quality: displayedQuality,
                title: AudioQualityOption.unifiedTitle(quality: displayedQuality)))
        }
        // One row per badge: higher/exhigh both read 高品质 and must not
        // show as two rows distinguished only by size.
        return AudioQualityOption.mergedForPopover(base)
    }

    var body: some View {
        ZStack {
            if autoMix.isActive {
                AutoMixStatusPill(status: autoMix)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else if !title.isEmpty {
                // Keep the trigger separate from the scrubber gesture.
                qualityMenu
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: autoMix.isActive)
        .task(id: "\(player.currentTrack?.id ?? 0):\(account.offlineScope):\(player.currentExternalSourceID?.rawValue ?? ""):\(player.pinnedSource?.pin.sourceID ?? "")") {
            await loadQualities()
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(player.servedQuality ?? ""):\(String(describing: player.localAudioPlaybackKind)):\(player.currentExternalSourceID?.rawValue ?? ""):\(downloads.isDownloaded(trackID: player.currentTrack?.id ?? 0)):\(downloads.offlineTracks.count)") {
            await loadCachedQualities()
        }
    }

    private var isCurrentTrackDownloaded: Bool {
        if player.localAudioPlaybackKind == .downloaded { return true }
        if let displayedQuality,
           downloadedQualities.contains(where: { AudioQualityOption.sameBadge($0, displayedQuality) }) { return true }
        if let trackID = player.currentTrack?.id, downloads.isDownloaded(trackID: trackID) { return true }
        return false
    }

    private var qualityMenu: some View {
        Button {
            showQualityPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if isCurrentTrackDownloaded {
                    Image(systemName: "arrow.down.circle.fill")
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
            .contentShape(Capsule())
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(.plain)
        .disabled(title.isEmpty || player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("选择当前歌曲音质")
        .accessibilityIdentifier("nowPlayingAudioQuality")
        .popover(isPresented: $showQualityPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            Group {
                switch popoverPage {
                case .quality:
                    qualityPopoverContent
                case .sources:
                    sourceSwitchPopoverContent
                }
            }
            .preferredColorScheme(.dark)
            .modifier(CompactQualityPopoverPresentation())
        }
        .onChange(of: showQualityPopover) { presented in
            onPopoverPresentationChanged?(presented)
            if presented {
                Task { await loadCachedQualities() }
                if let track = player.currentTrack, let sourceID = activeCustomSourceID {
                    sourceProbe.probeSourceIfNeeded(track: track, sourceID: sourceID, force: true)
                } else {
                    refreshQualities(clearExisting: false)
                }
            } else {
                popoverPage = .quality
            }
        }
        .onChange(of: player.currentTrack?.id) { _ in
            qualityLoadTask?.cancel()
            capProbeTask?.cancel()
            probedCapKey = nil
            popoverPage = .quality
            sourceProbe.reset()
        }
        .onChange(of: settings.playbackSourceMode) { _ in
            sourceProbe.reset()
        }
        .onDisappear {
            qualityLoadTask?.cancel()
            capProbeTask?.cancel()
            onPopoverPresentationChanged?(false)
            sourceProbe.reset()
        }
    }

    /// Checked only for the tier actually playing, by badge so a merged
    /// 高品质 row stays checked whether `higher` or `exhigh` is serving.
    /// The playback preference is not a selection: with no known served
    /// tier nothing is checked, matching the capsule's plain 音质.
    private func isOptionSelected(_ option: AudioQualityOption) -> Bool {
        guard let displayedQuality else { return false }
        return AudioQualityOption.sameBadge(displayedQuality, option.quality)
    }

    /// A local copy of any tier sharing this row's badge counts for the row.
    private func hasLocalCopy(_ qualities: Set<AudioQuality>, for option: AudioQualityOption) -> Bool {
        qualities.contains { AudioQualityOption.sameBadge($0, option.quality) }
    }

    private var currentSourceHeader: (icon: String?, text: String)? {
        guard let track = player.currentTrack else { return nil }
        if player.playsDownloadedCopy {
            return ("arrow.down.circle.fill", String(localized: "已下载文件"))
        }
        if player.currentExternalSourceID == .custom,
           let pinned = player.pinnedSource, pinned.trackID == track.id {
            return (nil, String(localized: "\(pinned.pin.sourceName) · 音源"))
        }
        if let source = activeExternalPlatformSourceID {
            return ("checkmark.seal.fill", source.displayName)
        }
        if let name = player.externalSource, !name.isEmpty {
            return (nil, String(localized: "\(name) · 音源"))
        }
        if let source = player.currentExternalSourceID {
            return (nil, String(localized: "\(source.displayName) · 音源"))
        }
        return ("checkmark.seal.fill", track.provider.name)
    }

    private var qualityPopoverContent: some View {
        VStack(alignment: .center, spacing: 2) {
            if let header = currentSourceHeader {
                HStack(spacing: 5) {
                    if let icon = header.icon {
                        Image(systemName: icon)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    Text(header.text)
                        .font(.system(size: 12.5, weight: .regular))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 18)
                .padding(.top, 2)
                .padding(.bottom, 6)
                Divider()
                    .overlay(Color.white.opacity(0.14))
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
            }
            ForEach(options) { option in
                let selected = isOptionSelected(option)
                let isDownloaded = hasLocalCopy(downloadedQualities, for: option)
                let isLocallyAvailable = hasLocalCopy(cachedQualities, for: option) || isDownloaded
                let qualityCap: AudioQuality? = {
                    guard let trackID = player.currentTrack?.id,
                          activeCustomSourceID == nil,
                          player.currentExternalSourceID != .custom else { return nil }
                    return player.officialQualityCap(for: trackID, sourceID: activeExternalPlatformSourceID)
                }()
                // The playing tier is never locked, whatever a stale cap says.
                let isUnpermitted = !selected && !isLocallyAvailable && qualityCap.map {
                    DownloadSourceSearch.rank(option.quality) > DownloadSourceSearch.rank($0)
                } == true
                Button {
                    showQualityPopover = false
                    if isLocallyAvailable {
                        Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false, persistPreference: false) }
                    } else if let sourceID = activeCustomSourceID,
                              // A merged 高品质 row may stand for the sibling
                              // tier the source actually pinned.
                              let pin = {
                                  let pins = sourceProbe.optionsAndPins(for: sourceID).pins
                                  return pins[option.quality]
                                    ?? pins.first(where: { AudioQualityOption.sameBadge($0.key, option.quality) })?.value
                              }() {
                        Task { await player.switchSource(to: .custom(pin)) }
                    } else {
                        Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false, persistPreference: false) }
                    }
                } label: {
                    HStack(spacing: 0) {
                        // White fill means selected — the same state as the
                        // checkmark and the capsule. A local copy is only
                        // the small dot on the badge's corner, so a cached
                        // tier never reads as the playing one.
                        Text(option.badgeText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(minWidth: 64)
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
                            .overlay(alignment: .topTrailing) {
                                if isLocallyAvailable {
                                    Circle()
                                        .fill(selected ? Color.black.opacity(0.85) : Color.white)
                                        .frame(width: 5, height: 5)
                                        .offset(x: 1, y: -1)
                                }
                            }
                        Spacer(minLength: 10)
                        if let sizeText = option.fileSizeText(duration: player.duration) {
                            Text(sizeText)
                                .font(.system(size: 15, weight: selected ? .medium : .regular))
                                .monospacedDigit()
                                .multilineTextAlignment(.center)
                                .foregroundStyle(selected ? Color.white : Color.white.opacity(0.62))
                        }
                        Spacer(minLength: 10)
                        Group {
                            if isUnpermitted {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.45))
                            } else if selected {
                                // The check always marks the playing tier,
                                // even when that tier is also downloaded
                                // (the badge dot carries the local copy).
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.white)
                            } else if isDownloaded {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .opacity(0.55)
                            } else {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .opacity(0)
                            }
                        }
                        .frame(width: 18)
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 16)
                    .padding(.vertical, 9)
                    .opacity(isUnpermitted ? 0.38 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isUnpermitted)
                .accessibilityLabel(option.badgeText)
                .accessibilityValue(
                    [selected ? String(localized: "当前音质") : nil,
                     isDownloaded ? String(localized: "已下载")
                        : isLocallyAvailable ? String(localized: "已缓存") : nil]
                        .compactMap { $0 }.joined(separator: "，"))
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
            if isLoadingQualities {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("正在获取音质…")
                        .font(.system(size: 14.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            if failed && !playsExternalSource {
                Button {
                    Task { await loadQualities() }
                } label: {
                    Text("重新获取音质列表")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if !isLoadingQualities && options.isEmpty {
                Text("当前音源暂无可切换音质")
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            if let track = player.currentTrack, canSwitchSource(for: track) {
                Divider()
                    .overlay(Color.white.opacity(0.16))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        popoverPage = .sources
                    }
                    sourceProbe.probeIfNeeded(
                        track: track,
                        mode: settings.playbackSourceMode,
                        currentOfficialQuality: isPlayingOfficial ? currentQuality : nil,
                        currentExternalPlatform: activeExternalPlatformSourceID.map { ($0, currentQuality) }
                    )
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .medium))
                        Text("切换音源")
                            .font(.system(size: 14.5, weight: .medium))
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("playbackSourcePicker")
            }
        }
        .padding(.vertical, 10)
        .frame(width: 236)
    }

    // MARK: - Inline source switcher (secondary popover page)

    private var sourceSwitchPopoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        popoverPage = .quality
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.82))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Text("切换音源")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))

                Spacer(minLength: 4)

                Button {
                    if let track = player.currentTrack {
                        sourceProbe.probeIfNeeded(
                            track: track,
                            mode: settings.playbackSourceMode,
                            currentOfficialQuality: isPlayingOfficial ? currentQuality : nil,
                            currentExternalPlatform: activeExternalPlatformSourceID.map { ($0, currentQuality) },
                            force: true
                        )
                    }
                } label: {
                    Group {
                        if sourceProbe.isAnyLoading {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.76))
                        }
                    }
                    .frame(width: 28, height: 24, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sourceProbe.isAnyLoading)
                .accessibilityLabel("重新查询音源")
            }
            .padding(.horizontal, 18)
            .padding(.top, 2)
            .padding(.bottom, 6)

            Divider()
                .overlay(Color.white.opacity(0.14))
                .padding(.horizontal, 18)
                .padding(.bottom, 4)

            if let track = player.currentTrack {
                let entries = sourceProbe.sortedEntries(for: settings.playbackSourceMode)
                if entries.count > 6 {
                    ScrollView {
                        sourceEntriesList(entries, track: track)
                    }
                    .frame(maxHeight: 300)
                } else {
                    sourceEntriesList(entries, track: track)
                }
            }
        }
        .padding(.vertical, 10)
        .frame(width: 236)
    }

    private func sourceEntriesList(_ entries: [InlineSourceProbeModel.Entry], track: Track) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(entries) { entry in
                switch entry {
                case .official:
                    officialSourceRow(track: track)
                case .platform(let probe):
                    platformSourceRow(probe)
                case .custom(let source):
                    customSourceRow(source)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: entries.map(\.id))
    }

    private var isPlayingOfficial: Bool {
        player.currentExternalSourceID == nil
            && (player.externalSource?.isEmpty ?? true)
            && !player.playsDownloadedCopy
    }

    private func canSwitchSource(for track: Track) -> Bool {
        let hasOtherOfficial = AggregateMode.shared.browsingProviders.contains(where: { $0 != track.provider })
            || !PluginManager.shared.foreignAudioSources.isEmpty
        switch settings.playbackSourceMode {
        case .auto:
            return customSources.hasEnabledSources || hasOtherOfficial
        case .official:
            return hasOtherOfficial || !isPlayingOfficial
        case .custom:
            return customSources.enabledSources.count > 1
                || (customSources.hasEnabledSources && player.currentExternalSourceID != .custom)
        }
    }

    private func isPlayingCustomSource(_ source: DownloadSourceSearch.Source) -> Bool {
        if let pinned = player.pinnedSource, pinned.trackID == player.currentTrack?.id {
            return pinned.pin.sourceID == source.id
        }
        if let name = player.externalSource, !name.isEmpty {
            return name == source.name
        }
        return false
    }

    private func officialSourceRow(track: Track) -> some View {
        let isCurrent = isPlayingOfficial
        let availability = sourceProbe.officialState
        let isAvailable: Bool
        let isChecking: Bool
        let trailingText: String?
        let targetQuality: AudioQuality?
        switch availability {
        case .idle, .checking:
            isAvailable = false
            isChecking = true
            trailingText = nil
            targetQuality = nil
        case .available(let quality):
            isAvailable = true
            isChecking = false
            trailingText = AudioQualityOption.unifiedTitle(quality: quality)
            targetQuality = quality
        case .unavailable(let reason):
            isAvailable = false
            isChecking = false
            trailingText = reason
            targetQuality = nil
        }

        return Button {
            guard let targetQuality else { return }
            showQualityPopover = false
            if !isCurrent {
                let cachedData = sourceProbe.officialSongData
                Task { await player.switchSource(to: .official(targetQuality), prefetchedOfficial: cachedData) }
            }
        } label: {
            sourcePopoverRowLabel(
                icon: "checkmark.seal.fill",
                title: track.provider.name,
                trailingText: trailingText,
                isLoading: isChecking,
                isAvailable: isAvailable,
                isCurrent: isCurrent
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable || player.isSwitchingAudioQuality)
    }

    private func platformSourceRow(_ probe: InlineSourceProbeModel.PlatformProbe) -> some View {
        let isCurrent = activeExternalPlatformSourceID == probe.sourceID && !player.playsDownloadedCopy
        let isAvailable: Bool
        let isChecking: Bool
        let trailingText: String?
        let targetQuality: AudioQuality?
        switch probe.state {
        case .idle, .checking:
            isAvailable = false
            isChecking = true
            trailingText = nil
            targetQuality = nil
        case .available(let quality):
            isAvailable = true
            isChecking = false
            trailingText = AudioQualityOption.unifiedTitle(quality: quality)
            targetQuality = quality
        case .unavailable(let reason):
            isAvailable = false
            isChecking = false
            trailingText = reason
            targetQuality = nil
        }

        return Button {
            guard let targetQuality else { return }
            showQualityPopover = false
            if !isCurrent {
                let cachedStream = probe.stream
                Task { await player.switchSource(to: .platform(probe.sourceID, targetQuality), prefetchedStream: cachedStream) }
            }
        } label: {
            sourcePopoverRowLabel(
                icon: "checkmark.seal.fill",
                title: probe.name,
                trailingText: trailingText,
                isLoading: isChecking,
                isAvailable: isAvailable,
                isCurrent: isCurrent
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable || player.isSwitchingAudioQuality)
    }

    private func customSourceRow(_ source: DownloadSourceSearch.Source) -> some View {
        let isCurrent = isPlayingCustomSource(source)
        let isAvailable = source.foundCount > 0
        let trailingText: String?
        if source.foundCount > 0 {
            trailingText = String(localized: "\(source.foundCount) 个可用")
        } else if source.isLoading || !source.hasStarted {
            trailingText = nil
        } else {
            trailingText = String(localized: "暂无可用")
        }

        return Button {
            guard let pin = sourceProbe.preferredPin(for: source, preferredQuality: settings.preferredPlaybackQuality) else {
                return
            }
            showQualityPopover = false
            if !isCurrent {
                Task { await player.switchSource(to: .custom(pin)) }
            }
        } label: {
            sourcePopoverRowLabel(
                icon: nil,
                title: source.name,
                trailingText: trailingText,
                isLoading: source.isLoading,
                isAvailable: isAvailable,
                isCurrent: isCurrent
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable || player.isSwitchingAudioQuality)
    }

    private func sourcePopoverRowLabel(
        icon: String?,
        title: String,
        trailingText: String?,
        isLoading: Bool,
        isAvailable: Bool,
        isCurrent: Bool
    ) -> some View {
        let dimmed = !isAvailable && !isLoading
        return HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(dimmed ? Color.white.opacity(0.38) : Color.white.opacity(0.88))
                }
                Text(title)
                    .font(.system(size: 15.5, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(dimmed ? Color.white.opacity(0.42) : Color.white.opacity(0.95))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if let trailingText, !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.system(size: 13.5, weight: isCurrent ? .medium : .regular))
                        .foregroundStyle(dimmed ? Color.white.opacity(0.38) : Color.white.opacity(0.65))
                        .lineLimit(1)
                }
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    @MainActor
    private func refreshQualities(clearExisting: Bool) {
        qualityLoadTask?.cancel()
        qualityLoadTask = Task { @MainActor in
            await loadQualities(clearExisting: clearExisting)
        }
    }

    @MainActor
    private func loadQualities(clearExisting: Bool = true) async {
        guard let track = player.currentTrack else { qualities = []; externalQualities = []; return }
        let id = track.id
        if let sourceID = activeCustomSourceID {
            externalQualities = []
            loading = false
            failed = false
            sourceProbe.attachSearchIfNeeded(track: track)
            if showQualityPopover {
                sourceProbe.probeSourceIfNeeded(track: track, sourceID: sourceID, force: true)
            }
            return
        }
        if let source = activeExternalPlatformSourceID {
            if clearExisting { externalQualities = [] }
            loading = true
            failed = false
            let result = (try? await AudioSourceResolver.qualityOptions(for: track, source: source)) ?? []
            guard !Task.isCancelled, player.currentTrack?.id == id,
                  activeExternalPlatformSourceID == source else { return }
            externalQualities = result
            loading = false
            if showQualityPopover {
                probeOfficialQualityCapIfNeeded(for: track, sourceID: source, options: result)
            }
            return
        }
        if player.currentExternalSourceID == .custom {
            externalQualities = []
            loading = false
            failed = false
            return
        }
        let scope = account.offlineScope
        if clearExisting {
            qualities = []
            if playsExternalSource { externalQualities = [] }
        }
        loading = true
        failed = false
        if let platformSong = track.platformSong {
            _ = try? PlatformCatalogStore.shared.register(platformSong)
        }
        do {
            let result = try await MusicLibrary.songAudioQualityOptions(id: id)
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            if playsExternalSource {
                externalQualities = result
            } else {
                qualities = result
            }
            loading = false
            if showQualityPopover, !playsExternalSource {
                probeOfficialQualityCapIfNeeded(for: track, sourceID: nil, options: result)
            }
        } catch {
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            loading = false
            failed = true
        }
    }

    /// Probes the highest listed tier once in the background when opening the
    /// quality popover on an official source so unpermitted tiers lock immediately
    /// without requiring the user to tap them first.
    @MainActor
    private func probeOfficialQualityCapIfNeeded(
        for track: Track,
        sourceID: AudioSourceID?,
        options: [AudioQualityOption]
    ) {
        guard DownloadManager.shared.network.connected else { return }
        let key = "\(account.offlineScope ?? "anon"):\(track.id):\(sourceID?.rawValue ?? "own")"
        guard probedCapKey != key, player.officialQualityCap(for: track.id, sourceID: sourceID) == nil else { return }
        guard let highest = options.max(by: {
            DownloadSourceSearch.rank($0.quality) < DownloadSourceSearch.rank($1.quality)
        }) else { return }
        let current = currentQuality
        if let current, DownloadSourceSearch.rank(current) >= DownloadSourceSearch.rank(highest.quality) {
            probedCapKey = key
            return
        }
        probedCapKey = key
        let trackID = track.id
        let isTrial = player.isTrial
        capProbeTask?.cancel()
        capProbeTask = Task { @MainActor in
            if let sourceID {
                let resolution = await AudioSourceResolver.resolve(track, source: sourceID, quality: highest.quality)
                guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
                if let actual = resolution.source?.quality {
                    if DownloadSourceSearch.rank(actual) < DownloadSourceSearch.rank(highest.quality) {
                        player.recordOfficialQualityCap(actual, for: trackID, sourceID: sourceID)
                    }
                } else if !isTrial, let current {
                    player.recordOfficialQualityCap(current, for: trackID, sourceID: sourceID)
                }
            } else {
                let data = try? await MusicLibrary.preferredSongURL(
                    id: trackID, quality: highest.quality, alwaysHighest: true)
                guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
                if let data, data.freeTrialInfo == nil,
                   let raw = data.url, track.playbackURL(raw) != nil,
                   let actual = data.resolvedAudioQuality ?? data.level.flatMap(AudioQuality.init(rawValue:)) {
                    if DownloadSourceSearch.rank(actual) < DownloadSourceSearch.rank(highest.quality) {
                        player.recordOfficialQualityCap(actual, for: trackID, sourceID: nil)
                    }
                } else if !isTrial, let current {
                    player.recordOfficialQualityCap(current, for: trackID, sourceID: nil)
                }
            }
        }
    }

    @MainActor
    private func loadCachedQualities() async {
        guard let track = player.currentTrack else {
            cachedQualities = []
            downloadedQualities = []
            cachedQualityOptions = []
            return
        }
        let id = track.id
        var cachedSet: Set<AudioQuality> = []
        var downloadedSet: Set<AudioQuality> = []
        if SettingsManager.shared.enableAudioCache,
           let cached = try? await AudioCache.shared.cachedQualities(for: id) {
            cachedSet.formUnion(cached)
        }
        if let records = try? await OfflineStore.shared.availableRecords(accountScope: DownloadManager.scope, trackID: id) {
            for record in records where !record.retainedBy.isEmpty {
                if let q = AudioQuality(rawValue: record.descriptor.identity.quality) {
                    downloadedSet.insert(q)
                }
            }
        }
        guard !Task.isCancelled, player.currentTrack?.id == id else { return }
        cachedQualities = cachedSet
        downloadedQualities = downloadedSet
        cachedQualityOptions = cachedSet.union(downloadedSet)
            .sorted { (AudioQuality.allCases.firstIndex(of: $0) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1) ?? 0) }
            .map { AudioQualityOption(quality: $0, title: qualityTitle($0)) }
    }
}
/// Three flowing strokes identify lossless/high-resolution audio without a
private struct CompactQualityPopoverPresentation: ViewModifier {
    func body(content: Content) -> some View {
        content.presentationCompactAdaptation(.popover)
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

/// Probes official and enabled custom sources inline inside the audio quality
/// popover, caching results per track until track change or manual refresh.
@MainActor
private final class InlineSourceProbeModel: ObservableObject {
    enum OfficialAvailability: Equatable, Sendable {
        case idle
        case checking
        case available(AudioQuality)
        case unavailable(String)
    }

    struct PlatformProbe: Identifiable {
        let sourceID: AudioSourceID
        let name: String
        var state: OfficialAvailability
        var stream: AudioSourceStream?
        var id: String { sourceID.rawValue }
    }

    enum Entry: Identifiable {
        case official
        case platform(PlatformProbe)
        case custom(DownloadSourceSearch.Source)

        var id: String {
            switch self {
            case .official: return "official"
            case .platform(let probe): return "platform:\(probe.id)"
            case .custom(let source): return "custom:\(source.id)"
            }
        }
    }

    @Published private(set) var officialState: OfficialAvailability = .idle
    @Published private(set) var officialSongData: SongURLData?
    @Published private(set) var platformProbes: [PlatformProbe] = []
    @Published private(set) var sources: [DownloadSourceSearch.Source] = []

    private var trackID: Int?
    private var probedMode: PlaybackSourceMode?
    private var hasStarted = false
    private var officialTask: Task<Void, Never>?
    private var platformTask: Task<Void, Never>?
    private var search: DownloadSourceSearch?
    private var searchCancellable: AnyCancellable?

    var isAnyLoading: Bool {
        if case .checking = officialState { return true }
        if platformProbes.contains(where: { if case .checking = $0.state { return true }; return false }) {
            return true
        }
        return search?.isSearching == true || sources.contains(where: \.isLoading)
    }

    /// Available sources first, in-flight sources in the middle, unavailable
    /// sources sunk to the bottom (preserving relative order within each group),
    /// filtered to match the active `PlaybackSourceMode`.
    func sortedEntries(for mode: PlaybackSourceMode) -> [Entry] {
        var bucket0: [Entry] = []
        var bucket1: [Entry] = []
        var bucket2: [Entry] = []

        if mode.usesOfficial {
            switch officialState {
            case .available:
                bucket0.append(.official)
            case .idle, .checking:
                bucket1.append(.official)
            case .unavailable:
                bucket2.append(.official)
            }

            for probe in platformProbes {
                switch probe.state {
                case .available:
                    bucket0.append(.platform(probe))
                case .idle, .checking:
                    bucket1.append(.platform(probe))
                case .unavailable:
                    bucket2.append(.platform(probe))
                }
            }
        }

        if mode.usesCustom {
            for source in sources {
                if source.foundCount > 0 {
                    bucket0.append(.custom(source))
                } else if source.isLoading || !source.hasStarted {
                    bucket1.append(.custom(source))
                } else {
                    bucket2.append(.custom(source))
                }
            }
        }

        return bucket0 + bucket1 + bucket2
    }

    /// Ensures a `DownloadSourceSearch` exists for `track` so already-known
    /// `CustomSourceResults` are reflected without triggering a full probe.
    func attachSearchIfNeeded(track: Track) {
        if trackID == track.id, search != nil {
            search?.refresh()
            return
        }
        reset()
        trackID = track.id
        let newSearch = DownloadSourceSearch(track: track, firstFoundOnly: false)
        search = newSearch
        sources = newSearch.sources
        searchCancellable = newSearch.$sources.sink { [weak self] updated in
            self?.sources = updated
        }
    }

    /// Probes a single custom source to discover all of its available qualities.
    func probeSourceIfNeeded(track: Track, sourceID: String, force: Bool = false) {
        attachSearchIfNeeded(track: track)
        search?.startSource(id: sourceID, force: force)
    }

    func isLoading(sourceID: String) -> Bool {
        sources.first(where: { $0.id == sourceID })?.isLoading == true
    }

    /// Returns all currently discovered quality options and pins for `sourceID`.
    func optionsAndPins(for sourceID: String) -> (options: [AudioQualityOption], pins: [AudioQuality: CustomSourcePin]) {
        guard let source = sources.first(where: { $0.id == sourceID }) else { return ([], [:]) }
        var bestByQuality: [AudioQuality: (pin: CustomSourcePin, found: DownloadCandidateResult.Found)] = [:]
        for entry in source.sortedEntries {
            guard case .found(let found)? = entry.row.result else { continue }
            if let existing = bestByQuality[found.quality] {
                if (found.byteCount ?? 0) > (existing.found.byteCount ?? 0) {
                    bestByQuality[found.quality] = (entry.row.pin, found)
                }
            } else {
                bestByQuality[found.quality] = (entry.row.pin, found)
            }
        }
        let options = bestByQuality.values.map { item in
            AudioQualityOption(
                quality: item.found.quality,
                title: AudioQualityOption.unifiedTitle(quality: item.found.quality),
                byteCount: item.found.byteCount,
                bitrate: item.found.bitrate
            )
        }
        let pins = bestByQuality.mapValues(\.pin)
        return (options, pins)
    }

    func probeIfNeeded(
        track: Track,
        mode: PlaybackSourceMode,
        currentOfficialQuality: AudioQuality? = nil,
        currentExternalPlatform: (AudioSourceID, AudioQuality?)? = nil,
        force: Bool = false
    ) {
        if !force, trackID == track.id, probedMode == mode, hasStarted {
            if mode.usesOfficial {
                if let currentOfficialQuality, case .unavailable = officialState {
                    officialState = .available(currentOfficialQuality)
                }
                if let (sourceID, quality) = currentExternalPlatform, let quality,
                   let index = platformProbes.firstIndex(where: { $0.sourceID == sourceID }),
                   case .unavailable = platformProbes[index].state {
                    platformProbes[index].state = .available(quality)
                }
            }
            return
        }
        if force || trackID != track.id || probedMode != mode {
            reset()
        }
        trackID = track.id
        probedMode = mode
        hasStarted = true

        if mode.usesOfficial {
            if !force, let currentOfficialQuality {
                officialState = .available(currentOfficialQuality)
            } else {
                officialState = .checking
                officialTask = Task { [weak self] in
                    let (state, data) = await Self.checkOfficial(track: track)
                    guard !Task.isCancelled, let self, self.trackID == track.id else { return }
                    self.officialState = state
                    self.officialSongData = data
                }
            }

            let wantedQuality = SettingsManager.shared.preferredPlaybackQuality
            let query = AudioSourceQuery(track: track)
            platformTask = Task { [weak self] in
                let candidates = await AudioSourceResolver.platformCandidates(query, excluding: [], purpose: .playback)
                guard !Task.isCancelled, let self, self.trackID == track.id else { return }
                let initial: [PlatformProbe] = candidates.map { source in
                    if !force, let current = currentExternalPlatform, current.0 == source.id, let quality = current.1 {
                        return PlatformProbe(sourceID: source.id, name: source.id.displayName, state: .available(quality))
                    }
                    return PlatformProbe(sourceID: source.id, name: source.id.displayName, state: .checking)
                }
                self.platformProbes = initial
                guard DownloadManager.shared.network.connected else {
                    for index in self.platformProbes.indices {
                        if case .checking = self.platformProbes[index].state {
                            self.platformProbes[index].state = .unavailable(String(localized: "无网络"))
                        }
                    }
                    return
                }
                final class ProbeTasks: @unchecked Sendable { var all: [Task<Void, Never>] = [] }
                let probeTasks = ProbeTasks()
                for source in candidates {
                    if !force, let current = currentExternalPlatform, current.0 == source.id, current.1 != nil {
                        continue
                    }
                    probeTasks.all.append(Task { @MainActor in
                        let outcome = await AudioSourceResolver.attempt(
                            source, query: query, quality: wantedQuality,
                            timeout: AudioSourceResolver.timeout(for: source.id)
                        )
                        let state: OfficialAvailability
                        let stream: AudioSourceStream?
                        switch outcome {
                        case .found(let found):
                            state = .available(found.quality ?? wantedQuality)
                            stream = found
                        case .failed(let reason):
                            state = .unavailable(Self.shortUnavailableLabel(from: reason))
                            stream = nil
                        }
                        guard !Task.isCancelled, self.trackID == track.id else {
                            probeTasks.all.forEach { $0.cancel() }
                            return
                        }
                        if let index = self.platformProbes.firstIndex(where: { $0.sourceID == source.id }) {
                            self.platformProbes[index].state = state
                            self.platformProbes[index].stream = stream
                        }
                    })
                }
                await withTaskCancellationHandler {
                    for task in probeTasks.all { await task.value }
                } onCancel: {
                    probeTasks.all.forEach { $0.cancel() }
                }
            }
        }

        if mode.usesCustom, CustomSourceStore.shared.hasEnabledSources {
            if search == nil {
                let newSearch = DownloadSourceSearch(track: track, firstFoundOnly: false)
                search = newSearch
                sources = newSearch.sources
                searchCancellable = newSearch.$sources.sink { [weak self] updated in
                    self?.sources = updated
                }
            }
            search?.start()
        }
    }

    func reset() {
        officialTask?.cancel()
        officialTask = nil
        platformTask?.cancel()
        platformTask = nil
        search?.cancel()
        search = nil
        searchCancellable = nil
        officialState = .idle
        officialSongData = nil
        platformProbes = []
        sources = []
        trackID = nil
        probedMode = nil
        hasStarted = false
    }

    /// Picks the best pin for a custom source: exact preferred quality if
    /// available, else highest tier not exceeding preference, else highest tier.
    func preferredPin(for source: DownloadSourceSearch.Source, preferredQuality: AudioQuality) -> CustomSourcePin? {
        let foundEntries: [(pin: CustomSourcePin, value: DownloadCandidateResult.Found)] = source.sortedEntries.compactMap { entry in
            if case .found(let value)? = entry.row.result {
                return (entry.row.pin, value)
            }
            return nil
        }
        guard !foundEntries.isEmpty else { return nil }
        let targetRank = DownloadSourceSearch.rank(preferredQuality)
        if let exact = foundEntries.first(where: { DownloadSourceSearch.rank($0.value.quality) == targetRank }) {
            return exact.pin
        }
        if let capped = foundEntries.first(where: { DownloadSourceSearch.rank($0.value.quality) <= targetRank }) {
            return capped.pin
        }
        return foundEntries.first?.pin
    }

    private static func checkOfficial(track: Track) async -> (OfficialAvailability, SongURLData?) {
        guard DownloadManager.shared.network.connected else {
            return (.unavailable(String(localized: "无网络")), nil)
        }
        let answer = await PlaybackSourceResolver.official(track)
        if answer.error == nil, answer.data?.freeTrialInfo == nil,
           let data = answer.data, let rawURL = data.url, track.playbackURL(rawURL) != nil {
            let quality = data.level.flatMap(AudioQuality.init(rawValue:)) ?? SettingsManager.shared.preferredPlaybackQuality
            return (.available(quality), data)
        }
        // If the preferred tier (e.g. lossless/Hi-Res) was refused or returned a trial,
        // check whether a standard/high tier is still playable on the official platform.
        if DownloadSourceSearch.rank(SettingsManager.shared.preferredPlaybackQuality) > DownloadSourceSearch.rank(.exhigh),
           let fallback = try? await MusicLibrary.preferredSongURL(id: track.id, quality: .exhigh, alwaysHighest: false),
           fallback.freeTrialInfo == nil,
           let rawURL = fallback.url, track.playbackURL(rawURL) != nil {
            let quality = fallback.level.flatMap(AudioQuality.init(rawValue:)) ?? .exhigh
            return (.available(quality), fallback)
        }
        if let error = answer.error {
            return (.unavailable(shortUnavailableLabel(from: PlaybackFailure.describe(error))), nil)
        }
        if answer.data?.freeTrialInfo != nil {
            return (.unavailable(String(localized: "仅试听")), nil)
        }
        if let reason = track.playability(
            privilege: nil,
            isLoggedIn: AccountStore.shared.isLoggedIn,
            vipType: AccountStore.shared.vipType
        ).reason {
            return (.unavailable(shortUnavailableLabel(from: reason)), nil)
        } else if track.platformSong == nil {
            return (.unavailable(shortUnavailableLabel(from: NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0))), nil)
        } else {
            return (.unavailable(String(localized: "不可用")), nil)
        }
    }

    nonisolated private static func shortUnavailableLabel(from reason: String) -> String {
        if reason.contains("试听") { return String(localized: "仅试听") }
        if reason.contains("没有找到") { return String(localized: "未找到") }
        if reason.contains("VIP") || reason.contains("vip") || reason.contains("会员")
            || reason.contains("付费") || reason.contains("购买") || reason.contains("登录") {
            return String(localized: "无权限")
        }
        if reason.contains("版权") || reason.contains("下架") || reason.contains("地区") {
            return String(localized: "无版权")
        }
        if reason.contains("网络") || reason.contains("超时") {
            return String(localized: "无网络")
        }
        return String(localized: "不可用")
    }

    deinit {
        officialTask?.cancel()
        platformTask?.cancel()
    }
}

/// MeloX's AutoMix status: a waveform that keeps pulsing, 混音中, a short
/// progress bar and the percentage, in the quality badge's place.
private struct AutoMixStatusPill: View {
    @ObservedObject var status: AutoMixTransitionStatus

    private var percent: Int { status.percent ?? 0 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
                .modifier(AutoMixWaveformPulse())
            Text("混音中")
                .lineLimit(1)
            AutoMixProgressBar(fraction: Double(percent) / 100)
                .frame(width: 30, height: 3)
            Text(verbatim: "\(percent)%")
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 24, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(Capsule().fill(.white.opacity(0.16)))
        .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75) }
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, minHeight: 24)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自动混音中")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("nowPlayingAutoMixStatus")
    }

    private var accessibilityValue: String {
        if let title = status.incomingTitle, !title.isEmpty {
            return String(localized: "正在过渡到\(title)，\(percent)%")
        }
        return "\(percent)%"
    }
}

/// A thin track the same on every OS; the system linear `ProgressView`
/// draws differently on macOS.
private struct AutoMixProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.9))
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .animation(.linear(duration: 0.12), value: fraction)
    }
}

/// The waveform's iterative variable-colour pulse (MeloX).
private struct AutoMixWaveformPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .symbolEffect(.variableColor.iterative, options: .repeating.speed(1.2), isActive: !reduceMotion)
    }
}
