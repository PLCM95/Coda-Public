//
//  Created by Dimitrios Chatzieleftheriou on 18/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation

final class AudioPlayerRenderProcessor: NSObject {
    /// The AVAudioEngine's `AVAudioEngineManualRenderingBlock` render block from manual rendering
    var renderBlock: AVAudioEngineManualRenderingBlock?

    /// A block that notifies if the audio entry has finished playing
    var audioFinishedPlaying: ((_ entry: AudioEntry?) -> Void)?

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription

    private let gainLock = UnfairLock()
    private var currentGain: Float = 1.0
    private var targetGain: Float = 1.0
    private var gainStepPerFrame: Float = 0.0
    private var fadeCompletion: (() -> Void)?

    // Seam de-click state (audio render thread only): cancels any instantaneous
    // sample discontinuity at a track boundary within the render stream.
    private var seamDeclickTotalFrames: Int = 0
    private var seamDeclickRemaining: Int = 0
    private var seamDeclickOffset: [Float] = []
    private var seamPendingCapture = false
    private var seamLastSampleA: [Float] = []

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
    }

    func attachCallback(on player: AVAudioUnit, audioFormat: AVAudioFormat) {
        if player.auAudioUnit.inputBusses.count > 0 {
            do {
                try player.auAudioUnit.inputBusses[0].setFormat(audioFormat)
            } catch {
                StreamingLogger.error("Player auAudioUnit inputbus failure %@",
                             category: .audioRendering,
                             args: error.localizedDescription)
            }
        }
        // set the max frames to render
        player.auAudioUnit.maximumFramesToRender = maxFramesPerSlice

        // sets the render provider callback
        player.auAudioUnit.outputProvider = renderProvider
    }

    /// Provides data to the audio engine
    ///
    /// - parameter inNumberFrames: An `AVAudioFrameCount` provided by the `AudioEngine` instance
    /// - returns An optional `UnsafePointer` of `AudioBufferList`
    func inRender(inNumberFrames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList>? {
        guard inNumberFrames <= rendererContext.inputFrameCapacity else { return nil }
        playerContext.entriesLock.lock()
        let playingEntry = playerContext.audioPlayingEntry
        let readingEntry = playerContext.audioReadingEntry
        playerContext.entriesLock.unlock()
        let isMuted = playerContext.muted.value
        let state = playerContext.internalState

        rendererContext.lock.lock()
        var waitForBuffer = false
        let audioBuffer = rendererContext.audioBuffer
        var bufferList = rendererContext.inputAudioBufferList[0]
        let bufferContext = rendererContext.bufferContext
        let frameSizeInBytes = bufferContext.sizeInBytes
        let used = bufferContext.frameUsedCount
        let start = bufferContext.frameStartIndex
        let end = (bufferContext.frameStartIndex + bufferContext.frameUsedCount) % bufferContext.totalFrameCount
        let signal = rendererContext.waiting.value && used < bufferContext.totalFrameCount / 2

        if let playingEntry = playingEntry {
            playingEntry.lock.lock()
            let framesState = playingEntry.framesState
            playingEntry.lock.unlock()

            if state == .waitingForData {
                var requiredFramesToStart = rendererContext.framesRequiredToStartPlaying
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(playingEntry.framesState.lastFrameQueued))
                }

                if readingEntry === playingEntry, framesState.queued < Int(requiredFramesToStart)
                {
                    waitForBuffer = true
                }
            } else if state == .rebuffering {
                var requiredFramesToStart = rendererContext.framesRequiredAfterRebuffering
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(framesState.lastFrameQueued - framesState.queued))
                }
                if used < Int(requiredFramesToStart) {
                    waitForBuffer = true
                }
            } else if state == .waitingForDataAfterSeek {
                var requiredFramesToStart = 1024
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, framesState.lastFrameQueued - framesState.queued)
                }
                if used < requiredFramesToStart {
                    waitForBuffer = true
                }
            }
        }
        rendererContext.lock.unlock()

        var totalFramesCopied: UInt32 = 0
        if used > 0 && !waitForBuffer && playingEntry != nil && state.contains(.running) && state != .paused {
            if end > start {
                let framesToCopy = min(inNumberFrames, used)
                bufferList.mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame
                bufferList.mBuffers.mDataByteSize = frameSizeInBytes * framesToCopy

                if isMuted {
                    if let mData = bufferList.mBuffers.mData {
                        memset(mData, 0, Int(bufferList.mBuffers.mDataByteSize))
                    }
                } else {
                    if let mDataBuffer = audioBuffer.mData {
                        memcpy(bufferList.mBuffers.mData, mDataBuffer + Int(start * frameSizeInBytes), Int(bufferList.mBuffers.mDataByteSize))
                    }
                }
                totalFramesCopied = framesToCopy

                rendererContext.lock.lock()
                bufferContext.frameStartIndex = (bufferContext.frameStartIndex + totalFramesCopied) % bufferContext.totalFrameCount
                bufferContext.frameUsedCount -= totalFramesCopied
                rendererContext.lock.unlock()

            } else {
                let frameToCopy = min(inNumberFrames, bufferContext.totalFrameCount - start)
                bufferList.mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame
                bufferList.mBuffers.mDataByteSize = frameSizeInBytes * frameToCopy

                if isMuted {
                    if let mData = bufferList.mBuffers.mData {
                        memset(mData, 0, Int(bufferList.mBuffers.mDataByteSize))
                    }
                } else {
                    if let mDataBuffer = audioBuffer.mData {
                        memcpy(bufferList.mBuffers.mData, mDataBuffer + Int(start * frameSizeInBytes), Int(bufferList.mBuffers.mDataByteSize))
                    }
                }

                var moreFramesToCopy: UInt32 = 0
                let delta = inNumberFrames - frameToCopy
                if delta > 0 {
                    moreFramesToCopy = min(delta, end)
                    bufferList.mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame
                    bufferList.mBuffers.mDataByteSize += frameSizeInBytes * moreFramesToCopy
                    if let ioBufferData = bufferList.mBuffers.mData {
                        if isMuted {
                            memset(ioBufferData + Int(frameToCopy * frameSizeInBytes), 0, Int(frameSizeInBytes * moreFramesToCopy))
                        } else {
                            if let mDataBuffer = audioBuffer.mData {
                                memcpy(ioBufferData + Int(frameToCopy * frameSizeInBytes), mDataBuffer, Int(frameSizeInBytes * moreFramesToCopy))
                            }
                        }
                    }
                }
                totalFramesCopied = frameToCopy + moreFramesToCopy

                rendererContext.lock.lock()
                bufferContext.frameStartIndex = (bufferContext.frameStartIndex + totalFramesCopied) % bufferContext.totalFrameCount
                bufferContext.frameUsedCount -= totalFramesCopied
                rendererContext.lock.unlock()
            }

            if playerContext.internalState != .playing {
                playerContext.setInternalState(to: .playing, when: { state -> Bool in
                    state.contains(.running) && state != .paused
                })
            }
        }

        if totalFramesCopied < inNumberFrames {
            let delta = inNumberFrames - totalFramesCopied
            if let mData = bufferList.mBuffers.mData {
                memset(mData + Int(totalFramesCopied * frameSizeInBytes), 0, Int(delta * frameSizeInBytes))
            }
            bufferList.mBuffers.mDataByteSize = inNumberFrames * frameSizeInBytes

            if !(playingEntry == nil || state == .waitingForDataAfterSeek || state == .waitingForData || state == .rebuffering) {
                if playerContext.internalState != .rebuffering {
                    playerContext.setInternalState(to: .rebuffering, when: { state -> Bool in
                        state.contains(.running) && state != .paused
                    })
                }
            }
        }

        guard let currentPlayingEntry = playingEntry else {
            return nil
        }
        currentPlayingEntry.lock.lock()

        var extraFramesPlayedNotAssigned = 0
        var framesPlayedForCurrent = Int(totalFramesCopied)

        if currentPlayingEntry.framesState.lastFrameQueued >= 0 {
            let playedFrames = currentPlayingEntry.framesState.lastFrameQueued - currentPlayingEntry.framesState.played
            framesPlayedForCurrent = min(playedFrames, framesPlayedForCurrent)
        }

        currentPlayingEntry.framesState.played += Int(framesPlayedForCurrent)
        extraFramesPlayedNotAssigned = Int(totalFramesCopied) - framesPlayedForCurrent

        let lastFramePlayed = currentPlayingEntry.framesState.played == currentPlayingEntry.framesState.lastFrameQueued

        currentPlayingEntry.lock.unlock()
        var armedSeamThisCallback = false
        if signal || lastFramePlayed {
            playerContext.entriesLock.lock()
            let entry = playerContext.audioPlayingEntry
            playerContext.entriesLock.unlock()
            if lastFramePlayed, playingEntry === entry {
                let boundaryFrame = framesPlayedForCurrent
                audioFinishedPlaying?(playingEntry)

                // Check if playback immediately advanced to a next entry in this engine.
                playerContext.entriesLock.lock()
                let advancedEntry = playerContext.audioPlayingEntry
                playerContext.entriesLock.unlock()
                if let advancedEntry, advancedEntry !== playingEntry {
                    armSeamDeclick(buffer: bufferList.mBuffers,
                                   boundaryFrame: boundaryFrame,
                                   totalFrames: Int(totalFramesCopied))
                    armedSeamThisCallback = true
                }

                while extraFramesPlayedNotAssigned > 0 {
                    playerContext.entriesLock.lock()
                    let newEntry = playerContext.audioPlayingEntry
                    playerContext.entriesLock.unlock()
                    if let newEntry = newEntry {
                        var framesPlayedForCurrent = extraFramesPlayedNotAssigned

                        newEntry.lock.lock()
                        let framesState = newEntry.framesState
                        if newEntry.framesState.lastFrameQueued > 0 {
                            framesPlayedForCurrent = min(framesState.lastFrameQueued - framesState.played, framesPlayedForCurrent)
                        }

                        newEntry.framesState.played += framesPlayedForCurrent

                        if framesState.played == framesState.lastFrameQueued {
                            newEntry.lock.unlock()
                            audioFinishedPlaying?(newEntry)
                        } else {
                            newEntry.lock.unlock()
                        }

                        extraFramesPlayedNotAssigned -= framesPlayedForCurrent

                    } else {
                        break
                    }
                }
            }
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
        }

        if !armedSeamThisCallback {
            applySeamDeclickIfNeeded(buffer: bufferList.mBuffers, totalFrames: Int(totalFramesCopied))
        }

        rendererContext.inputAudioBufferList[0].mBuffers.mDataByteSize = bufferList.mBuffers.mDataByteSize
        rendererContext.inputAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        return UnsafePointer(rendererContext.inputAudioBufferList)
    }

    private func armSeamDeclick(buffer: AudioBuffer, boundaryFrame: Int, totalFrames: Int) {
        guard outputAudioFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              outputAudioFormat.mBitsPerChannel == 32,
              let rawData = buffer.mData else { return }
        let channels = max(Int(outputAudioFormat.mChannelsPerFrame), 1)
        let samples = rawData.assumingMemoryBound(to: Float.self)
        let rampFrames = max(32, Int((outputAudioFormat.mSampleRate * 0.0025).rounded()))

        if seamLastSampleA.count != channels { seamLastSampleA = Array(repeating: 0, count: channels) }
        if seamDeclickOffset.count != channels { seamDeclickOffset = Array(repeating: 0, count: channels) }

        if boundaryFrame > 0 && boundaryFrame <= totalFrames {
            for ch in 0..<channels {
                seamLastSampleA[ch] = samples[(boundaryFrame - 1) * channels + ch]
            }
        } else {
            for ch in 0..<channels { seamLastSampleA[ch] = 0 }
        }

        if boundaryFrame < totalFrames {
            // Next track's frame 0 is already inside this buffer at `boundaryFrame`.
            var maxDiff: Float = 0
            for ch in 0..<channels {
                let diff = seamLastSampleA[ch] - samples[boundaryFrame * channels + ch]
                seamDeclickOffset[ch] = diff
                maxDiff = max(maxDiff, abs(diff))
            }
            if maxDiff > 0.015 {
                seamDeclickTotalFrames = rampFrames
                seamDeclickRemaining = rampFrames
                applySeamDeclickRange(samples: samples, channels: channels,
                                      startFrame: boundaryFrame, endFrame: totalFrames)
            }
            seamPendingCapture = false
        } else {
            // Track A ended right on the buffer boundary; capture Track B's frame 0 on next callback.
            seamDeclickTotalFrames = rampFrames
            seamPendingCapture = true
        }
    }

    private func applySeamDeclickIfNeeded(buffer: AudioBuffer, totalFrames: Int) {
        guard totalFrames > 0, (seamPendingCapture || seamDeclickRemaining > 0),
              outputAudioFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              outputAudioFormat.mBitsPerChannel == 32,
              let rawData = buffer.mData else { return }
        let channels = max(Int(outputAudioFormat.mChannelsPerFrame), 1)
        let samples = rawData.assumingMemoryBound(to: Float.self)

        if seamPendingCapture {
            seamPendingCapture = false
            if seamDeclickOffset.count != channels { seamDeclickOffset = Array(repeating: 0, count: channels) }
            var maxDiff: Float = 0
            for ch in 0..<channels {
                let diff = (ch < seamLastSampleA.count ? seamLastSampleA[ch] : 0) - samples[ch]
                seamDeclickOffset[ch] = diff
                maxDiff = max(maxDiff, abs(diff))
            }
            if maxDiff > 0.015 {
                seamDeclickRemaining = seamDeclickTotalFrames
            }
        }
        if seamDeclickRemaining > 0 {
            applySeamDeclickRange(samples: samples, channels: channels, startFrame: 0, endFrame: totalFrames)
        }
    }

    private func applySeamDeclickRange(samples: UnsafeMutablePointer<Float>, channels: Int,
                                       startFrame: Int, endFrame: Int) {
        guard seamDeclickTotalFrames > 0, seamDeclickRemaining > 0 else { return }
        let count = min(seamDeclickRemaining, max(endFrame - startFrame, 0))
        let total = Float(seamDeclickTotalFrames)
        for i in 0..<count {
            let progress = Float(seamDeclickTotalFrames - seamDeclickRemaining + 1) / total
            let t = 1.0 - progress
            // Smoothstep decay from 1.0 -> 0.0 over ~2.5ms
            let weight = t * t * (3.0 - 2.0 * t)
            let frameBase = (startFrame + i) * channels
            for ch in 0..<channels {
                samples[frameBase + ch] += seamDeclickOffset[ch] * weight
            }
            seamDeclickRemaining -= 1
        }
    }

    func setGain(_ gain: Float, rampDuration: TimeInterval = 0, completion: (() -> Void)? = nil) {
        let clamped = min(1.0, max(0.0, gain))
        var immediateCompletion: (() -> Void)?
        gainLock.lock()
        targetGain = clamped
        if rampDuration <= 0 || abs(clamped - currentGain) < 1e-5 {
            currentGain = clamped
            gainStepPerFrame = 0
            fadeCompletion = nil
            immediateCompletion = completion
        } else {
            let sampleRate = max(outputAudioFormat.mSampleRate, 8000)
            let totalFrames = max(1.0, Float(rampDuration * sampleRate))
            gainStepPerFrame = (clamped - currentGain) / totalFrames
            fadeCompletion = completion
        }
        gainLock.unlock()
        immediateCompletion?()
    }

    private func applyGainRamp(to buffer: AudioBuffer, frameCount: Int) {
        gainLock.lock()
        var gain = currentGain
        let target = targetGain
        var step = gainStepPerFrame
        gainLock.unlock()

        if step == 0 && gain >= 0.9999 {
            return
        }

        guard outputAudioFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              outputAudioFormat.mBitsPerChannel == 32,
              let rawData = buffer.mData else {
            return
        }

        if step == 0 && gain <= 0.0001 {
            memset(rawData, 0, Int(buffer.mDataByteSize))
            return
        }

        let bytesPerFrame = max(Int(outputAudioFormat.mBytesPerFrame), 1)
        let frames = min(frameCount, Int(buffer.mDataByteSize) / bytesPerFrame)
        let channels = max(Int(outputAudioFormat.mChannelsPerFrame), 1)
        let samples = rawData.assumingMemoryBound(to: Float.self)

        for frame in 0..<frames {
            if step != 0 {
                gain += step
                if (step > 0 && gain >= target) || (step < 0 && gain <= target) {
                    gain = target
                    step = 0
                }
            }
            // Smoothstep S-curve avoids derivative corners at ramp start/end.
            let shaped = gain * gain * (3.0 - 2.0 * gain)
            for ch in 0..<channels {
                samples[frame * channels + ch] *= shaped
            }
        }

        var completion: (() -> Void)?
        gainLock.lock()
        if targetGain == target {
            currentGain = gain
            gainStepPerFrame = step
            if step == 0 {
                completion = fadeCompletion
                fadeCompletion = nil
            }
        }
        gainLock.unlock()
        completion?()
    }

    func render(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        flags _: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    ) -> OSStatus {
        var status = noErr

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = ioData.pointee.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = ioData.pointee.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        let renderStatus = renderBlock?(inNumberFrames, rendererContext.inOutAudioBufferList, &status)
        // Nothing rendered leaves the hardware's buffer as it was handed over.
        if renderStatus != .success, let data = ioData.pointee.mBuffers.mData {
            memset(data, 0, Int(ioData.pointee.mBuffers.mDataByteSize))
        }

        // Regardless of the returned status code, the output buffer's
        // `mDataByteSize` field will indicate the amount of PCM data bytes
        // rendered by the engine
        let bytesTotal = rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize

        if bytesTotal == 0 {
            guard let renderStatus = renderStatus else { return noErr }
            switch renderStatus {
            case .success:
                return noErr
            case .insufficientDataFromInputNode:
                return noErr
            case .cannotDoInCurrentContext:
                StreamingLogger.error("cannotDoInCurrentContext", category: .audioRendering)
                return 0
            case .error:
                StreamingLogger.error("generic error", category: .audioRendering)
                return 0
            @unknown default:
                StreamingLogger.error("unknown error", category: .audioRendering)
                return 0
            }
        }
        applyGainRamp(to: rendererContext.inOutAudioBufferList[0].mBuffers, frameCount: Int(inNumberFrames))
        return status
    }

    func renderProvider(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp _: UnsafePointer<AudioTimeStamp>,
        inNumberFrames: AUAudioFrameCount,
        inputBusNumber: Int,
        inputData: UnsafeMutablePointer<AudioBufferList>
    ) -> AUAudioUnitStatus {
        guard inputBusNumber == 0 else { return noErr }
        return render(
            inNumberFrames: inNumberFrames,
            ioData: inputData,
            flags: flags
        )
    }
}
