import Foundation

/// Side-by-side work without task groups.
///
/// Builds made with newer Swift compilers can abort inside
/// `AsyncTask::completeFuture` when a task-group child delivers its result
/// after the group is gone, so fan-outs run as unstructured tasks that are
/// cancelled together when the caller is. Results come back in item order,
/// or as they land for `fanOutStream`.

/// Runs `work` for every item side by side and waits for all of them.
func fanOut<Item: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async -> Void) async {
    let tasks = items.map { item in Task { await work(item) } }
    await withTaskCancellationHandler {
        for task in tasks { await task.value }
    } onCancel: {
        tasks.forEach { $0.cancel() }
    }
}

/// Runs `work` for every item side by side and returns the results in
/// item order.
///
/// Results are delivered through a lock-protected box and a single
/// continuation resume, not `await task.value`: on newer-compiler
/// builds, task-result delivery is the machinery behind the
/// `AsyncTask::completeFuture` aborts and the corrupted-String crashes
/// in dictionary merges fed by collected results, so collected values
/// never travel through a task future here.
func fanOutCollect<Item: Sendable, Output: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async -> Output) async -> [Output] {
    guard !items.isEmpty else { return [] }
    let box = FanOutBox<Output>(count: items.count)
    let tasks = items.enumerated().map { index, item in
        Task { box.store(await work(item), at: index) }
    }
    return await withTaskCancellationHandler {
        await withCheckedContinuation { box.start($0) }
    } onCancel: {
        tasks.forEach { $0.cancel() }
    }
}

/// Runs `work` for every item side by side and yields each result as it
/// lands. Stopping the iteration cancels the remaining work.
func fanOutStream<Item: Sendable, Output: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async -> Output) -> AsyncStream<Output> {
    AsyncStream { continuation in
        let tasks = items.map { item in Task { _ = continuation.yield(await work(item)) } }
        let finisher = Task {
            for task in tasks { await task.value }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            tasks.forEach { $0.cancel() }
            finisher.cancel()
        }
    }
}

/// Lock-protected result box for `fanOutCollect`: workers store results
/// here and the last one resumes the waiting continuation, so collected
/// values never travel through a task future.
private final class FanOutBox<Output>: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Output?]
    private var remaining: Int
    private var continuation: CheckedContinuation<[Output], Never>?

    init(count: Int) {
        results = Array(repeating: nil, count: count)
        remaining = count
    }

    func start(_ continuation: CheckedContinuation<[Output], Never>) {
        lock.lock()
        if remaining == 0 {
            let done = results.map { $0! }
            lock.unlock()
            continuation.resume(returning: done)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func store(_ output: Output, at index: Int) {
        lock.lock()
        results[index] = output
        remaining -= 1
        guard remaining == 0, let waiting = continuation else { lock.unlock(); return }
        continuation = nil
        let done = results.map { $0! }
        lock.unlock()
        waiting.resume(returning: done)
    }
}
