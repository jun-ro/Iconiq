import CoreML
import FluidAudio
import Foundation
import IconiqCore

/// Which CoreML compute units the Nemotron encoder loaded with.
public enum NemotronComputeUnits: String, Sendable {
    case cpuAndNeuralEngine
    case cpuOnly

    var mlComputeUnits: MLComputeUnits {
        switch self {
        case .cpuAndNeuralEngine: return .cpuAndNeuralEngine
        case .cpuOnly: return .cpuOnly
        }
    }
}

/// Diagnostics: which compute units worked for the Nemotron model on this
/// OS version. Stored per model version + OS version, so a new OS (or a
/// new model build, where loading behaviour may differ) re-probes.
public enum NemotronComputeDiagnostics {
    public static func storedComputeUnits(defaults: UserDefaults = .standard) -> NemotronComputeUnits? {
        guard let raw = defaults.string(forKey: storageKey(defaults: defaults)) else { return nil }
        return NemotronComputeUnits(rawValue: raw)
    }

    static func store(_ units: NemotronComputeUnits, defaults: UserDefaults) {
        defaults.set(units.rawValue, forKey: storageKey(defaults: defaults))
    }

    static func storageKey(defaults: UserDefaults) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        return "iconiq.nemotronComputeUnits.\(NemotronInstaller.modelVersion).\(os)"
    }
}

enum NemotronLoadError: Error {
    case timedOut
}

/// Race helper for a load that may not be cancellable (Core ML loads can
/// ignore cancellation and hang). If the operation finishes after the
/// timeout — or after caller cancellation — its result is handed to
/// `onLateResult` (release it there) and can never replace the result the
/// caller already acted on.
enum LoadRace {
    static func run<T: Sendable>(
        timeout: TimeInterval,
        operation: @escaping @Sendable () async throws -> T,
        onLateResult: @escaping @Sendable (T) -> Void
    ) async throws -> T {
        let gate = OnceGate()
        let box = ContinuationBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                box.setContinuation(continuation)
                let task = Task {
                    do {
                        let value = try await operation()
                        if gate.claim() {
                            continuation.resume(returning: value)
                        } else {
                            onLateResult(value)
                        }
                    } catch {
                        if gate.claim() {
                            continuation.resume(throwing: error)
                        }
                        // Late errors after a timeout are dropped: the
                        // operation closure cleans up after itself.
                    }
                }
                box.setTask(task)
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                    if gate.claim() {
                        continuation.resume(throwing: NemotronLoadError.timedOut)
                    }
                }
            }
        } onCancel: {
            box.task?.cancel()
            if gate.claim() {
                box.continuation?.resume(throwing: CancellationError())
            }
        }
    }
}

final class ContinuationBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var continuation: CheckedContinuation<T, Error>?
    private(set) var task: Task<Void, Never>?

    func setContinuation(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock(); self.continuation = continuation; lock.unlock()
    }
    func setTask(_ task: Task<Void, Never>) {
        lock.lock(); self.task = task; lock.unlock()
    }
}

/// Loads the Nemotron streaming manager with `.cpuAndNeuralEngine` first
/// (time-limited), then `.cpuOnly`. Whichever worked is stored for
/// diagnostics. A Core ML load that outlives its time limit is released
/// when it eventually finishes and never replaces the working manager.
enum NemotronLoader {
    static func loadManager(
        directory: URL,
        timeout: TimeInterval = 25,
        defaults: UserDefaults = .standard
    ) async throws -> (manager: StreamingNemotronAsrManager, units: NemotronComputeUnits) {
        // What worked last time goes first, so a phone whose Neural Engine
        // cannot run the model does not wait for the time limit every lecture.
        let attempts: [NemotronComputeUnits] = NemotronComputeDiagnostics
            .storedComputeUnits(defaults: defaults) == .cpuOnly
            ? [.cpuOnly] : [.cpuAndNeuralEngine, .cpuOnly]
        let lateKey = NemotronComputeDiagnostics.storageKey(defaults: defaults)
        var lastError: Error?
        for (index, units) in attempts.enumerated() {
            try Task.checkCancellation()
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units.mlComputeUnits
            let manager = StreamingNemotronAsrManager(configuration: configuration, requestedChunkSize: .ms560)
            do {
                _ = try await LoadRace.run(timeout: timeout, operation: {
                    do {
                        try await manager.loadModels(from: directory)
                        return manager
                    } catch {
                        await manager.cleanup()
                        throw error
                    }
                }, onLateResult: { lateManager in
                    // Slow the first time, because iOS prepares the model for
                    // the chip and keeps the result. The next load is fast.
                    UserDefaults.standard.set(units.rawValue, forKey: lateKey)
                    Task { await lateManager.cleanup() }
                })
                NemotronComputeDiagnostics.store(units, defaults: defaults)
                return (manager, units)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if index == attempts.count - 1 {
                    throw error
                }
                // Timed out or failed: try the next compute-unit set. A
                // late-finishing first load is cleaned up by LoadRace.
                continue
            }
        }
        throw lastError ?? SpeechError.modelFailed("Nemotron model failed to load")
    }
}
