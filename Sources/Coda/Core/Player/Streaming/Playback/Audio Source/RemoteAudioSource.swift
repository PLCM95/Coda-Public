//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network

enum RemoteAudioSourceError: Error {
    case mp4NotSeekable
}

public class RemoteAudioSource: AudioStreamSource {
    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        if let audioSize = qmcAudioSize.value, parsedHeader.fileLength > 0 {
            return min(parsedHeader.fileLength, audioSize)
        }
        return parsedHeader.fileLength
    }

    private let url: URL
    private let qmcDecryptor: QMCDecryptor?
    /// Exact audio byte count before a trailing QTag/embedded-key block in a QMC file.
    private let qmcAudioSize = Atomic<Int?>(nil)
    private let qmcTailProbed = Atomic(false)
    private let qishuiSourceURL: URL?
    private var qishuiDecryptor: QishuiAudio.StreamDecryptor?
    private var qishuiInitialData: Data?
    /// Whole-file length from the Qishui header fetch; known length
    /// skips the 2-byte initial probe (one round trip saved).
    private var qishuiTotalLength: Int?
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    private var streamRequest: NetworkDataStream?
    private var segmentedStream: SegmentedPlaybackStream?
    /// Set when a segmented probe definitively proves Range is not
    /// honoured; transient probe failures do not latch this.
    private var segmentedUnsupported = false
    /// Serializes segmented-stream state (segmentedStream,
    /// segmentedUnsupported, boundedFillReceived, consecutiveFailures
    /// writes from segmented callbacks) against close/suspend/resume,
    /// which arrive on arbitrary threads while segmented callbacks run
    /// on the stream's private queue.
    private let segmentedStateQueue = DispatchQueue(label: "coda.segmented-state")
    private let segmentedStateKey = DispatchSpecificKey<Void>()
    /// Player-level suspend state, so a late onProven cannot unsuspend
    /// the operation queue while playback is paused.
    private var segmentedSuspended = false

    /// Runs `work` on the segmented state queue, inline when already
    /// there (callbacks re-enter via doPerfomOpen/handleFailed).
    private func onSegmentedStateQueueSync(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: segmentedStateKey) != nil {
            work()
        } else {
            segmentedStateQueue.sync(execute: work)
        }
    }
    /// Advanced by every `close()` (and so every seek). A request keeps the
    /// value it was opened under; its events and the bytes it already queued
    /// are dropped once it no longer matches. Cancelling a request does not
    /// stop a chunk the network queue already picked up, and that chunk, fed
    /// to the parser right after a seek, is decoded as if it came from the
    /// new offset: the audio no longer matches the time the player reports.
    private let requestGeneration = Atomic(0)

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: HTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        if qmcDecryptor != nil { return 0 }
        if qishuiSourceURL != nil { return kAudioFileM4AType }
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure
    private var mp4RequiredRestructure = false

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: Retrier
    /// Failures since the last audio byte. An address that never answers, or
    /// keeps dropping, must end in an error: the player only moves on to
    /// another source once it hears one.
    private var consecutiveFailures = 0
    private static let maximumFailures = 4
    /// Before any audio arrived there is nothing to keep playing while waiting.
    private static let maximumOpeningFailures = 2
    private static let openingTimeout: TimeInterval = 12
    /// Bytes one network fill fetches when the next cached range is not
    /// known (a seek straight into a hole): after each fill the cache is
    /// checked again, so playback returns to cached bytes instead of
    /// re-downloading the rest of the file.
    private static let holeProbeBytes: Int64 = 1 << 20
    /// Bytes received for the bounded fill in flight, counted on the
    /// network queue as chunks arrive.
    private var boundedFillReceived: Int64 = 0

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String])
    {
        networkingClient = networking
        metadataStreamProcessor = metadataStreamSource
        if ContentDecryption.scheme(of: url) == .qmc,
           let ekey = EncryptedAudio.key(in: url), !ekey.isEmpty,
           let decryptor = try? QMCDecryptor(ekey: ekey) {
            qmcDecryptor = decryptor
            qishuiSourceURL = nil
            qishuiDecryptor = nil
            qishuiInitialData = nil
            qishuiTotalLength = nil
            let cleanURL = ContentDecryption.remote(url)
            self.url = cleanURL
            var mergedHeaders = EncryptedAudio.downloadHeaders(for: cleanURL)
            mergedHeaders["User-Agent"] = CustomAudioSource.lxUserAgent
            for (k, v) in httpHeaders { mergedHeaders[k] = v }
            additionalRequestHeaders = mergedHeaders
        } else if ContentDecryption.scheme(of: url) == .qishui {
            qmcDecryptor = nil
            qishuiSourceURL = url
            if let cached = EncryptedAudio.cachedQishuiStream(for: url) {
                qishuiDecryptor = cached.decryptor
                qishuiInitialData = cached.initialData
                qishuiTotalLength = cached.totalLength
            } else {
                qishuiDecryptor = nil
                qishuiInitialData = nil
                qishuiTotalLength = nil
            }
            let cleanURL = ContentDecryption.remote(url)
            self.url = cleanURL
            var mergedHeaders: [String: String] = ["User-Agent": CustomAudioSource.lxUserAgent]
            for (k, v) in httpHeaders { mergedHeaders[k] = v }
            additionalRequestHeaders = mergedHeaders
        } else {
            qmcDecryptor = nil
            qishuiSourceURL = nil
            qishuiDecryptor = nil
            qishuiInitialData = nil
            qishuiTotalLength = nil
            self.url = url
            additionalRequestHeaders = httpHeaders
        }
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        segmentedStateQueue.setSpecific(key: segmentedStateKey, value: ())
        retrierTimeout = retrier
        mp4Restructure = RemoteMp4Restructure(url: self.url, networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        let retrierTimeout = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        requestGeneration.write { $0 &+= 1 }
        retrierTimeout.cancel()
        onSegmentedStateQueueSync {
            segmentedStream?.cancel()
            segmentedStream = nil
            segmentedSuspended = false
        }
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        if let streamTask = streamRequest {
            streamTask.cancel()
            networkingClient.remove(task: streamTask)
        }
        streamRequest = nil
    }

    public func seek(at offset: Int) {
        close()

        relativePosition = 0
        seekOffset = offset

        if !supportsSeek, offset != relativePosition, networkingClient.cachedChunkReader == nil {
            return
        }

        mp4Restructure.clear()
        retrierTimeout.cancel()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        onSegmentedStateQueueSync {
            segmentedSuspended = true
            streamOperationQueue.isSuspended = true
            segmentedStream?.setPaused(true)
        }
    }

    public func resume() {
        onSegmentedStateQueueSync {
            segmentedSuspended = false
            streamOperationQueue.isSuspended = false
            segmentedStream?.setPaused(false)
        }
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            guard let self = self else { return }
            guard connection.isConnected else { return }
            if self.waitingForNetwork {
                self.seek(at: self.supportsSeek ? self.position : 0)
                self.waitingForNetwork = false
            }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == requestGeneration.value
    }

    private func performOpen(seek seekOffset: Int) {
        let generation = requestGeneration.value
        if seekOffset == 0 {
            if let qishuiURL = qishuiSourceURL, qishuiDecryptor == nil {
                let queue = underlyingQueue
                nonisolated(unsafe) weak let weakSelf = self
                Task.detached(priority: .userInitiated) {
                    let context = await EncryptedAudio.resolveQishuiStream(for: qishuiURL)
                    queue.async {
                        guard let strongSelf = weakSelf, strongSelf.isCurrent(generation) else { return }
                        guard let context else {
                            strongSelf.delegate?.errorOccurred(source: strongSelf, error: QishuiAudioError.encryptedAudio)
                            return
                        }
                        strongSelf.qishuiDecryptor = context.decryptor
                        strongSelf.qishuiInitialData = context.initialData
                        strongSelf.qishuiTotalLength = context.totalLength
                        strongSelf.openFromStart(generation: generation)
                    }
                }
                return
            }
            // When seeking back to byte 0 (e.g. VBR MP3 or FLAC without a seek table),
            // serve already-cached bytes directly from local disk instead of re-fetching
            // the whole file over HTTP.
            if qmcDecryptor == nil, qishuiSourceURL == nil, parsedHeaderOutput != nil,
               let reader = networkingClient.cachedChunkReader,
               let slice = reader(0, 262_144) {
                streamOperationQueue.isSuspended = false
                metadataStreamProcessor.delegate = self
                pumpCachedChunk(at: 0, slice: slice, generation: generation)
                return
            }
            openFromStart(generation: generation)
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                openFromCacheOrNetwork(seek: adjustedOffset, generation: generation)
            } else {
                openFromCacheOrNetwork(seek: seekOffset, generation: generation)
            }
        }
    }

    private func openFromCacheOrNetwork(seek seekOffset: Int, generation: Int) {
        if let reader = networkingClient.cachedChunkReader,
           let slice = reader(Int64(seekOffset), 262_144) {
            streamOperationQueue.isSuspended = false
            metadataStreamProcessor.delegate = self
            pumpCachedChunk(at: Int64(seekOffset), slice: slice, generation: generation)
            return
        }
        openNetworkFillingHole(from: Int64(seekOffset), nextCachedOffset: nil, generation: generation)
    }

    private func pumpCachedChunk(at offset: Int64, slice: CachedAudioSlice, generation: Int) {
        addStreamOperation(generation: generation) { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            let audioCount = self.processAudio(data: slice.data)
            self.relativePosition += audioCount
            let nextOffset = offset + Int64(slice.data.count)
            if nextOffset >= slice.totalLength {
                self.delegate?.endOfFileOccurred(source: self)
                return
            }
            if let reader = self.networkingClient.cachedChunkReader,
               let nextSlice = reader(nextOffset, 262_144) {
                self.pumpCachedChunk(at: nextOffset, slice: nextSlice, generation: generation)
            } else {
                // The cache ran out mid-file: fill only the hole, up to
                // where the cache resumes, then pump cached bytes again.
                self.openNetworkFillingHole(from: nextOffset,
                                            nextCachedOffset: slice.nextCachedOffset,
                                            generation: generation)
            }
        }
    }

    /// Whether a bounded range fill can safely hand back to the cache:
    /// a cache to return to, a server proven to honour ranges, a known
    /// total length, and a plain stream whose byte offsets are file
    /// offsets (no decryption, MP4 restructuring or icy metadata).
    private var canFillHoleFromNetwork: Bool {
        networkingClient.cachedChunkReader != nil && supportsSeek && length > 0
            && qmcDecryptor == nil && qishuiSourceURL == nil
            && !mp4Restructure.dataOptimized
            && (parsedHeaderOutput?.metadataStep ?? 0) == 0
    }

    /// Fetches from `offset` only as far as the next cached range (or one
    /// probe chunk when that is unknown), then continues from the cache.
    /// Falls back to the plain open-ended stream whenever that is not
    /// provably safe.
    private func openNetworkFillingHole(from offset: Int64, nextCachedOffset: Int64?, generation: Int) {
        guard canFillHoleFromNetwork, offset >= 0, offset < Int64(length) else {
            doPerfomOpen(seek: Int(offset), generation: generation)
            return
        }
        let end = min(nextCachedOffset ?? (offset + Self.holeProbeBytes), Int64(length))
        guard end > offset else {
            doPerfomOpen(seek: Int(offset), generation: generation)
            return
        }
        doPerfomOpen(seek: Int(offset), generation: generation, boundedRange: offset..<end)
    }

    /// A bounded fill finished: resume from the cache at its end, probe
    /// the next chunk of hole, or report the end of the file. Runs on
    /// the stream queue after the fill's bytes were processed.
    private func continueAfterBoundedFill(range: Range<Int64>, received: Int64, generation: Int) {
        guard isCurrent(generation) else { return }
        let deliveredEnd = range.lowerBound + received
        if deliveredEnd < range.upperBound {
            // Short read: never skip the missing bytes.
            consecutiveFailures += 1
            guard consecutiveFailures < Self.maximumFailures else {
                delegate?.errorOccurred(source: self, error: URLError(.networkConnectionLost))
                return
            }
            openNetworkFillingHole(from: deliveredEnd, nextCachedOffset: range.upperBound,
                                   generation: generation)
            return
        }
        if length > 0, range.upperBound >= Int64(length) {
            delegate?.endOfFileOccurred(source: self)
            return
        }
        if let reader = networkingClient.cachedChunkReader,
           let slice = reader(range.upperBound, 262_144) {
            pumpCachedChunk(at: range.upperBound, slice: slice, generation: generation)
            return
        }
        openNetworkFillingHole(from: range.upperBound, nextCachedOffset: nil, generation: generation)
    }

    private func openFromStart(generation: Int) {
        // OpeningStream shape: segmented from byte 0 with unknown
        // total, learning it from the first 206, instead of a separate
        // header probe. MP4-shaped URLs keep the probe first, because
        // restructure detection needs the header before bytes flow
        // (local deviation; beta3's canOpen internals are unverified).
        let mp4Shaped = ["mp4", "m4a", "m4b"].contains(url.pathExtension.lowercased())
        if opensInParts, qishuiDecryptor == nil, !mp4Shaped,
           parsedHeaderOutput == nil {
            openSegmented(seek: 0, generation: generation)
            return
        }
        // Qishui with a known total (from the header fetch's
        // Content-Range) needs no length probe: the header fetch
        // already proved Range support, so feed the initial bytes
        // and continue the stream directly, saving one round trip.
        if qishuiDecryptor != nil, let total = qishuiTotalLength, total > 0,
           let initial = qishuiInitialData, !initial.isEmpty {
            parsedHeaderOutput = HTTPHeaderParserOutput(
                fileLength: total, typeId: kAudioFileM4AType,
                metadataStep: 0, seekable: true)
            supportsSeek = true
            startFromInitialData(initial, total: total, generation: generation)
            return
        }
        initialRequest(generation: generation) { [weak self] in
            guard let self else { return }
            if self.qishuiDecryptor != nil {
                if self.supportsSeek, let initial = self.qishuiInitialData, !initial.isEmpty {
                    self.startFromInitialData(initial,
                                              total: self.parsedHeaderOutput?.fileLength ?? 0,
                                              generation: generation)
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            } else if self.qmcDecryptor == nil, self.parsedHeaderOutput?.isMp4 == true {
                self.handleMp4Files(generation: generation)
            } else {
                self.doPerfomOpen(seek: 0, generation: generation)
            }
        }
    }

    /// Feeds the Qishui header bytes, then continues the stream from
    /// where they end (or finishes when they already hold the file).
    private func startFromInitialData(_ initial: Data, total: Int, generation: Int) {
        if total > 0, initial.count >= total {
            let full = Data(initial.prefix(total))
            addStreamOperation(generation: generation) {
                let audioCount = self.processAudio(data: full)
                self.relativePosition += audioCount
            }
            addCompletionOperation { [weak self] in
                guard let self, self.isCurrent(generation) else { return }
                self.delegate?.endOfFileOccurred(source: self)
            }
            streamOperationQueue.isSuspended = false
        } else {
            addStreamOperation(generation: generation) {
                let audioCount = self.processAudio(data: initial)
                self.relativePosition += audioCount
            }
            doPerfomOpen(seek: initial.count, generation: generation)
        }
    }

    /// beta3 `opensInParts` gate: switch on, no earlier segmented
    /// failure (segmentsUnsupported breaker; its exact set condition
    /// is unverified, we set it on probe fallback), no body, GET, no
    /// qishui URL, and (a QMC decryptor or an openable http(s) URL).
    /// QMC decryption is offset-based (`decrypt(slice, offset:)`
    /// keyed by stream position), so strictly ordered segmented
    /// delivery is compatible. Two local exclusions remain, with
    /// code evidence: an active MP4 restructure serves restructured
    /// offsets, not raw file ranges; and icy metadata interleaving
    /// assumes sequential metadata steps in `processAudio`.
    private var opensInParts: Bool {
        var unsupported = false
        onSegmentedStateQueueSync { unsupported = segmentedUnsupported }
        return SegmentedPlaybackStream.segmentedPlaybackEnabled
            && !unsupported
            && httpBody == nil
            && (httpMethod == nil || httpMethod == "GET")
            && qishuiSourceURL == nil
            && (qmcDecryptor != nil || url.scheme == "http" || url.scheme == "https")
            && !mp4Restructure.dataOptimized
            && (parsedHeaderOutput?.metadataStep ?? 0) == 0
            && !shouldTryParsingIcycastHeaders
    }

    /// Segmented open, beta3 `openSegmented(from:total:)` shape: total
    /// may be nil (learned from the first 206). A bounded range is the
    /// StreamGapFetcher shape (connections value unverified in beta3;
    /// 3 at high priority, matching the playback stream).
    private func openSegmented(seek seekOffset: Int, generation: Int,
                               boundedRange: Range<Int64>? = nil) {
        onSegmentedStateQueueSync {
            openSegmentedLocked(seek: seekOffset, generation: generation,
                                boundedRange: boundedRange)
        }
    }

    /// Runs on segmentedStateQueue. Callbacks re-dispatch onto the same
    /// queue and re-check generation + stream identity there, so a
    /// callback racing close()/a newer stream cannot clear or mutate
    /// the new stream's state.
    private func openSegmentedLocked(seek seekOffset: Int, generation: Int,
                                     boundedRange: Range<Int64>? = nil) {
        var request = buildUrlRequest(with: url, seekIfNeeded: 0)
        // Plain byte ranges only: no icy metadata interleaving, and the
        // stream sets its own Range header per segment.
        request.setValue(nil, forHTTPHeaderField: "Icy-MetaData")
        request.setValue(nil, forHTTPHeaderField: "Range")
        request.timeoutInterval = 10
        boundedFillReceived = 0
        // Raw file length, not `length`: for QMC that is clipped to
        // the audio size before the QTag tail, which would fail the
        // stream's total-length check.
        let knownTotal = parsedHeaderOutput.flatMap {
            $0.fileLength > 0 ? Int64($0.fileLength) : nil
        }
        var streamRef: SegmentedPlaybackStream?
        let stream = SegmentedPlaybackStream(
            request: request,
            from: boundedRange?.lowerBound ?? Int64(seekOffset),
            to: boundedRange?.upperBound,
            total: knownTotal,
            sink: networkingClient.segmentedSink,
            onProven: { [weak self] in
                guard let self else { return }
                self.segmentedStateQueue.async { [weak self] in
                    guard let self, self.isCurrent(generation),
                          self.segmentedStream === streamRef else { return }
                    if !self.segmentedSuspended {
                        self.streamOperationQueue.isSuspended = false
                    }
                }
            },
            onResponse: { [weak self] response in
                guard let self else { return }
                nonisolated(unsafe) let response = response
                self.segmentedStateQueue.async { [weak self] in
                    guard let self, self.isCurrent(generation),
                          self.segmentedStream === streamRef else { return }
                    // Learn length / seek support / metadata step exactly
                    // like the single-connection header parse. A 206 here
                    // never trips checkHTTP's error paths.
                    self.parseResponseHeader(response: response)
                }
            },
            onData: { [weak self] data, receipt in
                // Every path out of here completes the receipt exactly
                // once (it is idempotent): owner gone, stale generation
                // or replaced stream below, and otherwise after
                // processAudio returns — which is when the delegate has
                // synchronously fed the bytes to the parser — or when
                // the queued operation is discarded without running
                // (cancelled by close()/seek, or stale generation).
                // Missing any of these would leak the stream's
                // pending-delivery count and wedge its backpressure.
                guard let self else {
                    receipt.complete()
                    return
                }
                self.segmentedStateQueue.async { [weak self] in
                    guard let self, self.isCurrent(generation),
                          self.segmentedStream === streamRef else {
                        receipt.complete()
                        return
                    }
                    if boundedRange != nil { self.boundedFillReceived += Int64(data.count) }
                    if !data.isEmpty { self.consecutiveFailures = 0 }
                    self.addStreamOperation(generation: generation,
                                            completion: { receipt.complete() }) { [weak self] in
                        guard let self else {
                            receipt.complete()
                            return
                        }
                        let audioCount = self.processAudio(data: data)
                        self.relativePosition += audioCount
                        receipt.complete()
                    }
                }
            },
            onComplete: { [weak self] error in
                guard let self else { return }
                nonisolated(unsafe) let error = error
                self.segmentedStateQueue.async { [weak self] in
                guard let self, self.isCurrent(generation),
                      self.segmentedStream === streamRef else { return }
                self.segmentedStream = nil
                if let error {
                    self.handleFailedStreamEvent(error: error)
                } else if let boundedRange {
                    let received = self.boundedFillReceived
                    self.addCompletionOperation { [weak self] in
                        guard let self, self.isCurrent(generation) else { return }
                        self.continueAfterBoundedFill(range: boundedRange,
                                                      received: received,
                                                      generation: generation)
                    }
                } else {
                    self.addCompletionOperation { [weak self] in
                        guard let self, self.isCurrent(generation) else { return }
                        self.delegate?.endOfFileOccurred(source: self)
                    }
                }
                }
            },
            onFallback: { [weak self] rangeUnsupported in
                guard let self else { return }
                self.segmentedStateQueue.async { [weak self] in
                    guard let self, self.isCurrent(generation),
                          self.segmentedStream === streamRef else { return }
                    self.segmentedStream = nil
                    if rangeUnsupported { self.segmentedUnsupported = true }
                    self.doPerfomOpen(seek: seekOffset, generation: generation,
                                      boundedRange: boundedRange,
                                      allowSegmented: false)
                }
            })
        streamRef = stream
        segmentedStream = stream
        metadataStreamProcessor.delegate = self
        if segmentedSuspended { stream.setPaused(true) }
        stream.start()
    }

    private func doPerfomOpen(seek seekOffset: Int, generation: Int, boundedRange: Range<Int64>? = nil,
                              allowSegmented: Bool = true) {
        guard isCurrent(generation) else { return }
        if allowSegmented, opensInParts {
            openSegmented(seek: seekOffset, generation: generation,
                          boundedRange: boundedRange)
            return
        }
        boundedFillReceived = 0
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset, boundedRange: boundedRange)
        streamRequest = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self, self.isCurrent(generation) else { return }
                self.handleResponse(event: event, generation: generation, boundedRange: boundedRange)
            }
            .resume()

        metadataStreamProcessor.delegate = self
    }

    private func initialRequest(generation: Int, completion: @escaping () -> Void) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
        // Owned like the main stream, so close() also stops a pending probe.
        streamRequest = task
        task.responseStream { [weak self, weak task] event in
            guard let self, self.isCurrent(generation) else { return }
            switch event {
            case let .response(urlResponse):
                if let task {
                    task.cancel()
                    self.networkingClient.remove(task: task)
                }
                self.streamRequest = nil
                // A server that refuses the range probe may still serve the file.
                if let status = urlResponse?.statusCode, [405, 416, 501].contains(status) {
                    self.doPerfomOpen(seek: 0, generation: generation)
                    return
                }
                self.parseResponseHeader(response: urlResponse)
                if let status = urlResponse?.statusCode, status >= 300 { return }
                completion()
            case let .stream(.failure(error)):
                self.handleFailedStreamEvent(error: error)
            case let .complete(event):
                // Ended before any response: treat it like a dropped connection.
                self.handleFailedStreamEvent(error: event.error ?? URLError(.badServerResponse))
            case .stream(.success):
                break
            }
        }.resume()
    }

    private func handleMp4Files(generation: Int) {
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            guard let self, self.isCurrent(generation) else { return }
            switch result {
            case let .success(value):
                if let value {
                    self.addStreamOperation(generation: generation) {
                        let audioCount = self.processAudio(data: value.initialData)
                        self.relativePosition += audioCount
                    }
                    self.doPerfomOpen(seek: value.mdatOffset, generation: generation)
                } else {
                    self.doPerfomOpen(seek: 0, generation: generation)
                }
            case let .failure(failure):
                self.delegate?.errorOccurred(source: self, error: failure)
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent, generation: Int,
                                boundedRange: Range<Int64>? = nil) {
        switch event {
        case let .response(urlResponse):
            parseResponseHeader(response: urlResponse)
            if let boundedRange, let urlResponse,
               !Self.isBoundedRangeResponse(urlResponse, for: boundedRange) {
                // The server ignored or altered the range: its bytes do
                // not start where the fill expects, and feeding them
                // would corrupt the timeline. Fail so another source is
                // tried, before any of its data is processed.
                if urlResponse.statusCode == 200 || urlResponse.statusCode == 206 {
                    close()
                    delegate?.errorOccurred(source: self, error: URLError(.badServerResponse))
                    return
                }
                if urlResponse.statusCode >= 300 {
                    // `parseResponseHeader` already reported it; stop the
                    // fill so its completion does not retry the hole.
                    close()
                    return
                }
            }
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            if boundedRange != nil, let data = response.data {
                boundedFillReceived += Int64(data.count)
            }
            handleSuccessfulStreamEvent(response: response, generation: generation)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error)
        case let .complete(event):
            if let error = event.error {
                delegate?.errorOccurred(source: self, error: error)
            } else if let boundedRange {
                let received = boundedFillReceived
                addCompletionOperation { [weak self] in
                    guard let self = self, self.isCurrent(generation) else { return }
                    self.continueAfterBoundedFill(range: boundedRange, received: received,
                                                  generation: generation)
                }
            } else {
                addCompletionOperation { [weak self] in
                    guard let self = self, self.isCurrent(generation) else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    /// Total length from a 416's `Content-Range: bytes */total`, or
    /// nil when absent/`*`/malformed or too large for `length`.
    private static func unsatisfiableRangeTotal(_ response: HTTPURLResponse) -> Int? {
        guard let header = response.value(forHTTPHeaderField: HeaderField.contentRange)
        else { return nil }
        let parts = header.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let range = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        guard range == "bytes *" else { return nil }
        let total = parts[1].trimmingCharacters(in: .whitespaces)
        guard !total.isEmpty, total.allSatisfy({ $0.isNumber }) else { return nil }
        return Int(total)
    }

    /// A bounded fill is only usable when the server answered 206 with
    /// exactly the requested byte range.
    private static func isBoundedRangeResponse(_ response: HTTPURLResponse,
                                               for range: Range<Int64>) -> Bool {
        guard response.statusCode == 206,
              let header = response.value(forHTTPHeaderField: HeaderField.contentRange),
              header.lowercased().hasPrefix("bytes ") else { return false }
        let bounds = header.dropFirst(6).split(separator: "/").first?
            .split(separator: "-", omittingEmptySubsequences: false)
        guard let bounds, bounds.count == 2,
              let start = Int64(bounds[0]), let last = Int64(bounds[1]) else { return false }
        return start == range.lowerBound && last == range.upperBound - 1
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response, generation: Int) {
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: NetworkError.missingData)
            return
        }
        if let status = response.response?.statusCode, status >= 300 { return }
        if !audioData.isEmpty { consecutiveFailures = 0 }
        addStreamOperation(generation: generation) { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = IcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            let audioCount = self.processAudio(data: audioData)
            self.relativePosition += audioCount
        }
    }

    private func handleFailedStreamEvent(error: Error) {
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        consecutiveFailures += 1
        let limit = position > 0 ? Self.maximumFailures : Self.maximumOpeningFailures
        guard consecutiveFailures < limit, !Self.isPermanent(error) else {
            delegate?.errorOccurred(source: self, error: error)
            return
        }
        retryOnError()
    }

    /// Certificate and address errors that the same URL will hit every time.
    private static func isPermanent(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                NSURLErrorServerCertificateNotYetValid, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
                NSURLErrorAppTransportSecurityRequiresSecureConnection].contains(error.code)
    }

    /// Processing audio data, extracting metadata and decrypting QMC streams on the fly.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of raw bytes consumed.
    private func processAudio(data: Data) -> Int {
        if let decryptor = qmcDecryptor {
            let offset = position
            var slice = data
            if let limit = qmcAudioSize.value {
                if offset >= limit { return data.count }
                if offset + slice.count > limit {
                    slice = slice.prefix(limit - offset)
                }
            }
            if !slice.isEmpty {
                let decrypted = decryptor.decrypt(slice, offset: offset)
                delegate?.dataAvailable(source: self, data: decrypted)
            }
            return data.count
        }
        if let decryptor = qishuiDecryptor {
            let offset = position
            if !data.isEmpty {
                let decrypted = decryptor.decrypt(data, offset: offset)
                delegate?.dataAvailable(source: self, data: decrypted)
            }
            return data.count
        }
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    /// Asynchronously checks the last 1 KB of a QMC stream so trailing QTag
    /// metadata is omitted before EOF without delaying startup.
    private func probeQMCTailIfNeeded(fileLength: Int) {
        guard qmcDecryptor != nil, fileLength > 1024, !qmcTailProbed.value else { return }
        qmcTailProbed.write { $0 = true }
        let targetURL = url
        let headers = additionalRequestHeaders
        let audioSize = qmcAudioSize
        Task.detached(priority: .utility) {
            var request = URLRequest(url: targetURL, timeoutInterval: 6)
            request.setValue("bytes=\(fileLength - 1024)-\(fileLength - 1)", forHTTPHeaderField: "Range")
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 206, !data.isEmpty else { return }
            if let embedded = QMCDecryptor.embeddedKey(tail: [UInt8](data), fileSize: fileLength) {
                audioSize.write { $0 = embedded.audioSize }
            }
        }
    }

    private func parseResponseHeader(response: HTTPURLResponse?) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        // A 416 carrying `Content-Range: bytes */total` (segmented
        // stream learning the length from an unsatisfiable segment)
        // teaches the file length and seek support, but is not itself
        // EOF: clipped segments may still have bytes to deliver, and
        // the stream reports real EOF through its completion. Only a
        // 416 without a usable total keeps checkHTTP's EOF behaviour.
        if httpStatusCode == 416, let total = Self.unsatisfiableRangeTotal(response) {
            let parsed = parser.parse(input: response)
            parsedHeaderOutput = HTTPHeaderParserOutput(
                fileLength: total,
                typeId: parsed?.typeId ?? parsedHeaderOutput?.typeId ?? 0,
                // Keep any metadata step learned earlier; a segmented
                // stream only opens when it is 0, so this never enables
                // icy processing mid-stream.
                metadataStep: parsedHeaderOutput?.metadataStep ?? 0,
                seekable: true)
            supportsSeek = true
            if total > 1024 {
                probeQMCTailIfNeeded(fileLength: total)
            }
            return
        }
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        if let total = parsedHeaderOutput?.fileLength, total > 1024 {
            probeQMCTailIfNeeded(fileLength: total)
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.badStatus(statusCode)
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int,
                                 boundedRange: Range<Int64>? = nil) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if let boundedRange {
            urlRequest.addValue("bytes=\(boundedRange.lowerBound)-\(boundedRange.upperBound - 1)",
                                forHTTPHeaderField: "Range")
        } else if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = Self.openingTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError() {
        retrierTimeout.retry { [weak self] in
            guard let self = self else { return }
            self.seek(at: self.supportsSeek ? self.position : 0)
        }
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    /// Runs on the source's queue, after any `close()` issued before it, so
    /// the generation check there is the one that keeps stale bytes out.
    /// `completion` runs when the operation finishes for any reason —
    /// executed, skipped as stale-generation, or cancelled before it
    /// started (close()/seek cancels the queue) — via the operation's
    /// completionBlock, which fires in all three cases. Callers use it
    /// to release per-delivery accounting that must not leak.
    private func addStreamOperation(generation: Int,
                                    completion: (() -> Void)? = nil,
                                    _ block: @escaping () -> Void) {
        let operation = BlockOperation { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            block()
        }
        operation.completionBlock = completion
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
