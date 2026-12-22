import AVFoundation
import Foundation
import os

/// Per-track loudness normalization toward a single target, the way the
/// official apps do it: quiet tracks are lifted, loud tracks pulled down,
/// so consecutive songs sit at roughly the same perceived volume.
///
/// Measurement piggybacks on the spectrum sample tap: mean-square frames
/// at 50 Hz accumulate while a track plays and, once enough audio has
/// been heard, the gated integrated loudness (BS.1770 style, same math
/// the AutoMix analyzer uses) is stored per track. The next play of that
/// track applies its gain from the first sample. Tracks the AutoMix
/// analyzer already measured seed the same cache through `record`.
///
/// Gain is clamped and peak-aware: never more than +3 dB of lift, never
/// past a -1 dBTP ceiling when a peak estimate is known, and the engine
/// volume ceiling of 1 still applies on top of the user's volume, so a
/// lift only takes effect within the headroom the user volume leaves.
@MainActor
final class LoudnessNormalizer {
    static let shared = LoudnessNormalizer()

    /// Apple Music normalizes near -16 LUFS, Spotify/QQ near -14; -14
    /// matches the louder official baseline users compare against.
    static let targetLUFS = -14.0
    private static let maximumLiftDecibels = 3.0
    private static let maximumCutDecibels = -12.0
    private static let peakCeilingDecibels = -1.0
    /// Seconds of audio before a measurement is trusted enough to store
    /// and to adjust the playing track.
    private static let minimumMeasurementSeconds = 12.0
    private static let framesPerSecond = 50.0
    private static let cacheKey = "loudness.trackLUFS.v1"
    private static let maximumCachedTracks = 2000

    /// Linear gain for the current track; 1 when disabled or unknown.
    private(set) var currentGain: Float = 1
    var onGainChanged: (() -> Void)?

    private var currentTrackID: Int?
    /// Read on the audio thread by the wrapped sink before it hops to the
    /// main actor: once the track is measured (or normalization is off),
    /// buffers cost one lock read and no main-actor task at all.
    private nonisolated let measurementGate = OSAllocatedUnfairLock(initialState: false)
    /// Stamped into each wrapped sink; buffers queued before a track
    /// change are dropped instead of polluting the next measurement.
    private var measurementGeneration: UInt = 0
    private var meanSquareFrames: [Double] = []
    private var frameAccumulator = 0.0
    private var frameSampleCount = 0
    private var measuredThisTrack = false
    private var cache: [String: Double]
    private var cacheOrder: [String]

    private init() {
        let defaults = UserDefaults.standard
        cache = defaults.dictionary(forKey: Self.cacheKey) as? [String: Double] ?? [:]
        cacheOrder = Array(cache.keys)
    }

    var isEnabled: Bool { SettingsManager.shared.loudnessNormalization }

    /// Call when a track is installed for playback. Applies the cached
    /// gain immediately; unknown tracks start at unity and are measured.
    func beginTrack(id: Int) {
        currentTrackID = id
        measurementGeneration &+= 1
        meanSquareFrames = []
        frameAccumulator = 0
        frameSampleCount = 0
        measuredThisTrack = cache[String(id)] != nil
        refreshMeasurementGate()
        updateGain()
    }

    /// Seeds the cache from an existing analysis (AutoMix), so a track
    /// analyzed for a transition needs no second measurement.
    func record(trackID: Int, integratedLUFS: Double, truePeakDecibels: Double? = nil) {
        store(trackID: trackID, lufs: integratedLUFS)
        if trackID == currentTrackID {
            // The analyzer's measurement stands; the tap need not re-measure.
            measuredThisTrack = true
            refreshMeasurementGate()
            updateGain(peakDecibels: truePeakDecibels)
        }
    }

    func refreshEnabled() {
        refreshMeasurementGate()
        updateGain()
    }

    private func refreshMeasurementGate() {
        let needed = isEnabled && !measuredThisTrack && currentTrackID != nil
        measurementGate.withLock { $0 = needed }
    }

    /// Wraps the spectrum sink so measurement shares its tap. The buffer
    /// is pre-gain (deck input), so the measurement is of the source.
    /// Call after `beginTrack`: the sink is stamped with that track's
    /// measurement generation.
    func wrapping(_ sink: @escaping (AVAudioPCMBuffer) -> Void) -> (AVAudioPCMBuffer) -> Void {
        let gate = measurementGate
        let generation = measurementGeneration
        return { [weak self] buffer in
            sink(buffer)
            guard gate.withLock({ $0 }) else { return }
            Task { @MainActor in self?.consume(buffer, generation: generation) }
        }
    }

    private func consume(_ buffer: AVAudioPCMBuffer, generation: UInt) {
        guard generation == measurementGeneration,
              isEnabled, !measuredThisTrack, currentTrackID != nil,
              let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0 else { return }
        let samplesPerFrame = max(Int(buffer.format.sampleRate / Self.framesPerSecond), 1)
        var index = 0
        while index < frames {
            let take = min(samplesPerFrame - frameSampleCount, frames - index)
            var sum = 0.0
            for channel in 0..<channelCount {
                let data = channels[channel]
                for offset in index..<(index + take) {
                    let sample = Double(data[offset])
                    sum += sample * sample
                }
            }
            // Stereo sum, matching the BS.1770 channel weighting closely
            // enough for a per-track gain.
            frameAccumulator += sum
            frameSampleCount += take
            index += take
            if frameSampleCount >= samplesPerFrame {
                meanSquareFrames.append(frameAccumulator / Double(samplesPerFrame))
                frameAccumulator = 0
                frameSampleCount = 0
            }
        }
        let seconds = Double(meanSquareFrames.count) / Self.framesPerSecond
        guard seconds >= Self.minimumMeasurementSeconds,
              let trackID = currentTrackID,
              let lufs = AutoMixTrackAnalysis.gatedLUFS(meanSquare: meanSquareFrames)
        else { return }
        measuredThisTrack = true
        refreshMeasurementGate()
        store(trackID: trackID, lufs: lufs)
        updateGain()
    }

    private func updateGain(peakDecibels: Double? = nil) {
        var gain: Float = 1
        if isEnabled, let trackID = currentTrackID,
           let lufs = cache[String(trackID)] {
            var decibels = Self.targetLUFS - lufs
            decibels = min(max(decibels, Self.maximumCutDecibels), Self.maximumLiftDecibels)
            if let peakDecibels {
                decibels = min(decibels, Self.peakCeilingDecibels - peakDecibels)
            }
            gain = Float(pow(10, decibels / 20))
        }
        guard gain != currentGain else { return }
        currentGain = gain
        onGainChanged?()
    }

    private func store(trackID: Int, lufs: Double) {
        let key = String(trackID)
        if cache[key] == nil { cacheOrder.append(key) }
        cache[key] = lufs
        while cacheOrder.count > Self.maximumCachedTracks {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
        UserDefaults.standard.set(cache, forKey: Self.cacheKey)
    }
}
