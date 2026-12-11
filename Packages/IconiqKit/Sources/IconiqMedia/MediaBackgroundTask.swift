import BackgroundTasks
import Foundation
import UIKit

/// `BGContinuedProcessingTask` on iOS 26+ (identifier `io.github.junro.iconiq.media`), with a
/// short `beginBackgroundTask` assertion as the older-system fallback. The app target must list
/// the identifier in `BGTaskSchedulerPermittedIdentifiers`; the pipeline checkpoints after every
/// scene either way, so expiry or termination only pauses work, never loses it.
public enum MediaBackgroundTask {
    public static let identifier = "io.github.junro.iconiq.media"

    public static var isContinuedProcessingAvailable: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// Reports (completed, total) scene counts to the system Live Activity progress.
    public typealias ProgressReporter = @Sendable (Int64, Int64) -> Void
    /// The media work itself. Returns true when it finished; must stop when `isExpired` is true.
    public typealias Work = @Sendable (_ report: @escaping ProgressReporter, _ isExpired: @escaping @Sendable () -> Bool) -> Bool

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var registered = false
        var work: Work?
        var expired = false
    }

    private static let state = State()

    /// Registers the launch handler exactly once per process (a second registration is fatal).
    /// Returns false below iOS 26 or when the scheduler refuses registration.
    @discardableResult
    public static func register(work: @escaping Work) -> Bool {
        guard isContinuedProcessingAvailable else { return false }
        state.lock.lock()
        state.work = work
        if state.registered {
            state.lock.unlock()
            return true
        }
        state.registered = true
        state.lock.unlock()

        if #available(iOS 26.0, *) {
            let accepted = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier, using: nil
            ) { bgTask in
                guard let task = bgTask as? BGContinuedProcessingTask else {
                    bgTask.setTaskCompleted(success: false)
                    return
                }
                state.lock.lock()
                state.expired = false
                let work = state.work
                state.lock.unlock()
                task.expirationHandler = {
                    state.lock.lock(); state.expired = true; state.lock.unlock()
                }
                task.progress.totalUnitCount = 1
                task.progress.completedUnitCount = 0
                let report: ProgressReporter = { completed, total in
                    task.progress.totalUnitCount = max(1, total)
                    task.progress.completedUnitCount = min(completed, total)
                }
                let isExpired: @Sendable () -> Bool = {
                    state.lock.lock(); defer { state.lock.unlock() }
                    return state.expired
                }
                let success = work?(report, isExpired) ?? false
                task.setTaskCompleted(success: success && !isExpired())
            }
            if !accepted {
                state.lock.lock(); state.registered = false; state.lock.unlock()
            }
            return accepted
        }
        return false
    }

    /// Submits a continued-processing request from the foreground user action. Returns false when
    /// unavailable or refused, in which case the caller runs in the foreground and the pipeline
    /// pauses + checkpoints when backgrounded.
    @discardableResult
    public static func submit(title: String = "Making your lesson video", subtitle: String = "Preparing scenes") -> Bool {
        guard isContinuedProcessingAvailable else { return false }
        if #available(iOS 26.0, *) {
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
            request.strategy = .queue
            do {
                try BGTaskScheduler.shared.submit(request)
                return true
            } catch {
                return false
            }
        }
        return false
    }
}

/// Short grace-period assertion for pre-iOS-26 systems: begin it when foreground work starts,
/// end it when pausing. It buys cleanup time only; the manifest is the real safety net.
@MainActor
public final class ShortBackgroundAssertion {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    public init() {}

    public func begin(name: String = "IconiqMedia") {
        guard identifier == .invalid else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    public func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
