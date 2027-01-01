import Foundation

/// Multi-connection playback stream: independent reimplementation of the
/// behaviour verified in the 0.1.8-beta3 binary (parameters in
/// beta3-m0/notes-segmented.md, local notes only).
///
/// The file is fetched as ordered segments over up to three high-priority
/// connections (plus at most two slow-replacement race extras; the sum
/// is a hard cap enforced where connections are created) and delivered
/// to `onData` strictly in order, pausing delivery and new segment
/// creation while too many delivered bytes are still unprocessed
/// downstream. The total length may start unknown (OpeningStream-style):
/// the first validated 206 teaches it and segments are clipped to fit;
/// a 416 carrying `Content-Range: bytes */total` teaches it the same
/// way, and a 416 past the unknown end without a total parks its
/// segment instead of failing. The first segment is a
/// single-connection probe: until a validated 206 (or a total-carrying
/// 416) proves the server honours Range, any failure calls
/// `onFallback` instead of retrying, so the caller can restart on the plain
/// single-connection path without interrupting playback. After the probe
/// succeeds, failures follow the verified policy: per-segment retries
/// with short delays, slow-connection replacement on a 0.25s timer, and
/// connection-count reduction instead of a fatal error when one segment
/// keeps failing while others are healthy.
///
/// All mutable state lives on one serial queue; URLSession delegate
/// callbacks are forwarded onto it. `onData` is called on that queue in
/// byte order; the caller re-dispatches as needed.
final class SegmentedPlaybackStream: @unchecked Sendable {
    /// Master switch. `false` restores the single-connection path.
    static let segmentedPlaybackEnabled = true

    /// Normal connection budget: at most this many segments download at
    /// once (the `connections` init parameter, 3 for playback; the
    /// budget can only shrink from there when a segment keeps failing).
    private static let maxConnections = 3
    /// Extra connections slow-connection replacement may add on top of
    /// the normal budget: at most this many segments race a replacement
    /// against a still-silent original at the same time.
    private static let maxRaceExtraConnections = 2
    private static let maxQueuedSegments = 10
    private static let maxLookahead: Int64 = 16_000_000
    private static let segmentLadder: [Int64] = [256_000, 512_000, 1_000_000, 2_000_000, 4_000_000]

    // Downstream backpressure. `onData` hands bytes to a downstream
    // queue (operation queue -> processAudio -> parser) that can stall
    // independently of the network — e.g. suspended while paused — so
    // delivered-but-unprocessed bytes are counted via DeliveryReceipt
    // and delivery plus new segment creation/opening pause at the high
    // watermark, resuming at the low one. The high watermark is half
    // the 16 MB lookahead: in-flight segment buffers are already
    // bounded by the lookahead, so downstream queueing gets a smaller
    // share. The hard cap is the absolute ceiling `pendingDeliveryBytes`
    // may never cross; delivery slices are capped so a single huge
    // chunk cannot jump over it (in practice delivery stops at the
    // high watermark, at most one slice past it).
    private static let deliveryHighWatermark: Int64 = 8_000_000
    private static let deliveryLowWatermark: Int64 = 4_000_000
    private static let deliveryHardCap: Int64 = 12_000_000
    private static let maxDeliverySlice: Int64 = 1_000_000

    /// One-shot acknowledgement for one `onData` delivery. The receiver
    /// must call `complete()` exactly when the bytes have been
    /// processed or definitively discarded (stale generation, cancelled
    /// operation, dead owner); extra calls are ignored, so a completion
    /// path and a discard path may both fire safely. Thread-safe: the
    /// downstream completes it from its own queue.
    final class DeliveryReceipt: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?

        init(_ action: @escaping () -> Void) { self.action = action }

