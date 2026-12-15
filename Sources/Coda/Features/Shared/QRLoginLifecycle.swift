import SwiftUI
#if os(iOS)
import UIKit
#endif

/// App-switch handling shared by the QR login sheets (single-device flow:
/// screenshot the code, scan it from the photo library in the official app,
/// come back).
///
/// A status request that is in flight when iOS suspends the app loses its
/// response; if that response was the one-off "confirmed" answer, the next
/// poll only sees an expired code. The same goes for the requests that save
/// the account right after confirmation. So the loops stop polling as soon as
/// the app leaves the foreground, pick up the same code when it is back, and
/// save a confirmed login only in the foreground.
@MainActor
enum QRLoginForeground {
    /// Resumes a waiting request exactly once, with whichever of its
    /// racing tasks finishes first, and cancels the rest.
    private final class Gate<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var tasks: [Task<Void, Never>] = []

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func own(_ tasks: [Task<Void, Never>]) {
            lock.lock()
            self.tasks = tasks
            let done = result != nil
            lock.unlock()
            if done { tasks.forEach { $0.cancel() } }
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            let tasks = tasks
            lock.unlock()
            tasks.forEach { $0.cancel() }
            waiting?.resume(with: value)
        }

        /// Waits for the racing tasks to actually finish, as the task
        /// group this replaced guaranteed: the caller must not re-issue
        /// the request while the dropped one is still in flight.
        func join() async {
            lock.lock()
            let tasks = tasks
            lock.unlock()
            for task in tasks { await task.value }
        }
    }

    /// Returns once the app is in the foreground again. Inactive counts as
    /// away: it is the first step of every app switch.
    static func wait() async throws {
        #if os(iOS)
        while UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .milliseconds(300))
        }
        #endif
        try Task.checkCancellation()
    }

    /// Sleeps between polls, but returns as soon as the app is back from
    /// another app, so the status is checked right away instead of after the
    /// rest of the interval.
    static func pause(seconds: Double) async throws {
        #if os(iOS)
        let deadline = Date().addingTimeInterval(seconds)
        var wasAway = false
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(250))
            let active = UIApplication.shared.applicationState == .active
            if !active { wasAway = true } else if wasAway { break }
        }
        #else
        try await Task.sleep(for: .seconds(seconds))
        #endif
        try await wait()
    }

    /// Runs one status request. If the app leaves and comes back while it is
    /// still in flight, the suspension cut it off: it would otherwise hang
    /// until the request timeout and the sheet would not react after the user
    /// confirmed in the official app. The request is dropped and a transient
    /// error thrown, so the loop asks again at once with the same code.
    static func request<T>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        #if os(iOS)
        // First finisher wins: the request, or the away-and-back watcher
        // reporting that suspension cut the request off.
        let gate = Gate<T>()
        let value: T
        do {
            value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                let operationTask = Task { @MainActor in
                    do { gate.finish(.success(try await operation())) }
                    catch { gate.finish(.failure(error)) }
                }
                let watchTask = Task { @MainActor in
                    var wasAway = UIApplication.shared.applicationState != .active
                    do {
                        while true {
                            try await Task.sleep(for: .milliseconds(250))
                            let active = UIApplication.shared.applicationState == .active
                            if !active { wasAway = true } else if wasAway { break }
                        }
                        gate.finish(.failure(URLError(.networkConnectionLost)))
                    } catch {
                        // Cancelled because the request finished first.
                    }
                }
                gate.own([operationTask, watchTask])
            }
            } onCancel: {
                gate.finish(.failure(CancellationError()))
            }
        } catch {
            await gate.join()
            throw error
        }
        await gate.join()
        return value
        #else
        return try await operation()
        #endif
    }

    /// Runs the step that saves a confirmed login in the foreground, retrying
    /// when a suspension cut its requests off: the code is already used up, so
    /// failing here would lose the login.
    static func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            try await wait()
            do { return try await operation() }
            catch let error where isTransient(error) && attempt < 8 {
                attempt += 1
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Connection-level failures (worth retrying) versus answers from the
    /// service such as expiry or cancellation (final).
    static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is URLError { return true }
        if case ProviderRequestError.network = error { return true }
        let domain = (error as NSError).domain
        return domain == NSPOSIXErrorDomain || domain == NSURLErrorDomain
    }
}

extension View {
    /// Asks for background time while the user is away scanning, so a request
    /// already in flight can finish, and calls `onActive` when the app is back.
    /// Uses app notifications: iPadOS 16 does not keep `scenePhase` current
    /// inside presented hosts.
    func qrLoginLifecycle(isPending: Bool, onActive: @escaping () -> Void) -> some View {
        modifier(QRLoginLifecycle(isPending: isPending, onActive: onActive))
    }
}

private struct QRLoginLifecycle: ViewModifier {
    let isPending: Bool
    let onActive: () -> Void
    #if os(iOS)
    @State private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                guard isPending, backgroundTask == .invalid else { return }
                backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Music account QR login") {
                    endBackgroundTask()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                endBackgroundTask()
                onActive()
            }
            .onDisappear { endBackgroundTask() }
        #else
        content
        #endif
    }

    #if os(iOS)
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif
}
