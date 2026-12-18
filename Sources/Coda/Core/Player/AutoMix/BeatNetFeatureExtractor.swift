// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Accelerate
import Foundation

nonisolated struct BeatNetFeatures: Sendable {
    let values: [Float]
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
    /// 12 pitch classes (0 = C), folded from the same 136-band log-frequency
    /// spectrum that feeds the model and normalized to sum to 1. All zero
    /// when the window carries no pitched energy.
    var chromaProfile: [Float] = []
    /// Per-frame vocal-activity proxy in 0...1 (mid-band share + novelty,
    /// gated by energy); see `makeVocalActivity`.
    var vocalActivity: [Float] = []
    /// Per-frame K-weighted mean square (BS.1770) at 50 fps, mono.
    var kWeightedMeanSquare: [Float] = []
    /// Estimated true peak in dBTP; -120 for silence.
    var truePeakDecibels: Double = -120
}

nonisolated enum BeatNetFeatureExtractorError: Error {
    case unableToCreateFFT
}

nonisolated final class BeatNetFeatureExtractor {
    static let sampleRate = 22_050
    static let frameCount = 1_600
    static let featureCount = 272
    static let windowDuration: TimeInterval = 32

    private static let frameSize = 1_411
    private static let hopSize = 441
    private static let fftSize = 2_048
    private static let fftBinCount = fftSize / 2
    private static let bandCount = featureCount / 2

    private struct WeightedBin {
        let index: Int
        let weight: Float
    }

    /// One filter as a run of consecutive bins and their weights in
    /// `filterWeights`, so each band is a single dot product.
    private struct FilterSpan {
        let bin: Int
        let weight: Int
        let count: Int
    }

    private let fftSetup: FFTSetup
    private let window: [Float]
    private let filterSpans: [FilterSpan]
    private let filterWeights: [Float]
    /// Bands below 250 Hz, then up to 4 kHz; the rest are high. The centres
    /// rise with the band index, so each group is a run of bands.
    private let filterGroups: (low: Int, mid: Int)
    /// Per-band chroma folding weights, parallel to the 136 bands.
    private let chromaBandWeights: [(pitchClass: Int, weight: Float)]
    /// Contiguous run of bands whose centres lie in the vocal range.
    private let vocalBandRange: Range<Int>

    init() throws {
        let log2Size = vDSP_Length(log2(Float(Self.fftSize)))
        guard let fftSetup = vDSP_create_fftsetup(
            log2Size,
            FFTRadix(kFFTRadix2)
        ) else {
            throw BeatNetFeatureExtractorError.unableToCreateFFT
        }
        self.fftSetup = fftSetup
        window = vDSP.window(
            ofType: Float.self,
            usingSequence: .hanningDenormalized,
            count: Self.frameSize,
            isHalfWindow: false
        )
        let filterBank = Self.makeFilters()
        var spans: [FilterSpan] = []
        var weights: [Float] = []
        for filter in filterBank.filters {
            // Each filter covers consecutive bins (`makeFilters`).
            for (offset, bin) in filter.enumerated() where offset > 0 {
                precondition(bin.index == filter[offset - 1].index + 1)
            }
            spans.append(FilterSpan(bin: filter.first?.index ?? 0, weight: weights.count, count: filter.count))
            weights += filter.map(\.weight)
        }
        filterSpans = spans
        filterWeights = weights
        let centers = filterBank.centerFrequencies
        precondition(zip(centers, centers.dropFirst()).allSatisfy { $0 < $1 })
        let low = centers.filter { $0 < 250 }.count
        filterGroups = (low, centers.filter { $0 >= 250 && $0 < 4_000 }.count)
        chromaBandWeights = Self.makeChromaBandWeights(centerFrequencies: centers)
        let vocalStart = centers.firstIndex { $0 >= 300 } ?? centers.count
        let vocalEnd = centers.firstIndex { $0 > 3_400 } ?? centers.count
        vocalBandRange = vocalStart..<max(vocalEnd, vocalStart)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func extract(from inputSamples: [Float]) -> BeatNetFeatures {
        let requiredSamples =
            Self.sampleRate * Int(Self.windowDuration)
        var samples = Array(inputSamples.prefix(requiredSamples))
        if samples.count < requiredSamples {
            samples.append(
                contentsOf: repeatElement(
                    0,
                    count: requiredSamples - samples.count
                )
            )
        }

        var featureValues = [Float](
            repeating: 0,
            count: Self.frameCount * Self.featureCount
        )
        var rawEnergy = [Float](
            repeating: 0,
            count: Self.frameCount
        )
        var lowFrequencyRatios = rawEnergy
        var midFrequencyRatios = rawEnergy
        var highFrequencyRatios = rawEnergy
        var rawSpectralFlux = rawEnergy
        var previousBands = [Float](
            repeating: 0,
            count: Self.bandCount
        )
        var fftInput = [Float](
            repeating: 0,
            count: Self.fftSize
        )
        var real = [Float](
            repeating: 0,
            count: Self.fftBinCount
        )
        var imaginary = [Float](
            repeating: 0,
            count: Self.fftBinCount
        )
        var magnitudes = [Float](
            repeating: 0,
            count: Self.fftBinCount
        )

        var chroma = [Double](repeating: 0, count: 12)
        var vocalBandShares = rawEnergy
        var bandMagnitudes = [Float](repeating: 0, count: Self.bandCount)
        var bandDeltas = [Float](repeating: 0, count: Self.bandCount)
        let bandCount = Self.bandCount
        let bandLength = vDSP_Length(bandCount)
        let lowBands = filterGroups.low
        let midBands = filterGroups.mid
        let highBands = bandCount - lowBands - midBands

        // Whole-frame vector operations: this runs 1,600 frames per 32-second
        // window, and per-sample Swift loops dominated the analysis.
        for frameIndex in 0..<Self.frameCount {
            let referenceSample = frameIndex * Self.hopSize
            let startSample =
                referenceSample - Self.frameSize / 2
            // The part of the frame that lies inside the samples; the rest
            // stays zero, as samples outside the window read as silence.
            let first = max(startSample, 0)
            let last = min(startSample + Self.frameSize, samples.count)
            var energy: Float = 0
            fftInput.withUnsafeMutableBufferPointer { input in
                vDSP_vclr(input.baseAddress!, 1, vDSP_Length(input.count))
                guard last > first else { return }
                let count = vDSP_Length(last - first)
                samples.withUnsafeBufferPointer { source in
                    window.withUnsafeBufferPointer { window in
                        vDSP_vmul(source.baseAddress! + first, 1,
                                  window.baseAddress! + (first - startSample), 1,
                                  input.baseAddress! + (first - startSample), 1, count)
                        vDSP_svesq(source.baseAddress! + first, 1, &energy, count)
                    }
                }
            }
            rawEnergy[frameIndex] =
                sqrt(energy / Float(Self.frameSize))

            transform(
                input: &fftInput,
                real: &real,
                imaginary: &imaginary,
                magnitudes: &magnitudes
            )

            let featureOffset =
                frameIndex * Self.featureCount
            var spectralFlux: Float = 0
            var lowMagnitude: Float = 0
            var midMagnitude: Float = 0
            var highMagnitude: Float = 0
            magnitudes.withUnsafeBufferPointer { magnitudes in
                filterWeights.withUnsafeBufferPointer { weights in
                    bandMagnitudes.withUnsafeMutableBufferPointer { bands in
                        filterSpans.withUnsafeBufferPointer { spans in
                            for band in 0..<bandCount {
                                let span = spans[band]
                                var value: Float = 0
                                if span.count > 0 {
                                    vDSP_dotpr(magnitudes.baseAddress! + span.bin, 1,
                                               weights.baseAddress! + span.weight, 1,
                                               &value, vDSP_Length(span.count))
                                }
                                bands[band] = value + 1
                            }
                        }
                    }
                }
            }
            // Fold this frame's spectrum into chroma and measure the vocal
            // band's share of total magnitude, reusing the band magnitudes
            // already computed for the model (bandMagnitudes holds
            // magnitude + 1). 136 simple iterations per frame next to the
            // FFT, so the added cost is negligible.
            Self.foldChroma(
                bandMagnitudes: bandMagnitudes,
                weights: chromaBandWeights,
                into: &chroma
            )
            var vocalMagnitude: Float = 0
            var totalMagnitude: Float = 0
            bandMagnitudes.withUnsafeBufferPointer { bands in
                if !vocalBandRange.isEmpty {
                    vDSP_sve(
                        bands.baseAddress! + vocalBandRange.lowerBound,
                        1,
                        &vocalMagnitude,
                        vDSP_Length(vocalBandRange.count)
                    )
                    vocalMagnitude -= Float(vocalBandRange.count)
                }
                vDSP_sve(
                    bands.baseAddress!,
                    1,
                    &totalMagnitude,
                    bandLength
                )
                totalMagnitude -= Float(bandCount)
            }
            vocalBandShares[frameIndex] =
                totalMagnitude > 0
                ? min(max(vocalMagnitude / totalMagnitude, 0), 1)
                : 0

            featureValues.withUnsafeMutableBufferPointer { features in
                bandMagnitudes.withUnsafeMutableBufferPointer { bands in
                    bandDeltas.withUnsafeMutableBufferPointer { deltas in
                        previousBands.withUnsafeMutableBufferPointer { previous in
                            let logarithms = features.baseAddress! + featureOffset
                            let positive = logarithms + bandCount
                            var count = Int32(bandCount)
                            vvlog10f(logarithms, bands.baseAddress!, &count)
                            // max(log - previous, 0)
                            vDSP_vsub(previous.baseAddress!, 1, logarithms, 1,
                                      deltas.baseAddress!, 1, bandLength)
                            var zero: Float = 0
                            vDSP_vthres(deltas.baseAddress!, 1, &zero, positive, 1, bandLength)
                            vDSP_sve(positive, 1, &spectralFlux, bandLength)
                            previous.baseAddress!.update(from: logarithms, count: bandCount)
                            if lowBands > 0 {
                                vDSP_sve(logarithms, 1, &lowMagnitude, vDSP_Length(lowBands))
                            }
                            if midBands > 0 {
                                vDSP_sve(logarithms + lowBands, 1, &midMagnitude, vDSP_Length(midBands))
                            }
                            if highBands > 0 {
                                vDSP_sve(logarithms + lowBands + midBands, 1, &highMagnitude,
                                         vDSP_Length(highBands))
                            }
                        }
                    }
                }
            }

            let lowAverage =
                lowMagnitude
                    / Float(max(lowBands, 1))
            let midAverage =
                midMagnitude
                    / Float(max(midBands, 1))
            let highAverage =
                highMagnitude
                    / Float(max(highBands, 1))
            let spectralTotal = max(
                lowAverage + midAverage + highAverage,
                .leastNonzeroMagnitude
            )
            lowFrequencyRatios[frameIndex] =
                lowAverage / spectralTotal
            midFrequencyRatios[frameIndex] =
                midAverage / spectralTotal
            highFrequencyRatios[frameIndex] =
                highAverage / spectralTotal
            rawSpectralFlux[frameIndex] =
                frameIndex == 0
                ? 0
                : spectralFlux
        }

        let normalizedEnergy =
            Self.normalizeEnergy(rawEnergy)
        let spectralNovelty =
            Self.makeSpectralNovelty(
                spectralFlux:
                    rawSpectralFlux,
                normalizedEnergy:
                    normalizedEnergy
            )
        let chromaTotal = chroma.reduce(0, +)
        let loudness = Self.kWeightedLoudness(samples: samples)
        return BeatNetFeatures(
            values: featureValues,
            normalizedEnergy: normalizedEnergy,
            loudnessDecibels:
                rawEnergy.map(Self.decibels),
            lowFrequencyRatios:
                lowFrequencyRatios,
            midFrequencyRatios:
                midFrequencyRatios,
            highFrequencyRatios:
                highFrequencyRatios,
            spectralNovelty:
                spectralNovelty,
            chromaProfile:
                chromaTotal > 0
                ? chroma.map { Float($0 / chromaTotal) }
                : [Float](repeating: 0, count: 12),
            vocalActivity:
                Self.makeVocalActivity(
                    vocalBandShares: vocalBandShares,
                    normalizedEnergy: normalizedEnergy,
                    spectralNovelty: spectralNovelty
                ),
            kWeightedMeanSquare: loudness.meanSquare,
            truePeakDecibels: loudness.truePeakDecibels
        )
    }

    /// Chroma folding weights for the log-frequency bands. Only centres in
    /// 55 Hz...4 kHz contribute (below that pitch is muddy, above it mostly
    /// harmonics and air). Bands sit roughly a quarter-tone apart, so a
    /// triangular tuning weight `max(0, 1 - 2 * offset)` keeps bands near a
    /// semitone centre and drops the ones halfway between two pitch classes,
    /// which would otherwise smear the profile. Pure and testable.
    static func makeChromaBandWeights(
        centerFrequencies: [Double]
    ) -> [(pitchClass: Int, weight: Float)] {
        centerFrequencies.map { frequency in
            guard frequency >= 55, frequency <= 4_000 else {
                return (pitchClass: 0, weight: 0)
            }
            let midi = 69 + 12 * log2(frequency / 440)
            let nearest = midi.rounded()
            let offset = abs(midi - nearest)
            let weight = max(0, 1 - 2 * offset)
            let pitchClass = ((Int(nearest) % 12) + 12) % 12
            return (pitchClass: pitchClass, weight: Float(weight))
        }
    }

    /// Accumulates one frame of band magnitudes (`magnitude + 1`, as stored
    /// for the log features) into a 12-bin chroma profile. Square-root
    /// compression keeps a loud bass note from swamping the harmony.
    static func foldChroma(
        bandMagnitudes: [Float],
        weights: [(pitchClass: Int, weight: Float)],
        into chroma: inout [Double]
    ) {
        guard chroma.count == 12 else { return }
        for (band, entry) in weights.enumerated()
        where entry.weight > 0 && band < bandMagnitudes.count {
            let magnitude = max(bandMagnitudes[band] - 1, 0)
            if magnitude > 0 {
                chroma[entry.pitchClass] +=
                    Double(entry.weight * sqrt(magnitude))
            }
        }
    }

    /// Vocal-activity proxy in 0...1 per frame. Singing concentrates energy
    /// in the 300 Hz...3.4 kHz band and articulates (novelty), while silence
    /// or a bass-heavy drop should read low, hence the energy gate:
    /// `sqrt(energy) * (0.65 * clamp(2 * vocalBandShare) + 0.35 * novelty)`,
    /// smoothed over ±0.24 s so phrase-level scoring is stable. This is an
    /// approximation for transition scoring, not a vocal detector. Pure.
    static func makeVocalActivity(
        vocalBandShares: [Float],
        normalizedEnergy: [Float],
        spectralNovelty: [Float]
    ) -> [Float] {
        let count = min(
            vocalBandShares.count,
            normalizedEnergy.count,
            spectralNovelty.count
        )
        guard count > 0 else { return [] }
        let raw = (0..<count).map { index -> Float in
            let share = min(max(vocalBandShares[index] * 2, 0), 1)
            let novelty = min(max(spectralNovelty[index], 0), 1)
            let gate = sqrt(min(max(normalizedEnergy[index], 0), 1))
            return min(max(gate * (0.65 * share + 0.35 * novelty), 0), 1)
        }
        return movingAverage(raw, radius: 12).map {
            min(max($0, 0), 1)
        }
    }

    private func transform(
        input: inout [Float],
        real: inout [Float],
        imaginary: inout [Float],
        magnitudes: inout [Float]
    ) {
        let log2Size = vDSP_Length(log2(Float(Self.fftSize)))
        input.withUnsafeMutableBufferPointer { inputBuffer in
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer {
                    imaginaryBuffer in
                    guard let inputBase = inputBuffer.baseAddress,
                          let realBase = realBuffer.baseAddress,
                          let imaginaryBase =
                              imaginaryBuffer.baseAddress else {
                        return
                    }
                    var split = DSPSplitComplex(
                        realp: realBase,
                        imagp: imaginaryBase
                    )
                    inputBase.withMemoryRebound(
                        to: DSPComplex.self,
                        capacity: Self.fftBinCount
                    ) { complexInput in
                        vDSP_ctoz(
                            complexInput,
                            2,
                            &split,
                            1,
                            vDSP_Length(Self.fftBinCount)
                        )
                    }
                    vDSP_fft_zrip(
                        fftSetup,
                        &split,
                        1,
                        log2Size,
                        FFTDirection(FFT_FORWARD)
                    )
                    vDSP_zvabs(
                        &split,
                        1,
                        &magnitudes,
                        1,
                        vDSP_Length(Self.fftBinCount)
                    )
                }
            }
        }

        var scale: Float = 0.5
        vDSP_vsmul(
            magnitudes,
            1,
            &scale,
            &magnitudes,
            1,
            vDSP_Length(magnitudes.count)
        )
        magnitudes[0] = abs(real[0]) * scale
    }

    private static func makeFilters() -> (
        filters: [[WeightedBin]],
        centerFrequencies: [Double]
    ) {
        let originalBinCount = 705
        let originalFFTSize = originalBinCount * 2
        let originalBinSpacing =
            Double(sampleRate) / Double(originalFFTSize)
        let left = Int(
            floor(log2(30.0 / 440.0) * 24)
        )
        let right = Int(
            ceil(log2(17_000.0 / 440.0) * 24)
        )
        let centerFrequencies = (left..<right)
            .map { exponent in
                440 * pow(
                    2,
                    Double(exponent) / 24
                )
            }
            .filter { $0 >= 30 && $0 <= 17_000 }
        var originalBins: [Int] = []
        for frequency in centerFrequencies {
            let bin = min(
                max(
                    Int(
                        (frequency / originalBinSpacing)
                            .rounded()
                    ),
                    1
                ),
                originalBinCount - 1
            )
            if originalBins.last != bin {
                originalBins.append(bin)
            }
        }

        let fftBinSpacing =
            Double(sampleRate) / Double(fftSize)
        var filters: [[WeightedBin]] = []
        var filterCenterFrequencies: [Double] = []
        for index in 0..<(originalBins.count - 2) {
            let originalStart = originalBins[index]
            let originalCenter = originalBins[index + 1]
            let originalStop = originalBins[index + 2]
            let start = Int(
                (
                    Double(originalStart)
                        * originalBinSpacing
                        / fftBinSpacing
                ).rounded()
            )
            let center = Int(
                (
                    Double(originalCenter)
                        * originalBinSpacing
                        / fftBinSpacing
                ).rounded()
            )
            let stop = Int(
                (
                    Double(originalStop)
                        * originalBinSpacing
                        / fftBinSpacing
                ).rounded()
            )
            var weights: [WeightedBin] = []
            for bin in start..<stop where bin < fftBinCount {
                let value: Float
                if bin < center {
                    value = Float(bin - start)
                        / Float(max(center - start, 1))
                } else {
                    value = Float(stop - bin)
                        / Float(max(stop - center, 1))
                }
                if value > 0 {
                    weights.append(
                        WeightedBin(
                            index: bin,
                            weight: value
                        )
                    )
                }
            }
            let weightSum = weights.reduce(0) {
                $0 + $1.weight
            }
            filters.append(
                weights.map {
                    WeightedBin(
                        index: $0.index,
                        weight: $0.weight
                            / max(weightSum, .leastNonzeroMagnitude)
                    )
                }
            )
            filterCenterFrequencies.append(
                Double(originalCenter)
                    * originalBinSpacing
            )
        }
        precondition(filters.count == bandCount)
        precondition(
            filterCenterFrequencies.count
                == bandCount
        )
        return (
            filters,
            filterCenterFrequencies
        )
    }

    private static func makeSpectralNovelty(
        spectralFlux: [Float],
        normalizedEnergy: [Float]
    ) -> [Float] {
        let normalizedFlux =
            normalizeEnergy(spectralFlux)
        let smoothedEnergy = movingAverage(
            normalizedEnergy,
            radius: 10
        )
        let comparisonOffset = 25
        let combined = normalizedFlux.indices.map {
            index in
            let previousIndex = max(
                index - comparisonOffset,
                0
            )
            let energyChange = abs(
                smoothedEnergy[index]
                    - smoothedEnergy[previousIndex]
            )
            return normalizedFlux[index] * 0.72
                + energyChange * 0.28
        }
        return normalizeEnergy(combined)
    }

    private static func movingAverage(
        _ values: [Float],
        radius: Int
    ) -> [Float] {
        guard !values.isEmpty else { return [] }
        var prefix = [Float](
            repeating: 0,
            count: values.count + 1
        )
        for index in values.indices {
            prefix[index + 1] =
                prefix[index] + values[index]
        }
        return values.indices.map { index in
            let lowerBound = max(index - radius, 0)
            let upperBound = min(
                index + radius + 1,
                values.count
            )
            return (
                prefix[upperBound]
                    - prefix[lowerBound]
            ) / Float(
                max(upperBound - lowerBound, 1)
            )
        }
    }

    /// BS.1770 K-weighting over the mono window: the pre-filter high
    /// shelf (f0 1681.97 Hz, +4 dB) cascaded with the RLB high-pass
    /// (f0 38.135 Hz), coefficients from the RBJ biquad formulas at this
    /// sample rate. Returns per-frame (50 fps) mean square of the
    /// filtered signal and an estimated true peak: sample peak plus a
    /// parabolic inter-sample overshoot allowance, capped at +1 dB.
    static func kWeightedLoudness(
        samples: [Float]
    ) -> (meanSquare: [Float], truePeakDecibels: Double) {
        func biquad(
            shelf: Bool
        ) -> (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
            let sampleRate = Double(Self.sampleRate)
            if shelf {
                let frequency = 1_681.974_450_955_533
                let gain = pow(10.0, 3.999_843_853_973_347 / 20)
                let q = 0.707_175_236_955_419_6
                let omega = 2 * Double.pi * frequency / sampleRate
                let alpha = sin(omega) / (2 * q)
                let cosOmega = cos(omega)
                let sqrtGain = sqrt(gain)
                let a0 = (gain + 1) - (gain - 1) * cosOmega
                    + 2 * sqrtGain * alpha
                return (
                    ((gain + 1) + (gain - 1) * cosOmega
                        + 2 * sqrtGain * alpha) / a0,
                    (-2 * ((gain - 1) + (gain + 1) * cosOmega)) / a0,
                    ((gain + 1) + (gain - 1) * cosOmega
                        - 2 * sqrtGain * alpha) / a0,
                    (2 * ((gain - 1) - (gain + 1) * cosOmega)) / a0,
                    ((gain + 1) - (gain - 1) * cosOmega
                        - 2 * sqrtGain * alpha) / a0
                )
            }
            let frequency = 38.135_470_876_024_44
            let q = 0.500_327_037_323_877_3
            let omega = 2 * Double.pi * frequency / sampleRate
            let alpha = sin(omega) / (2 * q)
            let cosOmega = cos(omega)
            let a0 = 1 + alpha
            return (
                1 / a0, -2 / a0, 1 / a0,
                (-2 * cosOmega) / a0,
                (1 - alpha) / a0
            )
        }
        let shelf = biquad(shelf: true)
        let rlb = biquad(shelf: false)
        var meanSquare = [Float](repeating: 0, count: Self.frameCount)
        var shelfState = (x1: 0.0, x2: 0.0, y1: 0.0, y2: 0.0)
        var rlbState = (x1: 0.0, x2: 0.0, y1: 0.0, y2: 0.0)
        var peak = 0.0
        var previous: Float = 0
        var beforePrevious: Float = 0
        var overshoot = 0.0
        for (index, sample) in samples.enumerated() {
            let input = Double(sample)
            let shelfOut = shelf.b0 * input + shelf.b1 * shelfState.x1
                + shelf.b2 * shelfState.x2
                - shelf.a1 * shelfState.y1 - shelf.a2 * shelfState.y2
            shelfState = (input, shelfState.x1, shelfOut, shelfState.y1)
            let filtered = rlb.b0 * shelfOut + rlb.b1 * rlbState.x1
                + rlb.b2 * rlbState.x2
                - rlb.a1 * rlbState.y1 - rlb.a2 * rlbState.y2
            rlbState = (shelfOut, rlbState.x1, filtered, rlbState.y1)
            let frame = min(index / Self.hopSize, Self.frameCount - 1)
            meanSquare[frame] += Float(filtered * filtered / Double(Self.hopSize))
            let magnitude = abs(input)
            if magnitude > peak { peak = magnitude }
            // Parabolic peak between samples around a local maximum.
            let center = abs(previous)
            if center >= abs(beforePrevious), Double(center) >= magnitude, center > 0 {
                let denominator = Double(beforePrevious) - 2 * Double(previous)
                    + input
                if denominator != 0 {
                    let offset = 0.5 * (Double(beforePrevious) - input)
                        / denominator
                    if abs(offset) <= 0.5 {
                        let interpolated = abs(
                            Double(previous)
                                - 0.25 * (Double(beforePrevious) - input) * offset)
                        overshoot = max(overshoot, interpolated)
                    }
                }
            }
            beforePrevious = previous
            previous = sample
        }
        let truePeak = max(peak, min(overshoot, peak * 1.122))
        return (
            meanSquare,
            truePeak > 0 ? 20 * log10(truePeak) : -120
        )
    }

    private static func decibels(
        _ rootMeanSquare: Float
    ) -> Float {
        max(
            20
                * log10f(
                    max(
                        rootMeanSquare,
                        0.000_001
                    )
                ),
            -120
        )
    }

    private static func normalizeEnergy(
        _ values: [Float]
    ) -> [Float] {
        let sorted = values.sorted()
        guard let maximum = sorted.last, maximum > 0 else {
            return values
        }
        let highIndex = min(
            Int(Double(sorted.count - 1) * 0.9),
            sorted.count - 1
        )
        let reference = max(
            sorted[highIndex],
            maximum * 0.25,
            .leastNonzeroMagnitude
        )
        return values.map {
            min(max($0 / reference, 0), 1)
        }
    }
}
