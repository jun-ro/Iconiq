import Foundation
import XCTest
@testable import IconiqCore

private final class FakeInstaller: ModelInstalling, @unchecked Sendable {
    let model: ModelID
    private let bytes: Int64?
    private let unavailable: String?
    private let stepProgress: [Double]
    private let stepDelay: Duration
    private let failure: Error?
    private let lock = NSLock()
    private var installedFlag: Bool
    private var installCalls = 0
    private var removeCalls = 0
    private var cancelled = false

    init(
        model: ModelID, bytes: Int64? = 1234, unavailable: String? = nil,
        installed: Bool = false, stepProgress: [Double] = [], stepDelay: Duration = .milliseconds(10),
        failure: Error? = nil
    ) {
        self.model = model
        self.bytes = bytes
        self.unavailable = unavailable
        self.installedFlag = installed
        self.stepProgress = stepProgress
        self.stepDelay = stepDelay
        self.failure = failure
    }

    var approximateBytes: Int64? { bytes }
    var installCallCount: Int { lock.withLock { installCalls } }
    var removeCallCount: Int { lock.withLock { removeCalls } }
    var sawCancellation: Bool { lock.withLock { cancelled } }

    func unavailableReason() async -> String? { unavailable }

    func isInstalled() async -> Bool { lock.withLock { installedFlag } }

    func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        lock.withLock { installCalls += 1; cancelled = false }
        for step in stepProgress {
            do {
                try await Task.sleep(for: stepDelay)
                try Task.checkCancellation()
            } catch {
                lock.withLock { cancelled = true }
                throw CancellationError()
            }
            progress(step)
        }
        if let failure { throw failure }
        lock.withLock { installedFlag = true }
    }

    func remove() async throws {
        lock.withLock { removeCalls += 1; installedFlag = false }
    }
}

private struct FakeInstallError: Error, Equatable, Sendable { var code: Int }

private final class StateCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffered: [ModelState] = []
    func append(_ state: ModelState) { lock.withLock { buffered.append(state) } }
    var states: [ModelState] { lock.withLock { buffered } }
    var downloadingFractions: [Double] {
        states.compactMap { if case .downloading(let f) = $0 { return f }; return nil }
    }
}

final class ModelManagerTests: XCTestCase {
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    func testUnknownModelReportsUnavailable() async {
        let manager = ModelManager(installers: [])
        let state = await manager.state(of: .speakerFocus)
        guard case .unavailable = state else { return XCTFail("expected unavailable, got \(state)") }

        await manager.install(.speakerFocus, allowCellular: false)
        let after = await manager.state(of: .nemotronSpeech)
        guard case .unavailable = after else { return XCTFail("expected unavailable, got \(after)") }

        do {
            try await manager.remove(.speakerFocus)
            XCTFail("expected throw")
        } catch let error as ModelManagerError {
            XCTAssertEqual(error, .unknownModel(.speakerFocus))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testInitialStates() async {
        let installed = FakeInstaller(model: .nemotronSpeech, installed: true)
        let missing = FakeInstaller(model: .speakerFocus, bytes: 999)
        let blocked = FakeInstaller(model: .voiceMatch, unavailable: "Needs iOS 26")
        let manager = ModelManager(installers: [installed, missing, blocked])

        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .installed)
        let missingState = await manager.state(of: .speakerFocus)
        XCTAssertEqual(missingState, .notInstalled(approximateBytes: 999))
        let blockedState = await manager.state(of: .voiceMatch)
        XCTAssertEqual(blockedState, .unavailable(reason: "Needs iOS 26"))
    }

    func testInstallSuccessAndUpdatesSequence() async {
        let fake = FakeInstaller(model: .nemotronSpeech, stepProgress: [0.25, 0.5, 0.75], stepDelay: .milliseconds(30))
        let manager = ModelManager(installers: [fake])
        let collector = StateCollector()
        let stream = await manager.updates(for: .nemotronSpeech)
        let consumer = Task {
            for await state in stream {
                collector.append(state)
                if case .installed = state { break }
            }
        }
        await manager.install(.nemotronSpeech, allowCellular: false)
        _ = await waitUntil { collector.states.contains(.installed) }
        consumer.cancel()

        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .installed)
        XCTAssertEqual(collector.states.first, .notInstalled(approximateBytes: 1234))
        XCTAssertEqual(collector.states.last, .installed)
        XCTAssertTrue(collector.downloadingFractions.contains(0.25))
        XCTAssertEqual(fake.installCallCount, 1)
    }

