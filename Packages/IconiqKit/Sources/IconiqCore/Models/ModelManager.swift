import Foundation

public enum ModelManagerError: Error, Equatable, Sendable {
    case unknownModel(ModelID)
}

/// Combines `ModelInstalling` values into `ModelManaging`.
///
/// - One install at a time per model; repeated `install` calls join the
///   running one (the first call's `allowCellular` wins).
/// - `cancel` cancels the running install and leaves the model
///   `.notInstalled`; cancelling with nothing running is a no-op.
/// - `updates(for:)` emits the current state first, then each change, to
///   every subscriber. Progress (`downloading`) events are coalesced to
///   about 10 per second per model, with a trailing event so the latest
///   fraction is not lost. Dead subscribers are dropped.
/// - Unknown models report `.unavailable`. A failed install reports
///   `.failed`; `remove` rethrows installer errors.
public actor ModelManager: ModelManaging {
    private let installersByModel: [ModelID: any ModelInstalling]
    private var states: [ModelID: ModelState] = [:]
    private var subscribers: [ModelID: [UUID: AsyncStream<ModelState>.Continuation]] = [:]
    private var installTasks: [ModelID: Task<Void, Never>] = [:]
    private var installTokens: [ModelID: UUID] = [:]
    private var lastProgressEmit: [ModelID: Date] = [:]
    private var pendingProgress: [ModelID: Double] = [:]
    private var progressFlushScheduled: [ModelID: Bool] = [:]
    private var lastReportedProgress: [ModelID: Double] = [:]

    private static let progressInterval: TimeInterval = 0.1

    public init(installers: [any ModelInstalling]) {
        var byModel: [ModelID: any ModelInstalling] = [:]
        for installer in installers where byModel[installer.model] == nil {
            byModel[installer.model] = installer
        }
        self.installersByModel = byModel
    }

    // MARK: - State

    public func state(of model: ModelID) async -> ModelState {
        if let current = states[model] {
            switch current {
            case .downloading, .failed:
                // In-flight progress and terminal failures are manager-owned;
                // re-resolving would erase them (a failed install is, after
                // all, also "not installed").
                return current
            case .unavailable, .notInstalled, .installed:
                break
            }
        }
        return await resolveState(for: model)
    }

    public func updates(for model: ModelID) async -> AsyncStream<ModelState> {
        let initial = await state(of: model)
        let id = UUID()
        let (stream, continuation) = AsyncStream<ModelState>.makeStream(bufferingPolicy: .unbounded)
        continuation.onTermination = { [id] _ in
            Task { await self.removeSubscriber(id, for: model) }
        }
        subscribers[model, default: [:]][id] = continuation
        continuation.yield(initial)
        return stream
    }

    // MARK: - Install / cancel / remove

    public func install(_ model: ModelID, allowCellular: Bool) async {
        guard installersByModel[model] != nil else {
            setState(.unavailable(reason: "Unknown model"), for: model)
            return
        }
        if let running = installTasks[model] {
            await running.value
            return
        }
        let token = UUID()
        let task = Task {
            await self.performInstall(model, allowCellular: allowCellular, token: token)
        }
        installTokens[model] = token
        installTasks[model] = task
        await task.value
    }

    public func cancel(_ model: ModelID) async {
        guard let running = installTasks[model] else { return }
        running.cancel()
        await running.value
    }

    public func remove(_ model: ModelID) async throws {
        guard let installer = installersByModel[model] else {
            throw ModelManagerError.unknownModel(model)
        }
        if let running = installTasks[model] {
            running.cancel()
            await running.value
        }
        try await installer.remove()
        lastReportedProgress[model] = nil
        setState(.notInstalled(approximateBytes: installer.approximateBytes), for: model)
    }

    // MARK: - Install execution

    private func performInstall(_ model: ModelID, allowCellular: Bool, token: UUID) async {
        defer {
            if installTokens[model] == token {
                installTokens[model] = nil
                installTasks[model] = nil
            }
        }
        guard let installer = installersByModel[model] else {
            setState(.unavailable(reason: "Unknown model"), for: model)
            return
        }
        if let reason = await installer.unavailableReason() {
            setState(.unavailable(reason: reason), for: model)
            return
        }
        if Task.isCancelled {
            setState(.notInstalled(approximateBytes: installer.approximateBytes), for: model)
            return
        }
        if await installer.isInstalled() {
            setState(.installed, for: model)
            return
        }
        lastReportedProgress[model] = nil
        setState(.downloading(fraction: 0), for: model)
        do {
            try await installer.install(allowCellular: allowCellular) { [model] fraction in
                Task { await self.noteProgress(model, fraction: fraction) }
            }
        } catch {
            if Task.isCancelled {
                setState(.notInstalled(approximateBytes: installer.approximateBytes), for: model)
            } else {
                setState(.failed(String(describing: error)), for: model)
            }
            return
        }
        if Task.isCancelled {
            setState(.notInstalled(approximateBytes: installer.approximateBytes), for: model)
            return
        }
        setState(.installed, for: model)
    }

    private func noteProgress(_ model: ModelID, fraction raw: Double) {
        guard installTasks[model] != nil, raw.isFinite else { return }
        let fraction = min(1, max(0, raw))
        if let last = lastReportedProgress[model], fraction < last { return }
        lastReportedProgress[model] = fraction
        states[model] = .downloading(fraction: fraction)

        let now = Date.now
        if let lastEmit = lastProgressEmit[model],
           now.timeIntervalSince(lastEmit) < Self.progressInterval {
            pendingProgress[model] = fraction
            scheduleProgressFlush(for: model)
            return
        }
        pendingProgress[model] = nil
        lastProgressEmit[model] = now
        emit(.downloading(fraction: fraction), for: model)
    }

    private func scheduleProgressFlush(for model: ModelID) {
        guard progressFlushScheduled[model] != true else { return }
        progressFlushScheduled[model] = true
        Task {
            try? await Task.sleep(for: .seconds(Self.progressInterval))
            await self.flushProgress(for: model)
        }
    }

    private func flushProgress(for model: ModelID) {
        progressFlushScheduled[model] = false
        guard let pending = pendingProgress[model],
              let current = states[model], case .downloading = current
        else { return }
        pendingProgress[model] = nil
        lastProgressEmit[model] = .now
        states[model] = .downloading(fraction: pending)
        emit(.downloading(fraction: pending), for: model)
    }

    // MARK: - State helpers

    private func resolveState(for model: ModelID) async -> ModelState {
        guard let installer = installersByModel[model] else {
            let state = ModelState.unavailable(reason: "Unknown model")
            states[model] = state
            return state
        }
        let resolved: ModelState
        if let reason = await installer.unavailableReason() {
            resolved = .unavailable(reason: reason)
        } else if await installer.isInstalled() {
            resolved = .installed
        } else {
            resolved = .notInstalled(approximateBytes: installer.approximateBytes)
        }
        states[model] = resolved
        return resolved
    }

    private func setState(_ state: ModelState, for model: ModelID) {
        states[model] = state
        pendingProgress[model] = nil
        lastProgressEmit[model] = .distantPast
        emit(state, for: model)
    }

    private func emit(_ state: ModelState, for model: ModelID) {
        guard var modelSubscribers = subscribers[model], !modelSubscribers.isEmpty else { return }
        for (id, continuation) in modelSubscribers {
            if case .terminated = continuation.yield(state) {
                modelSubscribers[id] = nil
            }
        }
        subscribers[model] = modelSubscribers.isEmpty ? nil : modelSubscribers
    }

    private func removeSubscriber(_ id: UUID, for model: ModelID) {
        subscribers[model]?[id] = nil
        if subscribers[model]?.isEmpty == true {
            subscribers[model] = nil
        }
    }
}
