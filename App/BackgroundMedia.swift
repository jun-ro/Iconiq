import Foundation
import IconiqCore
import IconiqMedia
import UIKit

/// Keeps a lesson video going after the user leaves the app, where iOS 26
/// allows it. Without that permission the video continues the next time the
/// app is open; finished scenes are never made twice.
actor BackgroundMedia: MediaProducing {
    private let pipeline: MediaPipeline
    private let progress = MediaProgress()

    init(pipeline: MediaPipeline) {
        self.pipeline = pipeline
        let progress = self.progress
        MediaBackgroundTask.register { report, isExpired in
            // Runs on a background queue of the system, so waiting here is fine.
            while let current = progress.current {
                report(current.done, current.total)
                if isExpired() {
                    Task { await pipeline.cancel(session: current.session) }
                    return false
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            return true
        }
    }

    func produce(session: UUID) async -> AsyncStream<MediaStage> {
        let stages = await pipeline.produce(session: session)
        let progress = self.progress
        return AsyncStream { continuation in
            let task = Task {
                var submitted = false
                for await stage in stages {
                    progress.update(session: session, stage: stage)
                    // Not before real work starts: opening a finished session
                    // also comes through here.
                    if !submitted, stage.isWorking {
                        submitted = true
                        MediaBackgroundTask.submit()
                    }
                    continuation.yield(stage)
                }
                progress.clear(session: session)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func cancel(session: UUID) async {
        await pipeline.cancel(session: session)
    }
}

private extension MediaStage {
    var isWorking: Bool {
        switch self {
        case .planning, .narrating, .rendering: return true
        case .finished, .paused, .failed: return false
        }
    }
}

private final class MediaProgress: @unchecked Sendable {
    struct Current {
        var session: UUID
        var done: Int64
        var total: Int64
    }

    private let lock = NSLock()
    private var value: Current?

    var current: Current? { lock.withLock { value } }

    func update(session: UUID, stage: MediaStage) {
        lock.withLock {
            switch stage {
            case .planning:
                value = Current(session: session, done: 0, total: 100)
            case .narrating(let done, let total):
                value = Current(session: session, done: Int64(done * 2), total: Int64(max(1, total) * 2))
            case .rendering(let done, let total):
                value = Current(session: session, done: Int64(done * 2 + 1), total: Int64(max(1, total) * 2))
            case .finished, .paused, .failed:
                if value?.session == session { value = nil }
            }
        }
    }

    func clear(session: UUID) {
        lock.withLock { if value?.session == session { value = nil } }
    }
}

/// iOS gives an app about 30 seconds after the user leaves. Saving the last
/// words and the notes request usually fit.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "Finish session") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
