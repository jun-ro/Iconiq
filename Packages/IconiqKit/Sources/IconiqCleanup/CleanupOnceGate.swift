import Foundation

// Adapted from Hex `ios/HEXShared/OnceGate.swift` (MIT).
// See THIRD_PARTY_NOTICES.md.

/// Coordinates a single-winner race between asynchronous work, a timeout,
/// and task cancellation.
nonisolated final class CleanupOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var cancelled = false
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var cancelHandler: (@Sendable () -> Void)?

    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    func attach(
        work: Task<Void, Never>,
        timeout: Task<Void, Never>,
        onCancel: @escaping @Sendable () -> Void
    ) {
        let cancelNow: Bool = lock.withLock {
            self.work = work
            self.timeout = timeout
            self.cancelHandler = onCancel
            guard cancelled, !claimed else { return false }
            claimed = true
            self.work = nil
            self.timeout = nil
            self.cancelHandler = nil
            return true
        }
        guard cancelNow else { return }
        work.cancel()
        timeout.cancel()
        onCancel()
    }

    func cancel() {
        let actions: (Task<Void, Never>?, Task<Void, Never>?, (@Sendable () -> Void)?)? = lock.withLock {
            cancelled = true
            guard cancelHandler != nil, !claimed else { return nil }
            claimed = true
            let captured = (work, timeout, cancelHandler)
            work = nil
            timeout = nil
            cancelHandler = nil
            return captured
        }
        guard let (work, timeout, cancelHandler) = actions else { return }
        work?.cancel()
        timeout?.cancel()
        cancelHandler?()
    }
}