    func testSecondInstallWhenAlreadyInstalledDoesNotRedownload() async {
        let fake = FakeInstaller(model: .nemotronSpeech, installed: true)
        let manager = ModelManager(installers: [fake])
        await manager.install(.nemotronSpeech, allowCellular: true)
        XCTAssertEqual(fake.installCallCount, 0)
        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .installed)
    }

    func testConcurrentInstallCallsJoinRunningInstall() async {
        let steps = (1...10).map { Double($0) / 10 }
        let fake = FakeInstaller(model: .nemotronSpeech, stepProgress: steps, stepDelay: .milliseconds(40))
        let manager = ModelManager(installers: [fake])
        async let first = manager.install(.nemotronSpeech, allowCellular: false)
        async let second = manager.install(.nemotronSpeech, allowCellular: true)
        await first
        await second
        XCTAssertEqual(fake.installCallCount, 1)
        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .installed)
    }

    func testCancelStopsInstallAndReportsNotInstalled() async {
        let fake = FakeInstaller(model: .nemotronSpeech, stepProgress: Array(repeating: 0.5, count: 100), stepDelay: .milliseconds(20))
        let manager = ModelManager(installers: [fake])
        let installing = Task { await manager.install(.nemotronSpeech, allowCellular: false) }
        let started = await waitUntil { fake.installCallCount == 1 }
        XCTAssertTrue(started)

        await manager.cancel(.nemotronSpeech)
        await installing.value

        XCTAssertTrue(fake.sawCancellation)
        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .notInstalled(approximateBytes: 1234))
        let isInstalled = await fake.isInstalled()
        XCTAssertFalse(isInstalled)
    }

    func testCancelWithNothingRunningIsNoOp() async {
        let fake = FakeInstaller(model: .nemotronSpeech)
        let manager = ModelManager(installers: [fake])
        await manager.cancel(.nemotronSpeech)
        XCTAssertEqual(fake.installCallCount, 0)
    }

    func testFailedInstallReportsFailed() async {
        let fake = FakeInstaller(model: .nemotronSpeech, stepProgress: [0.1], failure: FakeInstallError(code: 7))
        let manager = ModelManager(installers: [fake])
        await manager.install(.nemotronSpeech, allowCellular: false)
        let state = await manager.state(of: .nemotronSpeech)
        guard case .failed(let message) = state else { return XCTFail("expected failed, got \(state)") }
        XCTAssertFalse(message.isEmpty)
        let isInstalled = await fake.isInstalled()
        XCTAssertFalse(isInstalled)
    }

    func testRemoveDeletesAndReportsNotInstalled() async {
        let fake = FakeInstaller(model: .nemotronSpeech, installed: true)
        let manager = ModelManager(installers: [fake])
        try? await manager.remove(.nemotronSpeech)
        XCTAssertEqual(fake.removeCallCount, 1)
        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .notInstalled(approximateBytes: 1234))
    }

    func testProgressEventsAreRateLimited() async {
        // 100 progress callbacks over ~200ms: subscribers should see far
        // fewer than 100 downloading events (about 10/s).
        let steps = (1...100).map { Double($0) / 100 }
        let fake = FakeInstaller(model: .nemotronSpeech, stepProgress: steps, stepDelay: .milliseconds(2))
        let manager = ModelManager(installers: [fake])
        let collector = StateCollector()
        let stream = await manager.updates(for: .nemotronSpeech)
        let consumer = Task {
            for await state in stream {
                collector.append(state)
                if case .installed = state { break }
            }
        }
        await manager.install(.nemotronSpeech, allowCellular: false)
        _ = await waitUntil { collector.states.contains(.installed) }
        consumer.cancel()

        XCTAssertLessThan(collector.downloadingFractions.count, 20)
        XCTAssertEqual(collector.states.last, .installed)
    }

    func testEverySubscriberGetsCurrentStateFirst() async {
        let fake = FakeInstaller(model: .nemotronSpeech, installed: true)
        let manager = ModelManager(installers: [fake])
        let streamA = await manager.updates(for: .nemotronSpeech)
        let streamB = await manager.updates(for: .nemotronSpeech)
        var iterA = streamA.makeAsyncIterator()
        var iterB = streamB.makeAsyncIterator()
        let firstA = await iterA.next()
        let firstB = await iterB.next()
        XCTAssertEqual(firstA, .installed)
        XCTAssertEqual(firstB, .installed)
    }

    func testSubscriberBreakingEarlyDoesNotBlockOthers() async {
        let fake = FakeInstaller(model: .nemotronSpeech, stepProgress: [0.5, 1.0], stepDelay: .milliseconds(30))
        let manager = ModelManager(installers: [fake])

        let shortLived = Task {
            let stream = await manager.updates(for: .nemotronSpeech)
            for await _ in stream { break }
        }
        _ = await shortLived.value
        // Give the termination handler a moment to run.
        try? await Task.sleep(for: .milliseconds(50))

        let collector = StateCollector()
        let stream = await manager.updates(for: .nemotronSpeech)
        let consumer = Task {
            for await state in stream {
                collector.append(state)
                if case .installed = state { break }
            }
        }
        await manager.install(.nemotronSpeech, allowCellular: false)
        _ = await waitUntil { collector.states.contains(.installed) }
        consumer.cancel()
        XCTAssertEqual(collector.states.first, .notInstalled(approximateBytes: 1234))
        XCTAssertEqual(collector.states.last, .installed)
    }

    func testInstallsOfDifferentModelsAreIndependent() async {
        let speech = FakeInstaller(model: .nemotronSpeech, stepProgress: [1.0], stepDelay: .milliseconds(20))
        let speaker = FakeInstaller(model: .speakerFocus, stepProgress: [1.0], stepDelay: .milliseconds(20))
        let manager = ModelManager(installers: [speech, speaker])
        async let a = manager.install(.nemotronSpeech, allowCellular: false)
        async let b = manager.install(.speakerFocus, allowCellular: false)
        await a
        await b
        XCTAssertEqual(speech.installCallCount, 1)
        XCTAssertEqual(speaker.installCallCount, 1)
        let state = await manager.state(of: .nemotronSpeech)
        XCTAssertEqual(state, .installed)
        let speakerState = await manager.state(of: .speakerFocus)
        XCTAssertEqual(speakerState, .installed)
    }
}
