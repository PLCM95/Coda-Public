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
func fanOutCollect<Item: Sendable, Output: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async -> Output) async -> [Output] {
    let tasks = items.map { item in Task { await work(item) } }
    return await withTaskCancellationHandler {
        var results: [Output] = []
        results.reserveCapacity(tasks.count)
        for task in tasks { results.append(await task.value) }
        return results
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
