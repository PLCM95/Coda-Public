// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation
import CoreML
import Foundation

nonisolated struct AutoMixAnalysisRequest: Sendable {
    let songID: Int
    let source: PlaybackSource
    let duration: TimeInterval
    let isDownloaded: Bool
}

/// Which part of a track to analyze. The coordinator decides; `.fullTrack`
/// keeps the historical behaviour, `.head60`/`.tail60` analyze only the
/// first/last 60 seconds (the whole track when it is shorter), which is all
/// a transition into or out of the track can touch.
nonisolated enum AutoMixAnalysisRegion: Equatable, Hashable, Sendable {
    case fullTrack
    case head60
    case tail60

    /// Absolute [start, end] coverage for a track of the given duration.
    func bounds(duration: TimeInterval) -> (start: TimeInterval, end: TimeInterval) {
        let duration = max(duration, 0)
        switch self {
        case .fullTrack:
            return (0, duration)
        case .head60:
            return (0, min(60, duration))
        case .tail60:
            return (max(duration - 60, 0), duration)
        }
    }
}

/// Detected musical key. `pitchClass` is 0 = C ... 11 = B, or -1 when the
/// detection confidence was too low to name a key (then `name` and
/// `camelotCode` are nil but `confidence` still reports the best score).
nonisolated struct AutoMixMusicalKey: Equatable, Sendable {
    let pitchClass: Int
    let isMinor: Bool
    let confidence: Double

    static let unknown = AutoMixMusicalKey(
        pitchClass: -1,
        isMinor: false,
        confidence: 0
    )

    var isKnown: Bool { (0..<12).contains(pitchClass) }

    /// e.g. "C major" / "F# minor"; nil when unknown.
    var name: String? {
        guard isKnown else { return nil }
        let names = [
            "C", "C#", "D", "D#", "E", "F",
            "F#", "G", "G#", "A", "A#", "B",
        ]
        return "\(names[pitchClass]) \(isMinor ? "minor" : "major")"
    }

    /// Camelot wheel code, e.g. C major = "8B", A minor = "8A"; nil when
    /// unknown. Adjacent numbers are a perfect fifth apart, and the same
    /// number in the other letter is the relative major/minor.
    var camelotCode: String? {
        guard isKnown else { return nil }
        let number =
            isMinor
            ? ((pitchClass * 7 + 4) % 12) + 1
            : ((pitchClass * 7 + 7) % 12) + 1
        return "\(number)\(isMinor ? "A" : "B")"
    }
}

/// Key detection by matching a 12-bin chroma profile against the
/// Krumhansl-Schmuckler major/minor templates (Pearson correlation over all
/// 24 rotations). Pure and testable.
nonisolated enum AutoMixKeyDetector {
    /// Below this confidence the key is reported as unknown.
    static let minimumConfidence = 0.35

    private static let majorProfile: [Double] = [
        6.35, 2.23, 3.48, 2.33, 4.38, 4.09,
        2.52, 5.19, 2.39, 3.66, 2.29, 2.88,
    ]
    private static let minorProfile: [Double] = [
        6.33, 2.68, 3.52, 5.38, 2.60, 3.53,
        2.54, 4.75, 3.98, 2.69, 3.34, 3.17,
    ]

    static func detect(chroma: [Float]) -> AutoMixMusicalKey {
        guard chroma.count == 12 else { return .unknown }
        let values = chroma.map { Double($0) }
        guard values.allSatisfy(\.isFinite),
              values.reduce(0, +) > 0 else {
            return .unknown
        }

        var scored: [(correlation: Double, pitchClass: Int, isMinor: Bool)] = []
        for tonic in 0..<12 {
            for (isMinor, profile) in [(false, majorProfile), (true, minorProfile)] {
                let rotated = (0..<12).map { profile[($0 - tonic + 12) % 12] }
                scored.append((
                    correlation: pearsonCorrelation(values, rotated),
                    pitchClass: tonic,
                    isMinor: isMinor
                ))
            }
        }
        scored.sort { $0.correlation > $1.correlation }
        guard let best = scored.first else { return .unknown }

        // Margin over the best unrelated key: the relative major/minor
        // shares the pitch collection, so it is expected to score close and
        // must not count against confidence.
        let relativeTonic =
            best.isMinor
            ? (best.pitchClass + 3) % 12
            : (best.pitchClass + 9) % 12
        let runnerUp = scored.dropFirst().first {
            !($0.pitchClass == relativeTonic && $0.isMinor != best.isMinor)
        }
        let margin = best.correlation - (runnerUp?.correlation ?? 0)
        let correlationTerm = min(max((best.correlation - 0.3) / 0.7, 0), 1)
        let marginTerm = min(max(margin / 0.25, 0), 1)
        let confidence = min(
            max(0.65 * correlationTerm + 0.35 * marginTerm, 0),
            1
        )
        guard confidence >= minimumConfidence else {
            return AutoMixMusicalKey(
                pitchClass: -1,
                isMinor: false,
                confidence: confidence
            )
        }
        return AutoMixMusicalKey(
            pitchClass: best.pitchClass,
            isMinor: best.isMinor,
            confidence: confidence
        )
    }

    private static func pearsonCorrelation(
        _ left: [Double],
        _ right: [Double]
    ) -> Double {
        let count = Double(min(left.count, right.count))
        guard count > 0 else { return 0 }
        let leftMean = left.reduce(0, +) / count
        let rightMean = right.reduce(0, +) / count
        var numerator = 0.0
        var leftVariance = 0.0
        var rightVariance = 0.0
        for index in 0..<Int(count) {
            let leftDelta = left[index] - leftMean
            let rightDelta = right[index] - rightMean
            numerator += leftDelta * rightDelta
            leftVariance += leftDelta * leftDelta
            rightVariance += rightDelta * rightDelta
        }
        let denominator = sqrt(leftVariance * rightVariance)
        guard denominator > 0 else { return 0 }
        return numerator / denominator
    }
}

/// Segment layout for region analysis. Pure and testable.
nonisolated enum AutoMixAnalysisPlanner {
    /// Overlap between consecutive 32-second model windows. The model sees
    /// context past each segment's core zone, and the merge crossfades the
    /// overlap, so beats and series no longer jump at segment boundaries.
    static let segmentOverlap: TimeInterval = 4

    /// Window start times covering [regionStart, regionEnd]. Windows are
    /// spaced evenly from `regionStart` to `regionEnd - windowDuration`
    /// with spacing at most `windowDuration - overlap`, so every interior
    /// boundary gets at least `overlap` seconds of shared context and the
    /// last window ends exactly at `regionEnd`. The window count is the
    /// minimum satisfying the spacing, at most ~14% above non-overlapping
    /// tiling (28 s step for a 32 s window).
    static func segmentStarts(
        regionStart: TimeInterval,
        regionEnd: TimeInterval,
        windowDuration: TimeInterval = BeatNetFeatureExtractor.windowDuration,
        overlap: TimeInterval = segmentOverlap
    ) -> [TimeInterval] {
        guard regionEnd > regionStart, windowDuration > 0 else {
            return [regionStart]
        }
        let finalStart = regionEnd - windowDuration
        guard finalStart > regionStart else {
            return [regionStart]
        }
        let maximumStep = max(windowDuration - overlap, 1)
        let intervals = max(
            Int(ceil((finalStart - regionStart) / maximumStep)),
            1
        )
        let step = (finalStart - regionStart) / Double(intervals)
        return (0...intervals).map {
            regionStart + Double($0) * step
        }
    }
}

nonisolated struct AutoMixSpectralProfile: Sendable {
    let low: Float
    let mid: Float
    let high: Float
}

