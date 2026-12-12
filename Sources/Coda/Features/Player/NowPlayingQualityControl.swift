import SwiftUI
import Combine

/// Show the last resolved stream quality until the next stream resolves.
struct NowPlayingQualityControl: View {
    var onPopoverPresentationChanged: ((Bool) -> Void)? = nil

    private enum PopoverPage: Equatable { case quality, sources }

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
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
        return base
    }

    var body: some View {
        Group {
            // Keep the trigger separate from the scrubber gesture.
            if !title.isEmpty { qualityMenu }
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(account.offlineScope):\(player.currentUnblockSourceID?.rawValue ?? "")") {
            await loadQualities()
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(player.servedQuality ?? ""):\(String(describing: player.localAudioPlaybackKind)):\(player.currentUnblockSourceID?.rawValue ?? ""):\(downloads.isDownloaded(trackID: player.currentTrack?.id ?? 0)):\(downloads.offlineTracks.count)") {
            await loadCachedQualities()
        }
    }

    private var isCurrentTrackDownloaded: Bool {
        if player.localAudioPlaybackKind == .downloaded { return true }
        if let currentQuality, downloadedQualities.contains(currentQuality) { return true }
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
            } else {
                popoverPage = .quality
            }
        }
        .onChange(of: player.currentTrack?.id) { _ in
            popoverPage = .quality
            sourceProbe.reset()
        }
        .onDisappear {
            onPopoverPresentationChanged?(false)
            sourceProbe.reset()
        }
    }

    private func isOptionSelected(_ option: AudioQualityOption) -> Bool {
        if let currentQuality {
            return currentQuality == option.quality
        }
        return settings.preferredPlaybackQuality == option.quality
    }

    private var currentSourceHeader: (icon: String?, text: String)? {
        guard let track = player.currentTrack else { return nil }
        if player.playsDownloadedCopy {
            return ("arrow.down.circle.fill", String(localized: "已下载文件"))
        }
        if player.currentUnblockSourceID == .custom,
           let pinned = player.pinnedSource, pinned.trackID == track.id {
            return (nil, String(localized: "\(pinned.pin.sourceName) · 音源"))
        }
        if let name = player.unblockSource, !name.isEmpty {
            return (nil, String(localized: "\(name) · 音源"))
        }
        if let source = player.currentUnblockSourceID {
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
                let isDownloaded = downloadedQualities.contains(option.quality)
                let isLocallyAvailable = cachedQualities.contains(option.quality) || isDownloaded
                Button {
                    showQualityPopover = false
                    Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false) }
                } label: {
                    HStack(spacing: 0) {
                        Text(option.badgeText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(isLocallyAvailable ? Color.black.opacity(0.85) : Color.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(minWidth: 64)
                            .background {
                                if isLocallyAvailable {
                                    Capsule()
                                        .fill(Color.white)
                                }
                            }
                            .overlay {
                                if !isLocallyAvailable {
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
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
                            if isDownloaded {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .opacity(selected ? 1 : 0.55)
                            } else {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .opacity(selected ? 1 : 0)
                            }
                        }
                        .frame(width: 18)
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 16)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if loading {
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
            } else if !loading && options.isEmpty {
                Text("当前音源暂无可切换音质")
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            if customSources.hasEnabledSources, let track = player.currentTrack {
                Divider()
                    .overlay(Color.white.opacity(0.16))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        popoverPage = .sources
                    }
                    sourceProbe.probeIfNeeded(track: track)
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
                        sourceProbe.probeIfNeeded(track: track, force: true)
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
                let entries = sourceProbe.sortedEntries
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
                case .custom(let source):
                    customSourceRow(source)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: entries.map(\.id))
    }

    private var isPlayingOfficial: Bool {
        player.currentUnblockSourceID == nil
            && (player.unblockSource?.isEmpty ?? true)
            && !player.playsDownloadedCopy
    }

    private func isPlayingCustomSource(_ source: DownloadSourceSearch.Source) -> Bool {
        if let pinned = player.pinnedSource, pinned.trackID == player.currentTrack?.id {
            return pinned.pin.sourceID == source.id
        }
        if let name = player.unblockSource, !name.isEmpty {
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
                Task { await player.switchSource(to: .official(targetQuality)) }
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
        #if os(iOS)
        if SettingsManager.shared.enableAudioCache,
           let cached = try? await AudioCache.shared.cachedQualities(for: id) {
            cachedSet.formUnion(cached)
        }
        #else
        let cached = await EngineAudioCache.shared.cachedEntries(trackID: id)
            .compactMap { AudioQuality(rawValue: $0.key.level) }
        cachedSet.formUnion(cached)
        #endif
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

/// Probes official and enabled custom sources inline inside the audio quality
/// popover, caching results per track until track change or manual refresh.
@MainActor
private final class InlineSourceProbeModel: ObservableObject {
    enum OfficialAvailability: Equatable {
        case idle
        case checking
        case available(AudioQuality)
        case unavailable(String)
    }

    enum Entry: Identifiable {
        case official
        case custom(DownloadSourceSearch.Source)

        var id: String {
            switch self {
            case .official: return "official"
            case .custom(let source): return "custom:\(source.id)"
            }
        }
    }

    @Published private(set) var officialState: OfficialAvailability = .idle
    @Published private(set) var sources: [DownloadSourceSearch.Source] = []

    private var trackID: Int?
    private var hasStarted = false
    private var officialTask: Task<Void, Never>?
    private var search: DownloadSourceSearch?
    private var searchCancellable: AnyCancellable?

    var isAnyLoading: Bool {
        if case .checking = officialState { return true }
        return search?.isSearching == true || sources.contains(where: \.isLoading)
    }

    /// Available sources first, in-flight sources in the middle, unavailable
    /// sources sunk to the bottom (preserving relative order within each group).
    var sortedEntries: [Entry] {
        var bucket0: [Entry] = []
        var bucket1: [Entry] = []
        var bucket2: [Entry] = []

        switch officialState {
        case .available:
            bucket0.append(.official)
        case .idle, .checking:
            bucket1.append(.official)
        case .unavailable:
            bucket2.append(.official)
        }

        for source in sources {
            if source.foundCount > 0 {
                bucket0.append(.custom(source))
            } else if source.isLoading || !source.hasStarted {
                bucket1.append(.custom(source))
            } else {
                bucket2.append(.custom(source))
            }
        }

        return bucket0 + bucket1 + bucket2
    }

    func probeIfNeeded(track: Track, force: Bool = false) {
        if !force, trackID == track.id, hasStarted { return }
        reset()
        trackID = track.id
        hasStarted = true

        officialState = .checking
        officialTask = Task { [weak self] in
            let state = await Self.checkOfficial(track: track)
            guard !Task.isCancelled, let self, self.trackID == track.id else { return }
            self.officialState = state
        }

        let newSearch = DownloadSourceSearch(track: track)
        search = newSearch
        searchCancellable = newSearch.$sources.sink { [weak self] updated in
            self?.sources = updated
        }
        newSearch.start()
    }

    func reset() {
        officialTask?.cancel()
        officialTask = nil
        search?.cancel()
        search = nil
        searchCancellable = nil
        officialState = .idle
        sources = []
        trackID = nil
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

    private static func checkOfficial(track: Track) async -> OfficialAvailability {
        guard DownloadManager.shared.network.connected else {
            return .unavailable(String(localized: "无网络"))
        }
        let answer = await PlaybackSourceResolver.official(track)
        if let error = answer.error {
            return .unavailable(shortUnavailableLabel(from: PlaybackFailure.describe(error)))
        }
        if answer.data?.freeTrialInfo != nil {
            return .unavailable(String(localized: "仅试听"))
        }
        guard let rawURL = answer.data?.url, track.playbackURL(rawURL) != nil else {
            if let reason = track.playability(
                privilege: nil,
                isLoggedIn: AccountStore.shared.isLoggedIn,
                vipType: AccountStore.shared.vipType
            ).reason {
                return .unavailable(shortUnavailableLabel(from: reason))
            } else if track.platformSong == nil {
                return .unavailable(shortUnavailableLabel(from: NeteaseRefusal.describe(code: answer.data?.code, fee: answer.data?.fee ?? 0)))
            } else {
                return .unavailable(String(localized: "不可用"))
            }
        }
        let quality = answer.data?.level.flatMap(AudioQuality.init(rawValue:)) ?? SettingsManager.shared.preferredPlaybackQuality
        return .available(quality)
    }

    private static func shortUnavailableLabel(from reason: String) -> String {
        if reason.contains("试听") { return String(localized: "仅试听") }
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
    }
}
