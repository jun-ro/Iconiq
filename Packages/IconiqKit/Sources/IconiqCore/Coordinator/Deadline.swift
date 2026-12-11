import Foundation

/// Waits for `work`, but only for `seconds` of real time. Returns false when
/// time ran out; the work is then cancelled and no longer awaited, so a stuck
/// model can never keep a lecture from being saved.
func completes(within seconds: TimeInterval, _ work: @escaping @Sendable () async -> Void) async -> Bool {
    let (results, continuation) = AsyncStream<Bool>.makeStream()
    let workTask = Task {
        await work()
        continuation.yield(true)
        continuation.finish()
    }
    let timer = Task {
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        continuation.yield(false)
        continuation.finish()
    }
    var completed = false
    for await result in results {
        completed = result
        break
    }
    timer.cancel()
    if !completed { workTask.cancel() }
    return completed
}