/// One sung interval from timed lyrics (line or word timings). The
/// transition scorer treats these as ground truth for vocal presence,
/// which the mid-band heuristic can only guess at.
nonisolated struct AutoMixVocalInterval: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
}

nonisolated struct AutoMixTrackAnalysis: Sendable {
    let bpm: Double
    let confidence: Double
    let beats: [TimeInterval]
    let downbeats: [TimeInterval]
    let regionStart: TimeInterval
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
    let modelBeatActivations: [Float]
    let modelDownbeatActivations: [Float]
    let featureStatistics: BeatNetFeatureStatistics
    let finalAllZeroSegmentCount: Int
    let analyzedSegmentCount: Int
    /// Detected key for the analyzed region; `.unknown` when confidence was
    /// too low to name one.
    var musicalKey: AutoMixMusicalKey = .unknown
    /// 12-bin chroma profile (0 = C) behind `musicalKey`, normalized to sum
    /// to 1; empty when unavailable.
    var chromaProfile: [Float] = []
    /// Per-frame vocal-activity proxy in 0...1 at 50 fps, aligned with the
    /// other series; empty when unavailable.
    var vocalActivity: [Float] = []
    /// Index into `beats` of the first downbeat, anchoring phrase phase to
    /// the downbeat grid; -1 when no downbeat was found.
    var phraseAnchorBeatIndex: Int = -1
    /// Region this analysis covers; `regionStart`/`analyzedDuration` give
    /// its absolute extent. Series and beats only cover that extent.
    var analyzedRegion: AutoMixAnalysisRegion = .fullTrack
    var analyzedDuration: TimeInterval = 0
    /// Per-frame K-weighted mean square (BS.1770 pre-filter + RLB) at
    /// 50 fps, mono; empty for analyses from before this field existed.
    var kWeightedMeanSquare: [Float] = []
    /// Estimated true peak of the analyzed region in dBTP (sample peak
    /// plus inter-sample overshoot estimate); -120 when unknown.
    var truePeakDecibels: Double = -120
    /// Sung intervals from timed lyrics, attached by the coordinator when
    /// lyrics are already available; empty means "use the heuristic".
    var vocalIntervals: [AutoMixVocalInterval] = []

    /// First moment the head region rises above the -60 dBFS silence
    /// threshold (sustained for 3 frames). Nil unless this analysis
    /// starts at the track's beginning.
    var leadingSilenceEnd: TimeInterval? {
        guard regionStart <= 0.01, !loudnessDecibels.isEmpty else { return nil }
        return Self.silenceBoundary(in: loudnessDecibels, fromStart: true)
            .map { regionStart + $0 }
    }

    /// Last moment the tail region is above the silence threshold.
    /// Nil unless this analysis reaches the track's end (tail region).
    var trailingSilenceStart: TimeInterval? {
        guard analyzedRegion == .tail60 || analyzedRegion == .fullTrack,
              !loudnessDecibels.isEmpty else { return nil }
        return Self.silenceBoundary(in: loudnessDecibels, fromStart: false)
            .map { regionStart + $0 }
    }

    private static func silenceBoundary(
        in loudness: [Float], fromStart: Bool
    ) -> TimeInterval? {
        let threshold: Float = -60
        let sustain = 3
        let indices = fromStart
            ? Array(loudness.indices)
            : Array(loudness.indices.reversed())
        var run = 0
        for index in indices {
            if loudness[index] > threshold {
                run += 1
                if run >= sustain {
                    let edge = fromStart
                        ? index - sustain + 1
                        : index + sustain - 1
                    return Double(edge) / 50
                }
            } else {
                run = 0
            }
        }
        return nil
    }

    /// Gated integrated loudness (LUFS) of a window, BS.1770 style:
    /// 400 ms blocks at 75% overlap over the K-weighted mean square,
    /// absolute gate -70 LUFS then relative gate -10 LU. Falls back to
    /// the plain RMS loudness series when no K-weighted data exists.
    /// Mono analysis, so this reads ~3 LU below a stereo sum; only
    /// differences between tracks are used for compensation.
    func integratedLUFS(
        from start: TimeInterval, duration: TimeInterval
    ) -> Double? {
        let startFrame = max(Int(((start - regionStart) * 50).rounded()), 0)
        let frameCount = max(Int((duration * 50).rounded()), 1)
        if !kWeightedMeanSquare.isEmpty {
            let slice = Array(kWeightedMeanSquare.dropFirst(startFrame).prefix(frameCount))
            return Self.gatedLUFS(meanSquare: slice.map { Double($0) })
        }
        let slice = Array(loudnessDecibels.dropFirst(startFrame).prefix(frameCount))
        guard !slice.isEmpty else { return nil }
        return Self.gatedLUFS(meanSquare: slice.map {
            pow(10, Double($0) / 10)
        })
    }

    static func gatedLUFS(meanSquare: [Double]) -> Double? {
        let blockFrames = 20
        let hopFrames = 5
        guard meanSquare.count >= 1 else { return nil }
        var blocks: [Double] = []
        if meanSquare.count <= blockFrames {
            blocks = [meanSquare.reduce(0, +) / Double(meanSquare.count)]
        } else {
            var start = 0
            while start + blockFrames <= meanSquare.count {
                blocks.append(
                    meanSquare[start..<(start + blockFrames)].reduce(0, +)
                        / Double(blockFrames))
                start += hopFrames
            }
        }
        func loudness(_ meanSquare: Double) -> Double {
            -0.691 + 10 * log10(max(meanSquare, 1e-12))
        }
        let absoluteGated = blocks.filter { loudness($0) > -70 }
        guard !absoluteGated.isEmpty else { return nil }
        let ungated = loudness(
            absoluteGated.reduce(0, +) / Double(absoluteGated.count))
        let relativeGated = absoluteGated.filter {
            loudness($0) > ungated - 10
        }
        let kept = relativeGated.isEmpty ? absoluteGated : relativeGated
        return loudness(kept.reduce(0, +) / Double(kept.count))
    }

    /// Lyric-based vocal presence at a time, 0...1 with 150 ms edge
    /// fades; nil when no lyric intervals are attached.
    func lyricVocalPresence(at absoluteTime: TimeInterval) -> Double? {
        guard !vocalIntervals.isEmpty else { return nil }
        var presence = 0.0
        for interval in vocalIntervals {
            if absoluteTime >= interval.start, absoluteTime <= interval.end {
                let edge = min(
                    absoluteTime - interval.start,
                    interval.end - absoluteTime)
                presence = max(presence, min(max(edge / 0.15, 0.35), 1))
            }
        }
        return presence
    }

    func energy(at absoluteTime: TimeInterval) -> Float {
        value(
            in: normalizedEnergy,
            at: absoluteTime
        )
    }

    func loudness(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: loudnessDecibels,
            at: absoluteTime,
            fallback: -120
        )
    }

    func spectralProfile(
        at absoluteTime: TimeInterval
    ) -> AutoMixSpectralProfile {
        AutoMixSpectralProfile(
            low:
                value(
                    in: lowFrequencyRatios,
                    at: absoluteTime
                ),
            mid:
                value(
                    in: midFrequencyRatios,
                    at: absoluteTime
                ),
            high:
                value(
                    in: highFrequencyRatios,
                    at: absoluteTime
                )
        )
    }

    func novelty(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: spectralNovelty,
            at: absoluteTime
        )
    }

    func beatActivation(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: modelBeatActivations,
            at: absoluteTime
        )
    }

    func downbeatActivation(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: modelDownbeatActivations,
            at: absoluteTime
        )
    }

    func vocalActivity(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: vocalActivity,
            at: absoluteTime
        )
    }

    private func value(
        in values: [Float],
        at absoluteTime: TimeInterval,
        fallback: Float = 0
    ) -> Float {
        let relativeTime = absoluteTime - regionStart
        let frame = Int(
            (relativeTime * 50).rounded()
        )
        guard values.indices.contains(frame) else {
            return fallback
        }
        return values[frame]
    }
}

