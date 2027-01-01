import Foundation
import Network

/// Durable outbox for playback reports (play history / CSCC-style uploads),
/// modelled on beta3's `PlaybackReportOutbox` behaviour, independently
/// implemented against the local reporter protocol.
///
/// Why this exists: the only reporter implementation today is the plugin
/// layer's `ScriptPlayReporter`, whose send is fire-and-forget
/// (`try? await platform.call(...)`). A report made while offline — or in
/// the moment the process dies — is silently lost, and the protocol's
/// void methods give the client no acknowledgement to retry on. The
/// plugin JS protocol surface is unchanged; reliability is wrapped around
/// it at the client layer:
///
/// - Every start/end event is persisted to a file *before* it is handed
///   to a reporter, and removed only after the hand-off.
/// - While the network path is unsatisfied — including before the
///   monitor's first path frame at cold start, when connectivity is
///   still unknown and must not be assumed online — events queue
///   instead of being handed to a reporter that would drop them.
///   `NWPathMonitor` triggers a drain on the first satisfied frame and
///   whenever connectivity returns; entries also survive process
///   death and are recovered on next launch.
/// - Queued sessions replay through *fresh* reporter instances, never the
///   live ones, so a replayed begin/finish pair cannot clobber the
///   live reporter's current-song state.
/// - Idempotency: each playback session has a UUID and each event a
///   dedupe key (`sessionID + kind`); an event already queued or
///   delivered is never queued or handed off twice. An entry found in
///   `.delivering` state after a crash is treated as delivered
///   (at-most-once): the hand-off is synchronous, so the crash window is
///   tiny, and a duplicated play-history entry is worse than a lost one.
/// - `isWorthRetrying` separates retryable failures (no reporter
///   available yet, still offline) from hopeless ones (the account that
///   started the song is no longer signed in, entry expired, attempts
///   exhausted), which are dropped and logged.
///
/// Known limit, stated plainly: once an event is handed to a reporter
/// while online, a failure *inside* the plugin call is still invisible
/// to the client (no ack in the protocol). The outbox closes the
/// offline and process-death holes, which are the ones that lose whole
/// listening sessions; it cannot close the in-plugin one without a
/// protocol change. The cloud recent-play path (`CloudHistoryReporter`,
/// whose `send()` does throw) is not covered here yet.
@MainActor
final class PlaybackReportOutbox {
    /// Master switch. `false` restores the previous direct-report path:
    /// PlayerService calls the live reporters exactly as before and
    /// nothing is persisted.
    nonisolated static let enabled = true

    enum Route {
        /// Hand the event to the live reporters now (existing behaviour).
        case live
        /// Queued in the outbox; do not call the live reporters for it.
        case queued
    }

    private struct Entry: Codable {
        enum Kind: String, Codable { case start, end }
        enum State: String, Codable { case pending, delivering }

        /// Dedupe key: one start and one end per session, ever.
        var id: String { "\(sessionID.uuidString)-\(kind.rawValue)" }
        let sessionID: UUID
        let kind: Kind
        var state: State
        /// The account that started the song; replay under a different
        /// account would misattribute the play, so it is not retried.
        let accountID: Int?
        // Start snapshot. End entries carry it too, so an end that was
        // queued after its start was already delivered live can still be
        // replayed as a begin/finish pair on a fresh reporter.
        let track: Track
        let position: TimeInterval
        let sourceID: Int
        let quality: String?
        let bitrate: Int?
        // End fields (nil on start entries).
        let endPosition: TimeInterval?
        let endProgress: TimeInterval?
        let endDuration: TimeInterval?
        let endCompleted: Bool?
        let createdAt: Date
        var attempts: Int
        var nextRetryAt: Date

        var isStart: Bool { kind == .start }

        func isWorthRetrying(now: Date, currentAccountID: Int?) -> Bool {
            if attempts >= PlaybackReportOutbox.maxAttempts { return false }
            if now.timeIntervalSince(createdAt) > PlaybackReportOutbox.entryLifetime { return false }
            if let accountID, let currentAccountID, accountID != currentAccountID { return false }
            return true
        }

        var report: PlaybackReport {
            PlaybackReport(track: track, position: position, sourceID: sourceID,
                           quality: quality, bitrate: bitrate)
        }

