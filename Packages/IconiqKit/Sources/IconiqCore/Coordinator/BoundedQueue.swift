import Foundation

/// A bounded async queue between pipeline stages.
///
/// Enqueue never waits: when the queue is full the element is dropped and
/// `enqueue` returns false, so a slow stage (the diarizer) can never stall
/// the capture loop or speech. Dequeue waits until an element arrives or the
/// waiting task is cancelled.
actor BoundedQueue<Element: Sendable> {
    private var storage: [Element] = []
    private var waiters: [UUID: AsyncStream<Element>.Continuation] = [:]
    private let capacity: Int
    private var isClosed = false
    private(set) var droppedCount = 0
    private(set) var enqueuedCount = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }

    /// No more elements will come. `dequeue` hands out what is left, then nil.
    func close() {
        isClosed = true
        for waiter in waiters.values { waiter.finish() }
        waiters.removeAll()
    }

    /// Returns false (and drops the element) when full. Delivers directly to
    /// a waiting consumer when one is parked.
    @discardableResult
    func enqueue(_ element: Element) -> Bool {
        if let waiterID = waiters.keys.first, let continuation = waiters.removeValue(forKey: waiterID) {
            continuation.yield(element)
            enqueuedCount += 1
            return true
        }
        guard !isClosed, storage.count < capacity else {
            droppedCount += 1
            return false
        }
        storage.append(element)
        enqueuedCount += 1
        return true
    }

    /// Removes and returns the oldest element without waiting, or nil.
    func tryDequeue() -> Element? {
        guard !storage.isEmpty else { return nil }
        return storage.removeFirst()
    }

    /// Waits for the next element. Returns nil when the task was cancelled
    /// or the queue is closed and empty.
    func dequeue() async -> Element? {
        if Task.isCancelled { return nil }
        if !storage.isEmpty { return storage.removeFirst() }
        if isClosed { return nil }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: .unbounded)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeWaiter(id) }
        }
        waiters[id] = continuation
        for await element in stream {
            waiters[id] = nil
            return element
        }
        waiters[id] = nil
        return nil
    }

    private func removeWaiter(_ id: UUID) {
        waiters[id] = nil
    }
}