nonisolated struct BeatNetFeatureStatistics:
    Equatable,
    Sendable
{
    let maximum: Float
    let mean: Float
    let nonzeroValueCount: Int
    let finiteValueCount: Int
    let valueCount: Int

    init(maximum: Float, mean: Float, nonzeroValueCount: Int,
         finiteValueCount: Int, valueCount: Int) {
        self.maximum = maximum; self.mean = mean
        self.nonzeroValueCount = nonzeroValueCount
        self.finiteValueCount = finiteValueCount
        self.valueCount = valueCount
    }

    init(values: [Float]) {
        var maximum: Float = 0
        var sum: Double = 0
        var nonzeroValueCount = 0
        var finiteValueCount = 0

        for value in values where value.isFinite {
            maximum = max(maximum, value)
            sum += Double(value)
            finiteValueCount += 1
            if abs(value) > 0.000_001 {
                nonzeroValueCount += 1
            }
        }

        self.maximum = maximum
        mean =
            finiteValueCount > 0
            ? Float(sum / Double(finiteValueCount))
            : 0
        self.nonzeroValueCount = nonzeroValueCount
        self.finiteValueCount = finiteValueCount
        valueCount = values.count
    }

    init(merging statistics: [Self]) {
        maximum =
            statistics
                .map(\.maximum)
                .max()
                ?? 0
        nonzeroValueCount =
            statistics.reduce(0) {
                $0 + $1.nonzeroValueCount
            }
        finiteValueCount =
            statistics.reduce(0) {
                $0 + $1.finiteValueCount
            }
        valueCount =
            statistics.reduce(0) {
                $0 + $1.valueCount
            }
        let weightedSum =
            statistics.reduce(0.0) {
                $0
                    + Double($1.mean)
                        * Double($1.finiteValueCount)
            }
        mean =
            finiteValueCount > 0
            ? Float(
                weightedSum
                    / Double(finiteValueCount)
            )
            : 0
    }
}

nonisolated struct AutoMixPairAnalysis: Sendable {
    let outgoing: AutoMixTrackAnalysis
    let incoming: AutoMixTrackAnalysis
}

nonisolated enum AutoMixAnalysisError: LocalizedError {
    case modelMissing
    case audioTrackMissing
    case readerCouldNotStart
    case readerFailed(Error?)
    case invalidAudioBuffer
    case invalidModelOutput
    case invalidRemoteResponse

    var errorDescription: String? {
        switch self {
        case .modelMissing:
            String(localized: "BeatNet Core ML 模型未包含在应用中。")
        case .audioTrackMissing:
            String(localized: "歌曲没有可分析的音频轨道。")
        case .readerCouldNotStart:
            String(localized: "无法启动歌曲分析。")
        case .readerFailed(let error):
            error?.localizedDescription
                ?? String(localized: "读取歌曲音频失败。")
        case .invalidAudioBuffer:
            String(localized: "歌曲解码结果无法用于分析。")
        case .invalidModelOutput:
            String(localized: "BeatNet 返回了无效结果。")
        case .invalidRemoteResponse:
            String(localized: "无法下载用于 BeatNet 分析的歌曲音频。")
        }
    }
}