        var end: PlaybackEnd {
            PlaybackEnd(position: endPosition ?? position, progress: endProgress ?? 0,
                        duration: endDuration ?? 0, completed: endCompleted ?? false)
        }
    }

    private static let maxEntries = 200
    private static let maxAttempts = 8
    private static let entryLifetime: TimeInterval = 7 * 24 * 3600

    /// Fresh reporter instances for replay; injected by PlayerService.
    var makeFreshReporters: () -> [any PlatformPlayReporter] = { [] }
    /// The currently signed-in account, for the misattribution guard.
    var currentAccountID: () -> Int? = { nil }

    private var entries: [Entry] = [] {
        didSet { isDirty = true }
    }
    /// persist() writes only when entries actually changed, so empty
    /// drains / waitForDrain polling never rewrite the file.
    private var isDirty = false
    /// In-memory delivered dedupe keys (bounded), so a repeated
    /// begin/finish for an already-delivered session is not re-queued
    /// within this process. Across processes the .delivering crash
    /// rule covers it.
    private var deliveredIDs: [String] = []
    /// Reporters that received a replayed start and must receive its
    /// end, with insertion time so orphans (end never arrived) can be
    /// expired instead of leaking for the process lifetime.
    private var replayReporters: [UUID: (reporters: [any PlatformPlayReporter], createdAt: Date)] = [:]
    private static let maxReplayReporters = 32
    // nonisolated(unsafe): only cancelled from deinit, otherwise
    // touched on the main actor like everything else here.
    nonisolated(unsafe) private var retryTask: Task<Void, Never>?
    nonisolated(unsafe) private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "coda.playback-report-outbox.path")
    /// Unknown until the monitor's first path frame, and unknown is
    /// *not* online: an event announced before that frame queues as
    /// `.pending` (persisted, so process death cannot lose it) and is
    /// drained if the first frame is satisfied, instead of being
    /// handed live to a reporter that would drop it on an offline
    /// cold start.
    private(set) var isOnline = false
    private var hasReceivedInitialPath = false
    /// The only condition under which an event may bypass the queue
    /// and go to the live reporters, or queued entries may drain.
    private var canRouteLive: Bool { hasReceivedInitialPath && isOnline }
    /// Dependencies (reporter factory, account provider) are injected
    /// after init; until activate() no drain may run, or a monitor
    /// first frame arriving early would judge recovered entries
    /// against the placeholder defaults (logged-out / no reporters)
    /// and burn attempts or defer them.
    private var isActivated = false

    private var fileURL: URL {
        CodaPaths.applicationSupport.appendingPathComponent("playback-report-outbox.json")
    }

    init() {
        load()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let wasOnline = self.isOnline
                let isFirstFrame = !self.hasReceivedInitialPath
                self.hasReceivedInitialPath = true
                self.isOnline = online
                // First satisfied frame releases everything queued
                // before it (recovered entries and any event announced
                // pre-frame); later frames drain only on an
                // offline -> online transition. If dependencies are
                // not injected yet, drain() no-ops and activate()
                // retries once they are.
                if online, isFirstFrame || !wasOnline { self.drain() }
            }
        }
        monitor.start(queue: monitorQueue)
    }

    /// Called once the owner has injected the reporter factory and
    /// account provider: recovered entries from a previous process get
    /// their first drain attempt (the monitor retries on path changes).
    func activate() {
        isActivated = true
        if hasReceivedInitialPath, !entries.isEmpty { drain() }
    }

    /// Login/logout/account switch: entries held for want of a signed-in
    /// account become deliverable (or definitively droppable) now,
    /// instead of waiting out a retry timer.
    func accountDidChange() {
        guard Self.enabled else { return }
        drain()
    }

    deinit {
        monitor.cancel()
        retryTask?.cancel()
    }

    // MARK: - Events (called by PlayerService at the existing moments)

    /// Persists the start event, then routes it: live only once the
    /// monitor's first frame has confirmed connectivity, queued while
    /// offline or before that frame. The caller performs the live
    /// hand-off and then calls `markDelivered`. A queued start is
    /// replayed by drain() through fresh reporters; the caller must
    /// not also report it live (its session stays `wasLive == false`,
    /// so the matching end queues and lands on the replay pair).
    func begin(sessionID: UUID, report: PlaybackReport, accountID: Int?) -> Route {
        guard Self.enabled else { return .live }
        // Decide the route before constructing the entry, so a live
        // entry is born `.delivering` and enqueue's single persist is
        // the crash marker (no pending write + delivering rewrite).
        // A queued entry is born `.pending`: marking it delivering
        // would make load() drop it as already-sent if the process
        // died before the drain that is supposed to send it.
        let routeLive = canRouteLive
        let entry = Entry(sessionID: sessionID, kind: .start,
                          state: routeLive ? .delivering : .pending,
                          accountID: accountID, track: report.track, position: report.position,
                          sourceID: report.sourceID, quality: report.quality,
                          bitrate: report.bitrate, endPosition: nil, endProgress: nil,
                          endDuration: nil, endCompleted: nil, createdAt: Date(),
                          attempts: 0, nextRetryAt: Date())
        // Duplicate announcement of an already queued/delivered start:
        // route queued so the caller does not report it live twice.
        guard enqueue(entry) else { return .queued }
        // enqueue's persist failed (dirty flag still set): one retry
        // before the live hand-off, preserving the two write attempts
        // the old pending-then-delivering sequence made. On success
        // this is a no-op and the event cost exactly one write.
        if routeLive, isDirty { persist() }
        return routeLive ? .live : .queued
    }

    /// Same routing for the end event. `start` is the session's start
    /// snapshot, kept so a queued end can replay as a pair.
    func finish(sessionID: UUID, end: PlaybackEnd, start: PlaybackReport,
                accountID: Int?, sessionWasLive: Bool) -> Route {
        guard Self.enabled else { return .live }
        // Live only for a session whose start went live *and* with
        // connectivity confirmed by the first path frame. Every other
        // end — offline, pre-first-frame, or its start was queued and
        // replayed — is born `.pending` and drained below (drain()
        // itself no-ops until the first satisfied frame, so a
        // pre-frame end simply waits with its start, in order). It
        // must not be born `.delivering` just for being online: the
        // drain may still defer it (account not signed in, no reporter
        // yet, blocked behind its start), and a delivering entry on
        // disk is dropped as sent after a crash.
        let routeLive = sessionWasLive && canRouteLive
        let entry = Entry(sessionID: sessionID, kind: .end,
                          state: routeLive ? .delivering : .pending,
                          accountID: accountID, track: start.track, position: start.position,
                          sourceID: start.sourceID, quality: start.quality,
                          bitrate: start.bitrate, endPosition: end.position,
                          endProgress: end.progress, endDuration: end.duration,
                          endCompleted: end.completed, createdAt: Date(),
                          attempts: 0, nextRetryAt: Date())
        guard enqueue(entry) else {
            drain()
            return .queued
        }
        if routeLive {
            // Same failed-persist retry as begin(); no-op on success.
            if isDirty { persist() }
            return .live
        }
        drain()
        return .queued
    }

    /// The live hand-off happened; the entry has done its job. The
    /// removal persist is kept (rather than leaving the `.delivering`
    /// entry on disk for load() to drop): it keeps the file clean and
    /// clears the dirty flag, at one write per live event.
    func markDelivered(sessionID: UUID, isStart: Bool) {
        guard Self.enabled else { return }
        let id = "\(sessionID.uuidString)-\(isStart ? "start" : "end")"
        rememberDelivered(id)
        if entries.contains(where: { $0.id == id }) {
            entries.removeAll { $0.id == id }
        }
        persist()
    }

    private func rememberDelivered(_ id: String) {
        guard !deliveredIDs.contains(id) else { return }
        deliveredIDs.append(id)
        if deliveredIDs.count > 400 {
            deliveredIDs.removeFirst(deliveredIDs.count - 400)
        }
    }

    /// The current playback must not be reported (restored at launch, or
    /// stopped for an account change): drop anything still queued for it.
    /// An event already handed off live cannot be unsent; that matches
    /// today's `skipCurrent` semantics.
    func skip(sessionID: UUID?) {
        guard Self.enabled, let sessionID else { return }
        if entries.contains(where: { $0.sessionID == sessionID }) {
            entries.removeAll { $0.sessionID == sessionID }
        }
        replayReporters[sessionID] = nil
        persist()
    }

    /// Periodic checkpoint (app backgrounding etc.): state is already
    /// persisted on every mutation, so this only nudges a drain.
    func checkpoint() {
        guard Self.enabled else { return }
        drain()
    }

    /// Best-effort drain before termination/account change.
    func waitForDrain(timeout: TimeInterval) async {
        guard Self.enabled else { return }
        drain()
        let deadline = Date().addingTimeInterval(timeout)
        // Wait while online, or while the first path frame is still
        // outstanding (it may arrive satisfied and release the queue);
        // a known-offline path cannot drain, so don't burn the timeout.
        while !entries.isEmpty, !hasReceivedInitialPath || isOnline, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            // Only re-drain when something is actually due; persist()
            // is dirty-gated, so polling never writes the file.
            if entries.contains(where: { $0.nextRetryAt <= Date() }) {
                drain()
            }
        }
    }

    // MARK: - Drain

    private func drain() {
        guard Self.enabled, isActivated, canRouteLive else { return }
        let now = Date()
        // Entries recorded under an account while nobody is signed in
        // wait for a login instead of being dropped or misattributed.
        // They are simply skipped below (and excluded from
        // scheduleRetry) without touching nextRetryAt: persisting a
        // +3600s deferral would keep blocking them after a re-login.
        // accountDidChange() drains again when an account appears.
        pruneReplayReporters(now: now)
        // Drop hopeless entries first, with a log line each.
        var droppedEndSessions: [UUID] = []
        if entries.contains(where: {
            !$0.isWorthRetrying(now: now, currentAccountID: currentAccountID())
        }) {
        entries.removeAll { entry in
            guard !entry.isWorthRetrying(now: now, currentAccountID: currentAccountID()) else {
                return false
            }
            if entry.kind == .end { droppedEndSessions.append(entry.sessionID) }
            PlaybackDiagnostics.note(
                "report outbox drop \(entry.kind.rawValue) \(entry.track.id) attempts=\(entry.attempts)")
            return true
        }
        }
        for sessionID in droppedEndSessions {
            replayReporters[sessionID] = nil
        }
        // Replay in creation order, session by session, so a start is
        // never handed off after its own end. Only `.pending` entries
        // are due: a `.delivering` entry is a live hand-off already in
        // progress (or done), and replaying it would double-report.
        let due = entries.filter {
                $0.state == .pending
                    && $0.nextRetryAt <= now
                    && !($0.accountID != nil && currentAccountID() == nil)
            }
            .sorted { $0.createdAt < $1.createdAt }
        for entry in due {
            guard entries.contains(where: { $0.id == entry.id }) else { continue }
            deliver(entry)
        }
        persist()
        scheduleRetry()
    }

    private func deliver(_ entry: Entry) {
        // Re-check the stored state, not just the snapshot: this also
        // covers the recursive end delivery below. Anything not still
        // `.pending` (already delivering live, or removed) must not be
        // handed off again.
        guard entries.first(where: { $0.id == entry.id })?.state == .pending else { return }
        // An end whose start is still queued waits for the start, unless
        // the start was already replayed (reporters kept for the pair).
        if entry.kind == .end, replayReporters[entry.sessionID] == nil,
           let start = entries.first(where: {
               $0.sessionID == entry.sessionID && $0.kind == .start
           }) {
            // Blocked behind its start: align the retry time so
            // scheduleRetry cannot wake every second on this entry.
            if let index = entries.firstIndex(where: { $0.id == entry.id }),
               entries[index].nextRetryAt < start.nextRetryAt {
                entries[index].nextRetryAt = start.nextRetryAt
            }
            return
        }
        let reporters: [any PlatformPlayReporter]
        if let kept = replayReporters[entry.sessionID] {
            reporters = kept.reporters
        } else {
            reporters = makeFreshReporters()
        }
        guard !reporters.isEmpty else {
            // No platform reporter available yet (plugins not loaded):
            // retryable, with backoff.
            recordFailure(entry.id)
            return
        }
        setState(.delivering, for: entry.id)
        switch entry.kind {
        case .start:
            for reporter in reporters { reporter.begin(entry.report) }
            // Keep these instances so the end lands on the same reporter
            // state; if the end is already queued, deliver it now too.
            replayReporters[entry.sessionID] = (reporters, Date())
            rememberDelivered(entry.id)
            entries.removeAll { $0.id == entry.id }
            if let end = entries.first(where: { $0.sessionID == entry.sessionID && $0.kind == .end }) {
                deliver(end)
            }
        case .end:
            if replayReporters[entry.sessionID] == nil {
                // Start was delivered live earlier; replay as a pair on a
                // fresh reporter. The start may therefore be reported
                // twice in this one path (online start, offline end) —
                // the end carries the listened progress, which is the
                // part platforms count, and losing it is worse.
                for reporter in reporters { reporter.begin(entry.report) }
            }
            for reporter in reporters { reporter.finish(entry.end) }
            replayReporters[entry.sessionID] = nil
            rememberDelivered(entry.id)
            entries.removeAll { $0.id == entry.id }
        }
    }

    private func recordFailure(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].attempts += 1
        let backoff = min(3600, 30 * pow(2, Double(entries[index].attempts)))
        entries[index].nextRetryAt = Date().addingTimeInterval(backoff)
        entries[index].state = .pending
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        // An end blocked behind its queued start inherits the start's
        // retry time; account-blocked entries wait for a login drain.
        let effective = entries.compactMap { entry -> Date? in
            if entry.accountID != nil, currentAccountID() == nil { return nil }
            if entry.kind == .end, replayReporters[entry.sessionID] == nil,
               let start = entries.first(where: {
                   $0.sessionID == entry.sessionID && $0.kind == .start
               }) {
                return max(entry.nextRetryAt, start.nextRetryAt)
            }
            return entry.nextRetryAt
        }
        guard let next = effective.min() else { return }
        let delay = max(1, next.timeIntervalSinceNow)
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.drain()
        }
    }

    // MARK: - Storage (outbox's own file only; never user data)

    /// Returns false when the event was already queued or delivered.
    @discardableResult
    private func enqueue(_ entry: Entry) -> Bool {
        // Idempotency: the same session event is queued at most once,
        // however often the player re-announces the start.
        guard !entries.contains(where: { $0.id == entry.id }),
              !deliveredIDs.contains(entry.id) else { return false }
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.sort { $0.createdAt < $1.createdAt }
            let evicted = Array(entries.prefix(entries.count - Self.maxEntries))
            entries.removeFirst(entries.count - Self.maxEntries)
            for entry in evicted where entry.kind == .end {
                replayReporters[entry.sessionID] = nil
            }
        }
        persist()
        return true
    }

    /// Expire replay reporters whose end never arrived (crash mid-song
    /// and the like). If such an end shows up later anyway, deliver()
    /// replays it as a begin/finish pair, so nothing is lost.
    private func pruneReplayReporters(now: Date) {
        if replayReporters.contains(where: {
            now.timeIntervalSince($0.value.createdAt) > Self.entryLifetime
        }) {
            replayReporters = replayReporters.filter {
                now.timeIntervalSince($0.value.createdAt) <= Self.entryLifetime
            }
        }
        if replayReporters.count > Self.maxReplayReporters {
            let oldest = replayReporters.sorted { $0.value.createdAt < $1.value.createdAt }
            for (sessionID, _) in oldest.prefix(replayReporters.count - Self.maxReplayReporters) {
                replayReporters[sessionID] = nil
            }
        }
    }

    private func setState(_ state: Entry.State, for id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        // Already in that state: assigning it again would only set the
        // dirty flag and rewrite the file. persist() is dirty-gated,
        // so this still retries a previously failed write.
        guard entries[index].state != state else { persist(); return }
        entries[index].state = state
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        // `.delivering` at load time means the previous process died
        // during/just after the synchronous hand-off: treat as
        // delivered rather than risk a duplicate report.
        entries = decoded.filter { $0.state == .pending }
        if entries.count != decoded.count {
            persist()
        } else {
            isDirty = false
        }
    }

    private func persist() {
        guard isDirty else { return }
        do {
            try FileManager.default.createDirectory(
                at: CodaPaths.applicationSupport, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
            isDirty = false
        } catch {
            PlaybackDiagnostics.note("report outbox persist failed \(error.localizedDescription)")
        }
    }
}