        func complete() {
            lock.lock()
            let action = self.action
            self.action = nil
            lock.unlock()
            action?()
        }
    }

    /// Queue-confined mutable state (only touched on `queue`), hence
    /// unchecked Sendable for the retry timer capture.
    private final class Segment: @unchecked Sendable {
        var remaining: Range<Int64>
        var waiting: [Data] = []
        var connections: [Connection] = []
        var failures = 0
        var isParked = false
        /// Parked because a 416 said this segment starts past the
        /// still-unknown end of file. Only learn() may release it;
        /// advance() must never reopen it on its own (that looped
        /// 416 requests forever when no sibling could teach total).
        var isParkedForEOF = false
        var retryGeneration = 0
        var retryPending = false
        var winnerID: UUID?

        init(range: Range<Int64>) { remaining = range }
    }

    private final class Connection: @unchecked Sendable {
        let id = UUID()
        weak var segment: Segment?
        var task: URLSessionDataTask?
        var receiver: Receiver?
        var range: HTTPAudioDataRange?
        var markTime = DispatchTime.now()
        var markBytes: Int64 = 0
        var received: Int64 = 0

        init(segment: Segment) { self.segment = segment }
    }

    /// Per-task delegate forwarder. The connection retains it; the
    /// task also retains its delegate until it finishes (iOS 15+),
    /// but `stream` is weak so there is no cycle.
    /// Only reads its immutable connectionID and the weak stream
    /// reference, both safe from the session delegate queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var stream: SegmentedPlaybackStream?
        let connectionID: UUID

        init(stream: SegmentedPlaybackStream, connectionID: UUID) {
            self.stream = stream
            self.connectionID = connectionID
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            // HTTPURLResponse is not Sendable; it is only read on the
            // stream queue after this hand-off, never mutated.
            nonisolated(unsafe) let response = response
            stream?.enqueue { stream in
                stream.received(response: response, connectionID: self.connectionID)
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            stream?.enqueue { stream in
                stream.received(data: data, connectionID: self.connectionID)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            nonisolated(unsafe) let error = error
            stream?.enqueue { stream in
                stream.completed(error: error, connectionID: self.connectionID)
            }
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 10
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    private let baseRequest: URLRequest
    /// Known file length; nil until learned from the first validated
    /// 206 (OpeningStream-style start), then segments are clipped.
    private var total: Int64?
    /// Hard end for bounded gap fills; nil means to end of file.
    private let end: Int64?
    private let priority: Float
    private let sink: ((HTTPAudioDataChunk) -> Void)?
    /// Ordered delivery; the receipt must be completed once the bytes
    /// are processed or discarded (see DeliveryReceipt).
    private let onData: (Data, DeliveryReceipt) -> Void
    private let onComplete: (Error?) -> Void
    /// Probe fallback; `rangeUnsupported` is true only when the server
    /// definitively does not honour Range (200/416/invalid 206), false
    /// for transient connection errors, so the caller only latches
    /// segmented off for the former.
    private let onFallback: (_ rangeUnsupported: Bool) -> Void
    private let onProven: () -> Void
    private let onResponse: ((HTTPURLResponse) -> Void)?

    private let queue = DispatchQueue(label: "coda.segmented-playback", qos: .userInitiated)
    private var segments: [Segment] = []
    private var next: Int64
    private var created = 0
    /// Current normal connection budget; starts at the init value and
    /// only shrinks when a segment keeps failing (see retry()).
    private var connections: Int
    /// Absolute ceiling on live connections across every path:
    /// initial normal budget + race-replacement extras. Enforced in
    /// open(), the single place connections are created.
    private let hardConnectionCap: Int
    /// Bytes handed to `onData` whose receipt has not completed yet.
    /// Only touched on `queue` (receipts re-dispatch onto it).
    private var pendingDeliveryBytes: Int64 = 0
    /// True while pendingDeliveryBytes is at/above the high watermark;
    /// cleared when it drains to the low watermark.
    private var deliveryBackpressured = false
    private var bestRate: Double = 0
    private var restarts = 0
    private var isPaused = false
    private var ended = false
    private var proven = false
    private var deliveredAny = false
    private var provenValidator: String?
    private var timer: DispatchSourceTimer?

    init(request: URLRequest, from: Int64, to end: Int64? = nil, total: Int64?,
         connections: Int = SegmentedPlaybackStream.maxConnections,
         priority: Float = URLSessionTask.highPriority,
         sink: ((HTTPAudioDataChunk) -> Void)?,
         onProven: @escaping () -> Void,
         onResponse: ((HTTPURLResponse) -> Void)? = nil,
         onData: @escaping (Data, DeliveryReceipt) -> Void,
         onComplete: @escaping (Error?) -> Void,
         onFallback: @escaping (_ rangeUnsupported: Bool) -> Void) {
        baseRequest = request
        next = from
        self.end = end
        self.total = total
        self.connections = max(1, connections)
        hardConnectionCap = max(1, connections) + Self.maxRaceExtraConnections
        self.priority = priority
        self.sink = sink
        self.onProven = onProven
        self.onResponse = onResponse
        self.onData = onData
        self.onComplete = onComplete
        self.onFallback = onFallback
    }

    private var bound: Int64? {
        switch (end, total) {
        case let (end?, total?): return min(end, total)
        case let (end?, nil): return end
        case let (nil, total?): return total
        case (nil, nil): return nil
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.ended else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                guard let self, !self.ended, !self.isPaused else { return }
                // Periodic re-drive: an open() refused by the connection
                // cap or by delivery backpressure (retry timer, race
                // replacement) leaves its segment idle with no event
                // guaranteed to revisit it, so advance() retries here.
                self.advance()
                self.replaceSlowConnections()
            }
            timer.resume()
            self.timer = timer
            self.advance()
        }
    }

    func cancel() {
        queue.async { [weak self] in
            self?.close()
        }
    }

    /// Pausing drops every in-flight connection instead of holding them
    /// open; segment state (remaining ranges, buffered waiting data) is
    /// kept, and resuming reopens connections where they left off.
    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, !self.ended, self.isPaused != paused else { return }
            self.isPaused = paused
            if paused {
                for segment in self.segments {
                    self.drop(segment.connections, from: segment)
                    segment.winnerID = nil
                }
            } else {
                self.advance()
            }
        }
    }

    private func enqueue(_ work: @escaping @Sendable (SegmentedPlaybackStream) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.ended else { return }
            work(self)
        }
    }

    private func close() {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        timer = nil
        for segment in segments {
            drop(segment.connections, from: segment)
        }
        segments = []
    }

    /// Probe-phase failure before any byte was delivered: hand back to
    /// the single-connection path instead of surfacing an error.
    private func fallback(rangeUnsupported: Bool) {
        guard !ended else { return }
        close()
        onFallback(rangeUnsupported)
    }

    private func fail(_ error: Error, rangeUnsupported: Bool = false) {
        guard !ended else { return }
        if !proven, !deliveredAny {
            fallback(rangeUnsupported: rangeUnsupported)
            return
        }
        close()
        onComplete(error)
    }

    deinit {
        // Backstop if the owner releases us without cancel(): queue
        // blocks retain self while running, so deinit cannot race a
        // queue mutation; cancelling tasks/timer here is safe.
        timer?.cancel()
        for segment in segments {
            for connection in segment.connections {
                connection.task?.cancel()
            }
        }
    }

    // MARK: - Segment planning and ordered delivery

    private func segmentSize(forCreated index: Int) -> Int64 {
        switch index {
        case ..<3: return Self.segmentLadder[0]
        case ..<6: return Self.segmentLadder[1]
        case ..<15: return Self.segmentLadder[2]
        case ..<21: return Self.segmentLadder[3]
        default: return Self.segmentLadder[4]
        }
    }

    /// Hands one slice to the downstream and counts it until its
    /// receipt completes. Callers keep slices within the watermarks.
    private func deliver(_ slice: Data) {
        deliveredAny = true
        pendingDeliveryBytes += Int64(slice.count)
        if pendingDeliveryBytes >= Self.deliveryHighWatermark {
            deliveryBackpressured = true
        }
        let bytes = Int64(slice.count)
        let receipt = DeliveryReceipt { [weak self] in
            self?.deliveryCompleted(bytes: bytes)
        }
        onData(slice, receipt)
    }

    /// Receipt completion, from any downstream queue: release the
    /// counted bytes on `queue` and resume once drained to the low
    /// watermark. Runs even after close() (unlike enqueue) so a late
    /// completion or discard always releases its count instead of
    /// leaking it; advance() itself still refuses once ended/paused.
    private func deliveryCompleted(bytes: Int64) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingDeliveryBytes = max(0, self.pendingDeliveryBytes - bytes)
            if self.deliveryBackpressured,
               self.pendingDeliveryBytes <= Self.deliveryLowWatermark {
                self.deliveryBackpressured = false
                if !self.ended, !self.isPaused {
                    self.advance()
                }
            }
        }
    }

    private func advance() {
        guard !ended else { return }
        // Deliver the head segment's buffered data in order; drop head
        // segments that are fully delivered. Delivery pauses at the
        // high watermark (deliveryBackpressured) and slices are capped
        // so pendingDeliveryBytes can never cross the hard cap, even
        // for one huge chunk; a partially delivered chunk keeps its
        // remainder at the head of `waiting`, preserving byte order.
        while let head = segments.first {
            while !head.waiting.isEmpty, !deliveryBackpressured {
                let chunk = head.waiting[0]
                let sliceLimit = min(Self.maxDeliverySlice,
                                     Self.deliveryHardCap - pendingDeliveryBytes)
                guard sliceLimit > 0 else {
                    deliveryBackpressured = true
                    break
                }
                if Int64(chunk.count) <= sliceLimit {
                    head.waiting.removeFirst()
                    deliver(chunk)
                } else {
                    let count = Int(sliceLimit)
                    head.waiting[0] = Data(chunk.dropFirst(count))
                    deliver(Data(chunk.prefix(count)))
                }
            }
            if head.remaining.isEmpty, head.waiting.isEmpty {
                segments.removeFirst()
                continue
            }
            break
        }
        if segments.isEmpty, let bound, next >= bound {
            close()
            onComplete(nil)
            return
        }
        // Backpressured: no new segments are created and no idle or
        // parked segment is (re)opened until the downstream drains;
        // connections already in flight keep filling their segment
        // buffers, which the lookahead already bounds.
        guard !isPaused, !deliveryBackpressured else { return }
        // Until the probe proves Range support, only one connection runs.
        let connectionLimit = proven ? connections : 1
        while true {
            // Active = non-empty, non-parked segments, including ones
            // waiting out a retry delay: they hold their slot.
            let active = segments.filter { !$0.remaining.isEmpty && !$0.isParked }
            // Existing segments whose connections were dropped by a
            // pause reopen first; they already hold active slots.
            if let idle = active.prefix(connectionLimit).first(where: {
                $0.connections.isEmpty && !$0.retryPending
            }) {
                // Refused by the connection cap: leave it idle; the
                // periodic timer advance() retries once a slot frees.
                guard open(idle) else { return }
                continue
            }
            if active.count >= connectionLimit { return }
            // A parked segment reopens before new segments are created.
            if let parked = segments.first(where: {
                $0.isParked && !$0.isParkedForEOF && !$0.remaining.isEmpty
            }) {
                parked.isParked = false
                if parked.connections.isEmpty, !open(parked) {
                    // Still no slot: stay parked so a later advance()
                    // finds it here again instead of losing it beyond
                    // the active prefix.
                    parked.isParked = true
                    return
                }
                continue
            }
            if segments.count >= Self.maxQueuedSegments { return }
            if let bound, next >= bound { return }
            if let head = segments.first,
               next - head.remaining.lowerBound > Self.maxLookahead { return }
            let segmentEnd = min(next + segmentSize(forCreated: created), bound ?? Int64.max)
            guard segmentEnd > next else { return }
            let segment = Segment(range: next..<segmentEnd)
            created += 1
            next = segmentEnd
            segments.append(segment)
            // Refused by the connection cap (race extras holding the
            // slots): the segment stays idle in the active prefix and
            // a later advance() opens it; do not loop creating more.
            guard open(segment) else { return }
        }
    }

    /// Live connections across all segments, race extras included.
    private var activeConnectionCount: Int {
        segments.reduce(0) { $0 + $1.connections.count }
    }

    /// Segments currently racing a replacement against their original.
    private var racingSegmentCount: Int {
        segments.filter { $0.connections.count > 1 }.count
    }

    /// The single place connections are created, and the single place
    /// the budgets are enforced: no path may exceed hardConnectionCap
    /// (normal budget + race extras), a race replacement additionally
    /// needs a free race-extra slot, and nothing opens while delivery
    /// is backpressured. Returns false when refused; the segment is
    /// left idle for a later advance() (periodic timer included).
    @discardableResult
    private func open(_ segment: Segment, isRaceReplacement: Bool = false) -> Bool {
        guard !ended, !isPaused, !deliveryBackpressured,
              !segment.remaining.isEmpty else { return false }
        guard activeConnectionCount < hardConnectionCap else { return false }
        if isRaceReplacement {
            guard racingSegmentCount < Self.maxRaceExtraConnections else { return false }
        }
        segment.isParked = false
        segment.retryPending = false
        segment.retryGeneration += 1
        var request = baseRequest
        request.timeoutInterval = 10
        request.setValue("bytes=\(segment.remaining.lowerBound)-\(segment.remaining.upperBound - 1)",
                         forHTTPHeaderField: "Range")
        let connection = Connection(segment: segment)
        let receiver = Receiver(stream: self, connectionID: connection.id)
        connection.receiver = receiver
        let task = Self.session.dataTask(with: request)
        task.delegate = receiver
        task.priority = priority
        connection.task = task
        connection.markTime = DispatchTime.now()
        segment.connections.append(connection)
        task.resume()
        return true
    }

    private func drop(_ connections: [Connection], from segment: Segment) {
        for connection in connections {
            connection.task?.cancel()
            connection.task = nil
        }
        let ids = Set(connections.map { $0.id })
        segment.connections.removeAll { ids.contains($0.id) }
        if let winner = segment.winnerID, ids.contains(winner) {
            segment.winnerID = nil
        }
    }

    private func connection(withID id: UUID) -> (Segment, Connection)? {
        for segment in segments {
            if let connection = segment.connections.first(where: { $0.id == id }) {
                return (segment, connection)
            }
        }
        return nil
    }

    // MARK: - Response / data / completion (on queue)

    private func received(response: URLResponse, connectionID: UUID) {
        guard let (segment, connection) = connection(withID: connectionID) else { return }
        guard let http = response as? HTTPURLResponse else {
            fail(URLError(.badServerResponse), rangeUnsupported: true)
            return
        }
        switch http.statusCode {
        case 206:
            guard let range = HTTPAudioDataRange(response: http) else {
                fail(URLError(.badServerResponse), rangeUnsupported: true)
                return
            }
            // The response must start exactly where this segment resumes
            // and agree on the total length; its end may overrun the
            // segment and is trimmed when data arrives.
            guard range.startOffset == segment.remaining.lowerBound,
                  total == nil || range.totalLengthValue == total else {
                fail(URLError(.badServerResponse), rangeUnsupported: true)
                return
            }
            if let provenValidator, let validator = range.validatorValue,
               validator != provenValidator {
                fail(URLError(.badServerResponse), rangeUnsupported: true)
                return
            }
            if provenValidator == nil { provenValidator = range.validatorValue }
            connection.range = range
            if total == nil {
                learn(total: range.totalLengthValue, response: http)
            }
            if !ended, !proven {
                proven = true
                onProven()
                advance()
            }
        case 416 where total == nil:
            if let learned = Self.unsatisfiableRangeTotal(http),
               segment.remaining.lowerBound >= learned {
                // `Content-Range: bytes */total` teaches the length
                // immediately, probe phase included: a valid 416 proves
                // Range is honoured, so mark proven (and unsuspend the
                // downstream) before learn() clips/drops segments and
                // possibly completes at EOF — otherwise the completion
                // could land on a still-suspended downstream queue.
                // learn() also releases any EOF-parked siblings.
                if provenValidator == nil {
                    provenValidator = HTTPAudioDataRange.strongETag(
                        http.value(forHTTPHeaderField: "ETag"))
                }
                if !proven {
                    proven = true
                    onProven()
                }
                learn(total: learned, response: http)
                return
            }
            // No usable total in the header (or it contradicts the 416
            // by claiming this offset is inside the file).
            guard segment.remaining.lowerBound > 0 else {
                fail(NetworkError.badStatus(416), rangeUnsupported: true)
                return
            }
            if !proven {
                // Probe phase: no sibling connection exists that could
                // teach us the total, so parking would reopen the same
                // segment forever. Fall back to single-connection.
                fail(NetworkError.badStatus(416), rangeUnsupported: true)
                return
            }
            // Past the (still unknown) end of file: park this segment
            // until a sibling response teaches us the total, then
            // learn() clips or drops it. Not an error.
            drop(segment.connections, from: segment)
            segment.winnerID = nil
            segment.isParked = true
            segment.isParkedForEOF = true
            advance()
        case 400, 408, 429:
            retry(segment: segment, connection: connection,
                  error: NetworkError.badStatus(http.statusCode))
        case 500...599 where http.statusCode != 501:
            retry(segment: segment, connection: connection,
                  error: NetworkError.badStatus(http.statusCode))
        default:
            // Includes 200 (Range ignored), 416 with a known total, and
            // permanent refusals. During the probe this falls back to
            // the single-connection path; afterwards it is fatal.
            fail(NetworkError.badStatus(http.statusCode), rangeUnsupported: true)
        }
    }

    /// Total length from a 416's `Content-Range: bytes */total`, or
    /// nil when absent/`*`/malformed. Strict shape only: the `bytes`
    /// unit, a literal `*` range, and a non-negative decimal total.
    private static func unsatisfiableRangeTotal(_ http: HTTPURLResponse) -> Int64? {
        guard let header = http.value(forHTTPHeaderField: "Content-Range") else {
            return nil
        }
        let parts = header.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let range = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        guard range == "bytes *" else { return nil }
        let total = parts[1].trimmingCharacters(in: .whitespaces)
        guard !total.isEmpty, total.allSatisfy({ $0.isNumber }),
              let value = Int64(total) else { return nil }
        return value
    }

    /// First validated response teaches the total: clip segments to
    /// it, drop segments starting beyond it, report the response.
    /// The response may be a 206 or a 416 carrying the total; the
    /// receiver distinguishes them (a 416 must not be treated as a
    /// plain EOF while clipped segments still have bytes to deliver).
    private func learn(total learned: Int64, response: HTTPURLResponse) {
        total = learned
        for segment in segments {
            // learn() is the only release for EOF-parked segments:
            // clipped ones become openable again, beyond-EOF ones are
            // emptied below.
            if segment.isParkedForEOF {
                segment.isParkedForEOF = false
                segment.isParked = false
            }
            if segment.remaining.lowerBound >= learned {
                drop(segment.connections, from: segment)
                segment.winnerID = nil
                segment.remaining = learned..<learned
                segment.isParked = false
            } else if segment.remaining.upperBound > learned {
                segment.remaining = segment.remaining.lowerBound..<learned
            }
        }
        next = min(next, learned)
        onResponse?(response)
        advance()
    }

    private func received(data: Data, connectionID: UUID) {
        guard let (segment, connection) = connection(withID: connectionID),
              var range = connection.range, !data.isEmpty else { return }
        if let winner = segment.winnerID, winner != connection.id {
            drop([connection], from: segment)
            return
        }
        let remainingCount = Int(segment.remaining.count)
        guard remainingCount > 0 else { return }
        let slice = data.count > remainingCount ? Data(data.prefix(remainingCount)) : data
        guard let chunk = range.consume(slice) else {
            // More bytes than the validated response range allows.
            drop([connection], from: segment)
            retry(segment: segment, connection: nil, error: URLError(.badServerResponse))
            return
        }
        connection.range = range
        if segment.winnerID == nil {
            segment.winnerID = connection.id
            let losers = segment.connections.filter { $0.id != connection.id }
            if !losers.isEmpty { drop(losers, from: segment) }
        }
        segment.failures = 0
        connection.received += Int64(slice.count)
        segment.remaining = (segment.remaining.lowerBound + Int64(slice.count))..<segment.remaining.upperBound
        // Cache sink sees bytes as they arrive, possibly out of order,
        // exactly like the single-connection path.
        sink?(chunk)
        segment.waiting.append(slice)
        if segment.remaining.isEmpty {
            _ = measure(connection)
            drop(segment.connections, from: segment)
            segment.winnerID = nil
        }
        advance()
    }

    private func completed(error: Error?, connectionID: UUID) {
        guard let (segment, connection) = connection(withID: connectionID) else { return }
        if segment.remaining.isEmpty { return }
        // A task that ends before its segment is complete — cleanly or
        // not — is a failure worth retrying from the resume point.
        retry(segment: segment, connection: connection,
              error: error ?? URLError(.networkConnectionLost))
    }

    private func retry(segment: Segment, connection: Connection?, error: Error) {
        if let connection {
            drop([connection], from: segment)
        }
        if !proven, !deliveredAny {
            // Retryable status / connection error during the probe:
            // transient, do not latch segmented off for this source.
            fallback(rangeUnsupported: false)
            return
        }
        if !segment.connections.isEmpty { return }
        guard !segment.remaining.isEmpty, !ended else { return }
        segment.failures += 1
        if segment.failures <= 6 {
            segment.retryPending = true
            segment.retryGeneration += 1
            let generation = segment.retryGeneration
            let delay = Double(segment.failures) * 0.12
            queue.asyncAfter(deadline: .now() + delay) { [weak self, weak segment] in
                guard let self, let segment, !self.ended,
                      segment.retryGeneration == generation else { return }
                segment.retryPending = false
                guard !self.isPaused, segment.connections.isEmpty,
                      !segment.remaining.isEmpty else {
                    // Paused meanwhile: advance() on resume reopens it.
                    return
                }
                // Refused by the connection cap or delivery
                // backpressure: segment stays idle and the periodic
                // timer advance() (or the drain-to-low advance())
                // reopens it once a slot frees.
                self.open(segment)
            }
        } else if connections >= 2,
                  segments.contains(where: { $0 !== segment && !$0.connections.isEmpty }) {
            // One segment keeps failing while others are healthy: shed a
            // connection and park this segment instead of failing playback.
            connections -= 1
            segment.failures = 0
            segment.isParked = true
            advance()
        } else {
            fail(error)
        }
    }

    // MARK: - Slow-connection replacement

    private var neededRate: Double {
        guard let total else { return 256_000 }
        return max(Double(total) / 120, 256_000)
    }

    @discardableResult
    private func measure(_ connection: Connection) -> Double {
        let now = DispatchTime.now()
        let elapsed = Double(now.uptimeNanoseconds - connection.markTime.uptimeNanoseconds) / 1_000_000_000
        let rate = Double(connection.received - connection.markBytes) / max(elapsed, 0.001)
        if connection.received >= 100_000 {
            bestRate = max(bestRate, rate)
            if rate >= neededRate / Double(max(connections, 1)) {
                restarts = 0
            }
        }
        return rate
    }

    private func replaceSlowConnections() {
        guard !ended, !isPaused, proven else { return }
        let headBlocked = segments.first.map { head in
            segments.dropFirst().contains { !$0.waiting.isEmpty } && !head.remaining.isEmpty
        } ?? false
        for segment in segments where !segment.remaining.isEmpty && segment.connections.count == 1 {
            guard let connection = segment.connections.first else { continue }
            let isHead = segment === segments.first
            let grace: Double
            if isHead, headBlocked {
                grace = connection.received == 0 ? 0.7 : 0.45
            } else {
                grace = 1.0
            }
            let now = DispatchTime.now()
            let elapsed = Double(now.uptimeNanoseconds - connection.markTime.uptimeNanoseconds) / 1_000_000_000
            guard elapsed >= grace else { continue }
            let rate = measure(connection)
            connection.markTime = now
            connection.markBytes = connection.received
            let needed = neededRate
            let perConnection = needed / Double(max(connections, 1))
            let isSlow = rate < perConnection * 0.5
                || (bestRate > rate * 4 && rate < needed)
            guard isSlow else { continue }
            if Double(segment.remaining.count) <= rate { continue }
            if restarts > 3 { continue }
            // Budget check before touching the old connection, mirroring
            // open()'s gates so a refused replacement neither drops a
            // working (if slow) connection nor burns a restart: while
            // delivery is backpressured nothing new opens, and a race
            // (original kept) needs both a hard-cap slot and a free
            // race-extra slot. A dropped-original replacement reuses
            // its own slot, so it only needs the hard cap after the
            // drop — which the pre-drop count already satisfies.
            guard !deliveryBackpressured else { continue }
            let racesOriginal = connection.received == 0
            if racesOriginal {
                guard activeConnectionCount < hardConnectionCap,
                      racingSegmentCount < Self.maxRaceExtraConnections else { continue }
            }
            if connection.received >= 1 {
                drop([connection], from: segment)
                segment.winnerID = nil
            }
            // A connection that has received nothing stays to race the
            // replacement; the first to deliver data wins.
            if open(segment, isRaceReplacement: racesOriginal) {
                restarts += 1
            }
        }
    }
}