actor AutoMixAudioAnalyzer {
    /// One 32-second model window, identified by its absolute start.
    private struct SegmentKey: Hashable {
        let songID: Int
        let startMilliseconds: Int
    }

    private struct RegionKey: Hashable {
        let songID: Int
        let region: AutoMixAnalysisRegion
    }

    private static let maximumCachedFullTracks = 24
    private static let maximumCachedRegions = 32
    private static let maximumCachedSegments = 64

    private var cachedAnalyses: [SegmentKey: AutoMixTrackAnalysis] = [:]
    private var cachedAnalysisOrder: [SegmentKey] = []
    private var cachedFullTrackAnalyses: [Int: AutoMixTrackAnalysis] = [:]
    private var cachedFullTrackOrder: [Int] = []
    private var cachedRegionAnalyses: [RegionKey: AutoMixTrackAnalysis] = [:]
    private var cachedRegionOrder: [RegionKey] = []
    private var stagedSourceURLs: [Int: URL] = [:]
    private var stagedSourceOrder: [Int] = []
    private var model: MLModel?
    private var featureExtractor: BeatNetFeatureExtractor?
    private let stagingDirectory: URL

    init() {
        stagingDirectory =
            FileManager.default.temporaryDirectory
                .appending(
                    path:
                        "coda-beat-analysis-\(UUID().uuidString)",
                    directoryHint: .isDirectory
                )
        try? FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
    }

    private func loadFeatureExtractor() throws -> BeatNetFeatureExtractor {
        if let featureExtractor { return featureExtractor }
        let created = try BeatNetFeatureExtractor()
        featureExtractor = created
        return created
    }

    deinit {
        try? FileManager.default.removeItem(
            at: stagingDirectory
        )
    }

    /// Regions default to `.fullTrack` (historical behaviour); the
    /// coordinator may pass `.tail60` for the outgoing track and `.head60`
    /// for the incoming one to cut analysis cost.
    func analyzePair(
        outgoing: AutoMixAnalysisRequest,
        incoming: AutoMixAnalysisRequest,
        outgoingRegion: AutoMixAnalysisRegion = .fullTrack,
        incomingRegion: AutoMixAnalysisRegion = .fullTrack
    ) async throws -> AutoMixPairAnalysis {
        let outgoingTask = Task {
            try await self.analyze(outgoing, region: outgoingRegion)
        }
        let incomingTask = Task {
            try await self.analyze(incoming, region: incomingRegion)
        }
        return try await withTaskCancellationHandler {
            do {
                return AutoMixPairAnalysis(
                    outgoing: try await outgoingTask.value,
                    incoming: try await incomingTask.value
                )
            } catch {
                outgoingTask.cancel()
                incomingTask.cancel()
                throw error
            }
        } onCancel: {
            outgoingTask.cancel()
            incomingTask.cancel()
        }
    }

    func analyzeFullTrack(
        _ request: AutoMixAnalysisRequest
    ) async throws -> AutoMixTrackAnalysis {
        try await analyze(request, region: .fullTrack)
    }

    /// Analyzes one region of a track. The result keeps the full-track
    /// field layout; `regionStart`/`analyzedDuration`/`analyzedRegion`
    /// describe the covered extent and beats/series only span it.
    func analyze(
        _ request: AutoMixAnalysisRequest,
        region: AutoMixAnalysisRegion
    ) async throws -> AutoMixTrackAnalysis {
        let duration = max(request.duration, 0)
        if region == .fullTrack,
           let cached = cachedFullTrackAnalyses[request.songID] {
            cachedFullTrackOrder.removeAll { $0 == request.songID }
            cachedFullTrackOrder.append(request.songID)
            return cached
        }
        let regionKey = RegionKey(songID: request.songID, region: region)
        if region != .fullTrack,
           let cached = cachedRegionAnalyses[regionKey] {
            cachedRegionOrder.removeAll { $0 == regionKey }
            cachedRegionOrder.append(regionKey)
            return cached
        }

        if !request.source.url.isFileURL {
            _ = try await stagedSourceURL(
                for: request
            )
            try Task.checkCancellation()
        }

        let bounds = region.bounds(duration: duration)
        let starts = AutoMixAnalysisPlanner.segmentStarts(
            regionStart: bounds.start,
            regionEnd: bounds.end
        )
        var segments: [AutoMixTrackAnalysis] = []
        segments.reserveCapacity(starts.count)
        for startTime in starts {
            try Task.checkCancellation()
            segments.append(
                try await analyzeSegment(
                    request,
                    startTime: startTime
                )
            )
        }

        let analysis = mergeSegments(
            segments,
            regionStart: bounds.start,
            regionEnd: bounds.end,
            region: region
        )
        if region == .fullTrack {
            cachedFullTrackAnalyses[request.songID] = analysis
            cachedFullTrackOrder.removeAll { $0 == request.songID }
            cachedFullTrackOrder.append(request.songID)
            while cachedFullTrackOrder.count > Self.maximumCachedFullTracks {
                let evicted = cachedFullTrackOrder.removeFirst()
                cachedFullTrackAnalyses.removeValue(forKey: evicted)
            }
            // Per-segment results are already folded into the analysis.
            cachedAnalyses = cachedAnalyses.filter {
                $0.key.songID != request.songID
            }
            cachedAnalysisOrder.removeAll { $0.songID == request.songID }
        } else {
            cachedRegionAnalyses[regionKey] = analysis
            cachedRegionOrder.removeAll { $0 == regionKey }
            cachedRegionOrder.append(regionKey)
            while cachedRegionOrder.count > Self.maximumCachedRegions {
                let evicted = cachedRegionOrder.removeFirst()
                cachedRegionAnalyses.removeValue(forKey: evicted)
            }
        }
        return analysis
    }

    func clearCache() {
        cachedAnalyses.removeAll()
        cachedAnalysisOrder.removeAll()
        cachedFullTrackAnalyses.removeAll()
        cachedFullTrackOrder.removeAll()
        cachedRegionAnalyses.removeAll()
        cachedRegionOrder.removeAll()
        stagedSourceURLs.removeAll()
        stagedSourceOrder.removeAll()
        try? FileManager.default.removeItem(
            at: stagingDirectory
        )
        try? FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
    }

    private func analyzeSegment(
        _ request: AutoMixAnalysisRequest,
        startTime: TimeInterval
    ) async throws -> AutoMixTrackAnalysis {
        let cacheKey = SegmentKey(
            songID: request.songID,
            startMilliseconds: Int((startTime * 1_000).rounded())
        )
        if let cached = cachedAnalyses[cacheKey] {
            return cached
        }

        let decodedDuration = min(
            BeatNetFeatureExtractor.windowDuration,
            max(request.duration - startTime, 0)
        )
        let samples = try await decodeSamples(
            for: request,
            startTime: startTime,
            duration: decodedDuration
        )
        try Task.checkCancellation()
        let features = try loadFeatureExtractor().extract(from: samples)
        let activations = try predict(features.values)
        let analysis = BeatNetTemporalDecoder.decode(
            activations: activations,
            energy: features.normalizedEnergy,
            loudnessDecibels:
                features.loudnessDecibels,
            lowFrequencyRatios:
                features.lowFrequencyRatios,
            midFrequencyRatios:
                features.midFrequencyRatios,
            highFrequencyRatios:
                features.highFrequencyRatios,
            spectralNovelty:
                features.spectralNovelty,
            chromaProfile:
                features.chromaProfile,
            vocalActivity:
                features.vocalActivity,
            kWeightedMeanSquare:
                features.kWeightedMeanSquare,
            truePeakDecibels:
                features.truePeakDecibels,
            featureStatistics:
                BeatNetFeatureStatistics(
                    values: features.values
                ),
            finalAllZeroSegmentCount:
                outputIsAllZero(activations)
                    ? 1
                    : 0,
            analyzedSegmentCount: 1,
            regionStart: startTime,
            analyzedDuration: decodedDuration
        )
        cachedAnalyses[cacheKey] = analysis
        cachedAnalysisOrder.removeAll { $0 == cacheKey }
        cachedAnalysisOrder.append(cacheKey)
        while cachedAnalysisOrder.count > Self.maximumCachedSegments {
            let evicted = cachedAnalysisOrder.removeFirst()
            cachedAnalyses.removeValue(forKey: evicted)
        }
        return analysis
    }

    /// Folds overlapping segment analyses into one region analysis.
    ///
    /// Series are crossfaded across each overlap (trapezoidal weights:
    /// ramp in over the overlap with the previous segment, ramp out over
    /// the overlap with the next), so values no longer jump where segments
    /// meet. Beats/downbeats are accepted from each segment's core zone —
    /// the region is partitioned at overlap midpoints, where both
    /// neighbouring windows had context — widened by the dedupe tolerance,
    /// then clustered so the same beat reported by two segments merges into
    /// one confidence-weighted time. Downbeats snap onto the merged beat
    /// grid. Chroma is merged weighted by core duration and loudness, then
    /// the key is re-detected on the merged profile.
    private func mergeSegments(
        _ segments: [AutoMixTrackAnalysis],
        regionStart: TimeInterval,
        regionEnd: TimeInterval,
        region: AutoMixAnalysisRegion
    ) -> AutoMixTrackAnalysis {
        let framesPerSecond = 50.0
        let windowDuration = BeatNetFeatureExtractor.windowDuration
        let regionDuration = max(regionEnd - regionStart, 0)
        let frameCount = max(
            Int(ceil(max(regionDuration, 0.02) * framesPerSecond)),
            1
        )
        let sorted = segments.sorted { $0.regionStart < $1.regionStart }

        // Core-zone partition at overlap midpoints.
        var coreStarts: [TimeInterval] = []
        var coreEnds: [TimeInterval] = []
        for index in sorted.indices {
            let segment = sorted[index]
            let segmentEnd = min(
                segment.regionStart + windowDuration,
                regionEnd
            )
            if index == 0 {
                coreStarts.append(regionStart)
            } else {
                let previousEnd = min(
                    sorted[index - 1].regionStart + windowDuration,
                    regionEnd
                )
                coreStarts.append(
                    (previousEnd + segment.regionStart) / 2
                )
            }
            if index == sorted.count - 1 {
                coreEnds.append(regionEnd)
            } else {
                coreEnds.append(
                    (segmentEnd + sorted[index + 1].regionStart) / 2
                )
            }
        }

        var weightSums = [Float](repeating: 0, count: frameCount)
        var energy = weightSums
        var loudnessDecibels = weightSums
        var lowFrequencyRatios = weightSums
        var midFrequencyRatios = weightSums
        var highFrequencyRatios = weightSums
        var spectralNovelty = weightSums
        var modelBeatActivations = weightSums
        var modelDownbeatActivations = weightSums
        var vocalActivity = weightSums
        var kWeightedMeanSquare = weightSums

        var weightedBeats: [(time: TimeInterval, weight: Double)] = []
        var weightedDownbeats: [(time: TimeInterval, weight: Double)] = []
        var bpmWeightedSum = 0.0
        var bpmWeight = 0.0
        var confidenceWeightedSum = 0.0
        var confidenceWeight = 0.0
        var mergedChroma = [Double](repeating: 0, count: 12)
        let dedupeTolerance: TimeInterval = 0.09

        for (index, segment) in sorted.enumerated() {
            let segmentStart = segment.regionStart
            let segmentEnd = min(segmentStart + windowDuration, regionEnd)
            let startFrame = Int(
                ((segmentStart - regionStart) * framesPerSecond).rounded()
            )
            // Ramp widths are the actual overlaps with each neighbour.
            let rampIn: TimeInterval =
                index == 0
                ? 0
                : max(
                    min(
                        sorted[index - 1].regionStart + windowDuration,
                        regionEnd
                    ) - segmentStart,
                    0.02
                )
            let rampOut: TimeInterval =
                index == sorted.count - 1
                ? 0
                : max(
                    segmentEnd - sorted[index + 1].regionStart,
                    0.02
                )
            accumulate(
                segment,
                startFrame: startFrame,
                segmentStart: segmentStart,
                segmentEnd: segmentEnd,
                regionStart: regionStart,
                rampIn: rampIn,
                rampOut: rampOut,
                framesPerSecond: framesPerSecond,
                weightSums: &weightSums,
                energy: &energy,
                loudnessDecibels: &loudnessDecibels,
                lowFrequencyRatios: &lowFrequencyRatios,
                midFrequencyRatios: &midFrequencyRatios,
                highFrequencyRatios: &highFrequencyRatios,
                spectralNovelty: &spectralNovelty,
                modelBeatActivations: &modelBeatActivations,
                modelDownbeatActivations: &modelDownbeatActivations,
                vocalActivity: &vocalActivity,
                kWeightedMeanSquare: &kWeightedMeanSquare
            )

            let coreStart = coreStarts[index]
            let coreEnd = coreEnds[index]
            let coreDuration = max(coreEnd - coreStart, 0)
            let confidence = min(max(segment.confidence, 0), 1)
            let beatWeight = 0.25 + confidence
            let acceptStart = max(coreStart - dedupeTolerance, regionStart)
            let acceptEnd = min(coreEnd + dedupeTolerance, regionEnd)
            for beat in segment.beats
            where beat >= acceptStart && beat <= acceptEnd {
                weightedBeats.append((beat, beatWeight))
            }
            for downbeat in segment.downbeats
            where downbeat >= acceptStart && downbeat <= acceptEnd {
                weightedDownbeats.append((downbeat, beatWeight))
            }

            let localBPMWeight =
                coreDuration * (0.25 + confidence * 0.75)
            bpmWeightedSum += segment.bpm * localBPMWeight
            bpmWeight += localBPMWeight
            confidenceWeightedSum += confidence * coreDuration
            confidenceWeight += coreDuration

            if segment.chromaProfile.count == 12 {
                // Weight by how much pitched, loud material the segment's
                // core contributed; loudness is averaged in linear domain.
                let coreFrames = segment.loudnessDecibels.indices.filter {
                    let time =
                        segmentStart
                        + Double($0) / framesPerSecond
                    return time >= coreStart && time < coreEnd
                }
                let meanLinearLoudness =
                    coreFrames.isEmpty
                    ? 0
                    : coreFrames.reduce(0.0) {
                        $0
                            + pow(
                                10,
                                Double(segment.loudnessDecibels[$1]) / 20
                            )
                    } / Double(coreFrames.count)
                let chromaWeight =
                    coreDuration * (0.01 + meanLinearLoudness)
                for pitchClass in 0..<12 {
                    mergedChroma[pitchClass] +=
                        Double(segment.chromaProfile[pitchClass])
                        * chromaWeight
                }
            }
        }

        func normalizedSeries(
            _ accumulated: [Float],
            fallback: Float = 0
        ) -> [Float] {
            accumulated.indices.map { frame in
                weightSums[frame] > 0
                    ? accumulated[frame] / weightSums[frame]
                    : fallback
            }
        }

        let beats = Self.deduplicatedTimes(
            weightedBeats,
            tolerance: dedupeTolerance
        )
        var downbeats = Self.deduplicatedTimes(
            weightedDownbeats,
            tolerance: dedupeTolerance
        )
        // Snap downbeats onto the merged beat grid so phrase phase and
        // beat candidates agree exactly.
        downbeats = downbeats.map { downbeat in
            beats.min {
                abs($0 - downbeat) < abs($1 - downbeat)
            }.flatMap { nearest in
                abs(nearest - downbeat) <= dedupeTolerance
                    ? nearest
                    : nil
            } ?? downbeat
        }
        downbeats = Self.deduplicatedTimes(
            downbeats.map { (time: $0, weight: 1) },
            tolerance: dedupeTolerance
        )
        let phraseAnchorBeatIndex =
            downbeats.first.flatMap { firstDownbeat in
                beats.indices.min {
                    abs(beats[$0] - firstDownbeat)
                        < abs(beats[$1] - firstDownbeat)
                }.flatMap { index in
                    abs(beats[index] - firstDownbeat) <= dedupeTolerance
                        ? index
                        : nil
                }
            } ?? -1

        let chromaTotal = mergedChroma.reduce(0, +)
        let chromaProfile: [Float] =
            chromaTotal > 0
            ? mergedChroma.map { Float($0 / chromaTotal) }
            : []

        return AutoMixTrackAnalysis(
            bpm:
                bpmWeight > 0
                ? bpmWeightedSum / bpmWeight
                : sorted.first?.bpm ?? 120,
            confidence:
                confidenceWeight > 0
                ? confidenceWeightedSum / confidenceWeight
                : sorted.first?.confidence ?? 0,
            beats: beats,
            downbeats: downbeats,
            regionStart: regionStart,
            normalizedEnergy: normalizedSeries(energy),
            loudnessDecibels:
                normalizedSeries(loudnessDecibels, fallback: -120),
            lowFrequencyRatios:
                normalizedSeries(lowFrequencyRatios),
            midFrequencyRatios:
                normalizedSeries(midFrequencyRatios),
            highFrequencyRatios:
                normalizedSeries(highFrequencyRatios),
            spectralNovelty:
                normalizedSeries(spectralNovelty),
            modelBeatActivations:
                normalizedSeries(modelBeatActivations),
            modelDownbeatActivations:
                normalizedSeries(modelDownbeatActivations),
            featureStatistics:
                BeatNetFeatureStatistics(
                    merging: sorted.map(\.featureStatistics)
                ),
            finalAllZeroSegmentCount:
                sorted.reduce(0) {
                    $0 + $1.finalAllZeroSegmentCount
                },
            analyzedSegmentCount:
                sorted.reduce(0) {
                    $0 + $1.analyzedSegmentCount
                },
            musicalKey:
                AutoMixKeyDetector.detect(chroma: chromaProfile),
            chromaProfile: chromaProfile,
            vocalActivity: normalizedSeries(vocalActivity),
            phraseAnchorBeatIndex: phraseAnchorBeatIndex,
            analyzedRegion: region,
            analyzedDuration: regionDuration,
            kWeightedMeanSquare: normalizedSeries(kWeightedMeanSquare),
            truePeakDecibels: sorted.map(\.truePeakDecibels).max() ?? -120
        )
    }

    /// Adds one segment's series into the weighted accumulators.
    private func accumulate(
        _ segment: AutoMixTrackAnalysis,
        startFrame: Int,
        segmentStart: TimeInterval,
        segmentEnd: TimeInterval,
        regionStart: TimeInterval,
        rampIn: TimeInterval,
        rampOut: TimeInterval,
        framesPerSecond: Double,
        weightSums: inout [Float],
        energy: inout [Float],
        loudnessDecibels: inout [Float],
        lowFrequencyRatios: inout [Float],
        midFrequencyRatios: inout [Float],
        highFrequencyRatios: inout [Float],
        spectralNovelty: inout [Float],
        modelBeatActivations: inout [Float],
        modelDownbeatActivations: inout [Float],
        vocalActivity: inout [Float],
        kWeightedMeanSquare: inout [Float]
    ) {
        let frameLimit = min(
            segment.normalizedEnergy.count,
            weightSums.count - startFrame
        )
        guard frameLimit > 0 else { return }
        for offset in 0..<frameLimit {
            let frame = startFrame + offset
            guard frame >= 0 else { continue }
            let time = regionStart + Double(frame) / framesPerSecond
            guard time <= segmentEnd else { break }
            var weight = 1.0
            if rampIn > 0 {
                weight = min(weight, (time - segmentStart) / rampIn)
            }
            if rampOut > 0 {
                weight = min(weight, (segmentEnd - time) / rampOut)
            }
            weight = min(max(weight, 0), 1)
            guard weight > 0 else { continue }
            let w = Float(weight)
            weightSums[frame] += w
            energy[frame] += w * segment.normalizedEnergy[offset]
            loudnessDecibels[frame] +=
                w * value(segment.loudnessDecibels, at: offset, fallback: -120)
            lowFrequencyRatios[frame] +=
                w * value(segment.lowFrequencyRatios, at: offset)
            midFrequencyRatios[frame] +=
                w * value(segment.midFrequencyRatios, at: offset)
            highFrequencyRatios[frame] +=
                w * value(segment.highFrequencyRatios, at: offset)
            spectralNovelty[frame] +=
                w * value(segment.spectralNovelty, at: offset)
            modelBeatActivations[frame] +=
                w * value(segment.modelBeatActivations, at: offset)
            modelDownbeatActivations[frame] +=
                w * value(segment.modelDownbeatActivations, at: offset)
            vocalActivity[frame] +=
                w * value(segment.vocalActivity, at: offset)
            kWeightedMeanSquare[frame] +=
                w * value(segment.kWeightedMeanSquare, at: offset)
        }
    }

    private func value(
        _ values: [Float],
        at index: Int,
        fallback: Float = 0
    ) -> Float {
        values.indices.contains(index) ? values[index] : fallback
    }

    /// Clusters times reported by overlapping segments: entries within
    /// `tolerance` of a cluster's first entry merge into one
    /// weight-averaged time. Distinct beats are at least ~0.24 s apart at
    /// the fastest tracked tempo, so 0.09 s cannot merge two real beats.
    /// Pure and testable.
    nonisolated static func deduplicatedTimes(
        _ weightedTimes: [(time: TimeInterval, weight: Double)],
        tolerance: TimeInterval
    ) -> [TimeInterval] {
        let sorted = weightedTimes
            .filter { $0.time.isFinite && $0.weight > 0 }
            .sorted { $0.time < $1.time }
        var result: [TimeInterval] = []
        var clusterFirst: TimeInterval?
        var clusterWeightedSum = 0.0
        var clusterWeight = 0.0
        func flush() {
            if clusterWeight > 0 {
                result.append(clusterWeightedSum / clusterWeight)
            }
            clusterFirst = nil
            clusterWeightedSum = 0
            clusterWeight = 0
        }
        for entry in sorted {
            if let first = clusterFirst,
               entry.time - first > tolerance {
                flush()
            }
            if clusterFirst == nil {
                clusterFirst = entry.time
            }
            clusterWeightedSum += entry.time * entry.weight
            clusterWeight += entry.weight
        }
        flush()
        return result
    }

    /// The compiled BeatNet model. The macOS packaging script embeds SwiftPM
    /// bundles in Contents/Resources; the iOS app carries it at its root.
    nonisolated static var bundledModelURL: URL? {
        let bundle = Bundle.main.url(forResource: "Coda_CodaCore", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? .module
        return bundle.url(forResource: "BeatNetBDA", withExtension: "mlmodelc", subdirectory: "BeatNet")
    }

    private func loadModel() throws -> MLModel {
        if let model {
            return model
        }
        guard let modelURL = Self.bundledModelURL else {
            throw AutoMixAnalysisError.modelMissing
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let loadedModel = try MLModel(
            contentsOf: modelURL,
            configuration: configuration
        )
        model = loadedModel
        return loadedModel
    }

    private func predict(
        _ features: [Float]
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let expectedCount =
            BeatNetFeatureExtractor.frameCount
                * BeatNetFeatureExtractor.featureCount
        guard features.count == expectedCount else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        let input = try MLMultiArray(
            shape: [
                1,
                NSNumber(value: BeatNetFeatureExtractor.frameCount),
                NSNumber(value: BeatNetFeatureExtractor.featureCount),
            ],
            dataType: .float32
        )
        let inputPointer = input.dataPointer.bindMemory(
            to: Float.self,
            capacity: expectedCount
        )
        features.withUnsafeBufferPointer { featuresPointer in
            guard let baseAddress = featuresPointer.baseAddress else {
                return
            }
            inputPointer.update(
                from: baseAddress,
                count: expectedCount
            )
        }
        let provider = try MLDictionaryFeatureProvider(
            dictionary: ["features": input]
        )
        return try activations(
            from: loadModel(),
            provider: provider
        )
    }

    private func activations(
        from model: MLModel,
        provider: MLFeatureProvider
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let prediction = try model.prediction(
            from: provider
        )
        guard let output = prediction.featureValue(
            for: "activations"
        )?.multiArrayValue,
              output.shape.map(\.intValue)
                == [
                    1,
                    BeatNetFeatureExtractor
                        .frameCount,
                    2,
                ] else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        let frameCount = BeatNetFeatureExtractor.frameCount
        var activations: [(Float, Float)] = []
        activations.reserveCapacity(frameCount)
        let frameStride = output.strides.count >= 2 ? output.strides[1].intValue : 2
        let channelStride = output.strides.count >= 3 ? output.strides[2].intValue : 1
        switch output.dataType {
        case .float32:
            let ptr = output.dataPointer.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                activations.append((ptr[base], ptr[base + channelStride]))
            }
        // Intel Macs have no Float16; they read such an output through `default`.
        #if arch(arm64)
        case .float16:
            let ptr = output.dataPointer.assumingMemoryBound(to: Float16.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                activations.append((Float(ptr[base]), Float(ptr[base + channelStride])))
            }
        #endif
        case .double:
            let ptr = output.dataPointer.assumingMemoryBound(to: Double.self)
            for frame in 0..<frameCount {
                let base = frame * frameStride
                activations.append((Float(ptr[base]), Float(ptr[base + channelStride])))
            }
        default:
            for frame in 0..<frameCount {
                let beat = output[[0, NSNumber(value: frame), 0]].floatValue
                let downbeat = output[[0, NSNumber(value: frame), 1]].floatValue
                activations.append((beat, downbeat))
            }
        }
        return activations
    }

    private func outputIsAllZero(
        _ activations: [
            (beat: Float, downbeat: Float)
        ]
    ) -> Bool {
        !activations.contains { activation in
            (
                activation.beat.isFinite
                    && activation.beat > 0
            )
                || (
                    activation.downbeat.isFinite
                        && activation.downbeat > 0
                )
        }
    }

    private func decodeSamples(
        for request: AutoMixAnalysisRequest,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> [Float] {
        if let stagedURL =
            stagedSourceURLs[request.songID],
           FileManager.default.fileExists(
               atPath: stagedURL.path
           ) {
            return try await decodeSamples(
                from: stagedURL,
                startTime: startTime,
                duration: duration
            )
        }

        do {
            return try await decodeSamples(
                from: request.source.url,
                startTime: startTime,
                duration: duration
            )
        } catch {
            try Task.checkCancellation()
            guard !request.source.url.isFileURL else {
                throw error
            }

            let stagedURL = try await stagedSourceURL(
                for: request
            )
            try Task.checkCancellation()
            return try await decodeSamples(
                from: stagedURL,
                startTime: startTime,
                duration: duration
            )
        }
    }

    private func stagedSourceURL(
        for request: AutoMixAnalysisRequest
    ) async throws -> URL {
        if let cachedURL =
            stagedSourceURLs[request.songID],
           FileManager.default.fileExists(
               atPath: cachedURL.path
           ) {
            return cachedURL
        }

        let temporaryURL: URL
        let response: URLResponse
        do {
            (temporaryURL, response) =
                try await URLSession.shared.download(
                    from: request.source.url
                )
        } catch let error as URLError
            where error.code == .cancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()

        if let httpResponse =
            response as? HTTPURLResponse,
           !(200..<300).contains(
               httpResponse.statusCode
           ) {
            throw AutoMixAnalysisError
                .invalidRemoteResponse
        }

        try FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
        let baseURL = stagingDirectory.appending(
            path:
                "\(request.songID)-\(UUID().uuidString)",
            directoryHint: .notDirectory
        )
        let sourceExtension =
            request.source.url.pathExtension
        let format = request.source.format ?? ""
        let pathExtension = sourceExtension.isEmpty
            ? format
            : sourceExtension
        let destinationURL = pathExtension.isEmpty
            ? baseURL
            : baseURL.appendingPathExtension(
                pathExtension
            )

        do {
            try FileManager.default.moveItem(
                at: temporaryURL,
                to: destinationURL
            )
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(
                at: destinationURL
            )
            throw error
        }

        stagedSourceURLs[request.songID] =
            destinationURL
        stagedSourceOrder.removeAll {
            $0 == request.songID
        }
        stagedSourceOrder.append(request.songID)
        removeExpiredStagedSources()
        return destinationURL
    }

    private func removeExpiredStagedSources() {
        while stagedSourceOrder.count > 3 {
            let songID =
                stagedSourceOrder.removeFirst()
            guard let url =
                stagedSourceURLs.removeValue(
                    forKey: songID
                ) else {
                continue
            }
            try? FileManager.default.removeItem(
                at: url
            )
        }
    }

    private func decodeSamples(
        from url: URL,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(
            withMediaType: .audio
        )
        guard let track = tracks.first else {
            throw AutoMixAnalysisError.audioTrackMissing
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(
                seconds: max(startTime, 0),
                preferredTimescale: 600
            ),
            duration: CMTime(
                seconds: max(duration, 0.1),
                preferredTimescale: 600
            )
        )
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey:
                    Double(BeatNetFeatureExtractor.sampleRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AutoMixAnalysisError.readerCouldNotStart
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let maximumSampleCount =
            BeatNetFeatureExtractor.sampleRate
                * Int(BeatNetFeatureExtractor.windowDuration)
        var samples: [Float] = []
        samples.reserveCapacity(maximumSampleCount)
        while reader.status == .reading,
              samples.count < maximumSampleCount {
            try Task.checkCancellation()
            guard let sampleBuffer =
                output.copyNextSampleBuffer() else {
                break
            }
            defer {
                CMSampleBufferInvalidate(sampleBuffer)
            }
            guard let blockBuffer =
                CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
            }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr,
                  let dataPointer else {
                throw AutoMixAnalysisError.invalidAudioBuffer
            }
            let availableCount =
                totalLength / MemoryLayout<Float>.stride
            let remainingCount =
                maximumSampleCount - samples.count
            let count = min(availableCount, remainingCount)
            let floats = UnsafeRawPointer(dataPointer)
                .assumingMemoryBound(to: Float.self)
            samples.append(
                contentsOf: UnsafeBufferPointer(
                    start: floats,
                    count: count
                )
            )
        }
        try Task.checkCancellation()
        if reader.status == .cancelled {
            throw CancellationError()
        }
        if reader.status == .failed {
            throw AutoMixAnalysisError.readerFailed(
                reader.error
            )
        }
        guard !samples.isEmpty else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        return samples
    }
}

nonisolated enum BeatNetTemporalDecoder {
    private static let framesPerSecond = 50.0

    static func decode(
        activations: [(beat: Float, downbeat: Float)],
        energy: [Float],
        loudnessDecibels: [Float],
        lowFrequencyRatios: [Float],
        midFrequencyRatios: [Float],
        highFrequencyRatios: [Float],
        spectralNovelty: [Float],
        chromaProfile: [Float] = [],
        vocalActivity: [Float] = [],
        kWeightedMeanSquare: [Float] = [],
        truePeakDecibels: Double = -120,
        featureStatistics: BeatNetFeatureStatistics,
        finalAllZeroSegmentCount: Int,
        analyzedSegmentCount: Int,
        regionStart: TimeInterval,
        analyzedDuration: TimeInterval = BeatNetFeatureExtractor.windowDuration
    ) -> AutoMixTrackAnalysis {
        let beatActivations = activations.map(\.beat)
        let downbeatActivations = activations.map(\.downbeat)
        let lagRange = 12...55
        // One extra lag on each side so the winning peak can be
        // interpolated even at the range edges.
        let scoredLagRange =
            (lagRange.lowerBound - 1)...(lagRange.upperBound + 1)
        let correlationScores = scoredLagRange.map { lag in
            autocorrelation(
                values: beatActivations,
                lag: lag
            )
        }
        var bestLag = lagRange.lowerBound
        var bestScore: Float = -.infinity
        for lag in lagRange {
            let score = score(
                for: lag,
                scores: correlationScores,
                lagRange: scoredLagRange
            )
            if score > bestScore {
                bestScore = score
                bestLag = lag
            }
        }
        bestLag = correctedLag(
            bestLag,
            scores: correlationScores,
            lagRange: lagRange,
            scoredLagRange: scoredLagRange
        )
        bestScore = score(
            for: bestLag,
            scores: correlationScores,
            lagRange: scoredLagRange
        )

        // Sub-lag period: parabolic interpolation of the autocorrelation
        // peak removes the BPM quantization of integer lags (at 120 BPM one
        // lag step is ~5 BPM) and, used as the beat-grid step, stops the
        // grid drifting against the true period across the window.
        let period = refinedPeriod(
            lag: bestLag,
            scores: correlationScores,
            scoredLagRange: scoredLagRange
        )
        let phase = strongestPhase(
            values: beatActivations,
            period: period
        )
        let beatFrames = refinedBeatFrames(
            values: beatActivations,
            phase: phase,
            period: period
        )
        let downbeatPhase = strongestDownbeatPhase(
            values: downbeatActivations,
            beatFrames: beatFrames
        )
        let downbeatFrames = beatFrames.enumerated()
            .compactMap { index, frame in
                index % 4 == downbeatPhase ? frame : nil
            }
        let confidence = confidence(
            beatActivations: beatActivations,
            downbeatActivations: downbeatActivations,
            beatFrames: beatFrames,
            downbeatFrames: downbeatFrames,
            correlationScore: bestScore
        )
        return AutoMixTrackAnalysis(
            bpm: framesPerSecond * 60 / period,
            confidence: confidence,
            beats: beatFrames.map {
                regionStart
                    + refinedFramePosition(
                        values: beatActivations,
                        frame: $0
                    ) / framesPerSecond
            },
            downbeats: downbeatFrames.map {
                regionStart
                    + refinedFramePosition(
                        values: beatActivations,
                        frame: $0
                    ) / framesPerSecond
            },
            regionStart: regionStart,
            normalizedEnergy: energy,
            loudnessDecibels:
                loudnessDecibels,
            lowFrequencyRatios:
                lowFrequencyRatios,
            midFrequencyRatios:
                midFrequencyRatios,
            highFrequencyRatios:
                highFrequencyRatios,
            spectralNovelty:
                spectralNovelty,
            modelBeatActivations:
                beatActivations,
            modelDownbeatActivations:
                downbeatActivations,
            featureStatistics:
                featureStatistics,
            finalAllZeroSegmentCount:
                finalAllZeroSegmentCount,
            analyzedSegmentCount:
                analyzedSegmentCount,
            musicalKey:
                AutoMixKeyDetector.detect(chroma: chromaProfile),
            chromaProfile: chromaProfile,
            vocalActivity: vocalActivity,
            phraseAnchorBeatIndex:
                downbeatFrames.isEmpty ? -1 : downbeatPhase,
            analyzedDuration: analyzedDuration,
            kWeightedMeanSquare: kWeightedMeanSquare,
            truePeakDecibels: truePeakDecibels
        )
    }

    /// Parabolic peak offset in (-0.5, 0.5) from three samples around a
    /// maximum. Returns 0 when the samples do not form a peak. Pure.
    static func parabolicPeakOffset(
        left: Double,
        center: Double,
        right: Double
    ) -> Double {
        let denominator = left - 2 * center + right
        guard denominator < 0 else { return 0 }
        let offset = 0.5 * (left - right) / denominator
        return min(max(offset, -0.5), 0.5)
    }

    private static func refinedPeriod(
        lag: Int,
        scores: [Float],
        scoredLagRange: ClosedRange<Int>
    ) -> Double {
        let offset = parabolicPeakOffset(
            left: Double(score(
                for: lag - 1,
                scores: scores,
                lagRange: scoredLagRange
            )),
            center: Double(score(
                for: lag,
                scores: scores,
                lagRange: scoredLagRange
            )),
            right: Double(score(
                for: lag + 1,
                scores: scores,
                lagRange: scoredLagRange
            ))
        )
        return Double(lag) + offset
    }

    /// Sub-frame position of an activation peak, for beat times finer than
    /// the 20 ms frame grid.
    private static func refinedFramePosition(
        values: [Float],
        frame: Int
    ) -> Double {
        guard frame > 0, frame < values.count - 1 else {
            return Double(frame)
        }
        return Double(frame)
            + parabolicPeakOffset(
                left: Double(values[frame - 1]),
                center: Double(values[frame]),
                right: Double(values[frame + 1])
            )
    }

    private static func autocorrelation(
        values: [Float],
        lag: Int
    ) -> Float {
        guard values.count > lag else { return 0 }
        var numerator: Float = 0
        var leftEnergy: Float = 0
        var rightEnergy: Float = 0
        for index in lag..<values.count {
            let left = values[index]
            let right = values[index - lag]
            numerator += left * right
            leftEnergy += left * left
            rightEnergy += right * right
        }
        return numerator
            / max(
                sqrt(leftEnergy * rightEnergy),
                .leastNonzeroMagnitude
            )
    }

    private static func correctedLag(
        _ lag: Int,
        scores: [Float],
        lagRange: ClosedRange<Int>,
        scoredLagRange: ClosedRange<Int>
    ) -> Int {
        let bpm = framesPerSecond * 60 / Double(lag)
        if bpm > 180 {
            let slowerLag = lag * 2
            if lagRange.contains(slowerLag),
               score(
                   for: slowerLag,
                   scores: scores,
                   lagRange: scoredLagRange
               ) >= score(
                   for: lag,
                   scores: scores,
                   lagRange: scoredLagRange
               ) * 0.86 {
                return slowerLag
            }
        } else if bpm < 75 {
            let fasterLag = lag / 2
            if lagRange.contains(fasterLag),
               score(
                   for: fasterLag,
                   scores: scores,
                   lagRange: scoredLagRange
               ) >= score(
                   for: lag,
                   scores: scores,
                   lagRange: scoredLagRange
               ) * 0.9 {
                return fasterLag
            }
        }
        return lag
    }

    private static func score(
        for lag: Int,
        scores: [Float],
        lagRange: ClosedRange<Int>
    ) -> Float {
        let index = lag - lagRange.lowerBound
        guard scores.indices.contains(index) else { return 0 }
        return scores[index]
    }

    /// Best integer phase (0..<period) for a fractional-period grid,
    /// scoring activations at the rounded grid positions.
    private static func strongestPhase(
        values: [Float],
        period: Double
    ) -> Int {
        var bestPhase = 0
        var bestScore: Float = -.infinity
        for phase in 0..<max(Int(period.rounded()), 1) {
            var score: Float = 0
            var position = Double(phase)
            while position < Double(values.count) {
                let frame = min(
                    Int(position.rounded()),
                    values.count - 1
                )
                score += values[frame]
                position += period
            }
            if score > bestScore {
                bestScore = score
                bestPhase = phase
            }
        }
        return bestPhase
    }

    private static func refinedBeatFrames(
        values: [Float],
        phase: Int,
        period: Double
    ) -> [Int] {
        var frames: [Int] = []
        var nominalPosition = Double(phase)
        while nominalPosition < Double(values.count) {
            let nominalFrame = Int(nominalPosition.rounded())
            let lowerBound = max(nominalFrame - 2, 0)
            let upperBound = min(
                nominalFrame + 2,
                values.count - 1
            )
            if lowerBound <= upperBound,
               let frame = (lowerBound...upperBound).max(
                   by: { values[$0] < values[$1] }
               ),
               frames.last != frame {
                frames.append(frame)
            }
            nominalPosition += period
        }
        return frames
    }

    /// Which beat of the 4-beat bar is the downbeat, by mean downbeat
    /// activation (mean, not sum, so a phase with one extra beat at the
    /// window edge is not favoured). This anchors phrase phase: beat index
    /// `downbeatPhase` is bar 1 beat 1.
    private static func strongestDownbeatPhase(
        values: [Float],
        beatFrames: [Int]
    ) -> Int {
        guard !beatFrames.isEmpty else { return 0 }
        return (0..<4).max { left, right in
            meanDownbeatActivation(
                values: values,
                beatFrames: beatFrames,
                phase: left
            ) < meanDownbeatActivation(
                values: values,
                beatFrames: beatFrames,
                phase: right
            )
        } ?? 0
    }

    private static func meanDownbeatActivation(
        values: [Float],
        beatFrames: [Int],
        phase: Int
    ) -> Float {
        let indices = stride(
            from: phase,
            to: beatFrames.count,
            by: 4
        )
        var sum: Float = 0
        var count = 0
        for index in indices {
            sum += values[beatFrames[index]]
            count += 1
        }
        return count > 0 ? sum / Float(count) : 0
    }

    private static func confidence(
        beatActivations: [Float],
        downbeatActivations: [Float],
        beatFrames: [Int],
        downbeatFrames: [Int],
        correlationScore: Float
    ) -> Double {
        let background = beatActivations.reduce(0, +)
            / Float(max(beatActivations.count, 1))
        let beatMean = beatFrames.reduce(Float.zero) {
            $0 + beatActivations[$1]
        } / Float(max(beatFrames.count, 1))
        let downbeatMean = downbeatFrames.reduce(Float.zero) {
            $0 + downbeatActivations[$1]
        } / Float(max(downbeatFrames.count, 1))
        let contrast = max(
            (beatMean - background)
                / max(1 - background, 0.01),
            0
        )
        let value =
            contrast * 0.5
            + max(correlationScore, 0) * 0.35
            + downbeatMean * 0.15
        return Double(min(max(value, 0), 1))
    }
}
