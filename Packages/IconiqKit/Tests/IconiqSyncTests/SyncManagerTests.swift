import Foundation
import XCTest
@testable import IconiqSync
import IconiqCore

final class SyncManagerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "IconiqSyncTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeMeta(id: UUID = UUID(), title: String = "Cells and DNA",
                          phase: SessionPhase = .ready) -> SessionMeta {
        SessionMeta(id: id, title: title,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    duration: 60, phase: phase, engine: .nemotron,
                    speakers: [SessionSpeaker(slot: 0, name: "Lecturer", heardSeconds: 50),
                               SessionSpeaker(slot: 1, name: nil, heardSeconds: 5)])
    }

    private func makeSegments() -> [TranscriptSegment] {
        [TranscriptSegment(id: 1, words: [
            TranscriptWord(text: "Cells", start: 0, end: 0.4, speaker: .slot(0)),
            TranscriptWord(text: "divide.", start: 0.4, end: 0.9, speaker: .slot(0)),
            TranscriptWord(text: "Really?", start: 2, end: 2.5, speaker: .slot(1)),
        ])]
    }

    private func makeNotes() -> LectureNotes {
        LectureNotes(title: "Cell division", revision: 1, sections: [
            NoteSection(id: "s1", title: "Mitosis", bullets: [
                NoteBullet(id: "b1", text: "Energy $E=mc^2$ is conserved.", sources: [1]),
            ]),
        ], coveredThrough: 1)
    }

    private func makeManager(store: FakeSessionStore, destination: FakeDestination,
                             network: FakeNetwork, secrets: MemorySecretStore = MemorySecretStore(),
                             wifiOnly: Bool = false, includeVideos: Bool = true) async throws -> (SyncManager, MemorySecretStore) {
        let manager = SyncManager(sessionStore: store, secrets: secrets, defaults: defaults,
                                  network: network, makeDestination: { _ in destination })
        try await manager.save(SyncSettings(kind: .tailscale,
                                            serverURL: URL(string: "https://pc.tailnet.ts.net"),
                                            username: "iconiq", folderName: "Iconiq",
                                            wifiOnly: wifiOnly, includeVideos: includeVideos),
                               password: "pw-secret")
        return (manager, secrets)
    }

    func testSyncUploadsFinishedSessionExportsWithTimesSpeakersAndLaTeX() async throws {
        let store = FakeSessionStore()
        let meta = makeMeta()
        try store.addSession(meta, segments: makeSegments(), notes: makeNotes(),
                             mediaFiles: [("scene1.png", "PNGDATA"), ("video.mp4", "VIDEODATA"), ("audio.m4a", "SKIPME"),
                                          ("video.tmp.mp4", "UNFINISHED")])
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()

        let paths = dest.uploadedPaths()
        XCTAssertTrue(paths.contains { $0.hasSuffix("/transcript.txt") }, paths.description)
        XCTAssertTrue(paths.contains { $0.hasSuffix("/notes.md") })
        XCTAssertTrue(paths.contains { $0.hasSuffix("/session.json") })
        XCTAssertTrue(paths.contains { $0.hasSuffix("/media/scene1.png") })
        XCTAssertTrue(paths.contains { $0.hasSuffix("/media/video.mp4") })
        XCTAssertFalse(paths.contains { $0.hasSuffix(".tmp.mp4") })
        XCTAssertFalse(paths.contains { $0.contains("audio") }, "non still/video media must be skipped")
        // Order: text/JSON first, stills, video last.
        XCTAssertTrue(paths.last?.hasSuffix("/media/video.mp4") == true, paths.description)

        let transcript = String(data: dest.data(forPathSuffix: "/transcript.txt") ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(transcript.contains("[00:00] Lecturer: Cells divide."), transcript)
        XCTAssertTrue(transcript.contains("[00:02] Speaker 2: Really?"), transcript)

        let notes = String(data: dest.data(forPathSuffix: "/notes.md") ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(notes.contains("# Cell division"), notes)
        XCTAssertTrue(notes.contains("## Mitosis"), notes)
        XCTAssertTrue(notes.contains("$E=mc^2$"), notes)

        let sessionJSON = String(data: dest.data(forPathSuffix: "/session.json") ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(sessionJSON.contains(meta.id.uuidString), sessionJSON)
        let syncedNow = await manager.isSynced(meta.id)
        XCTAssertTrue(syncedNow)
    }

    func testRecordingSessionIsSkipped() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(phase: .recording), segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        XCTAssertTrue(dest.uploadedPaths().isEmpty)
    }

    func testVideosExcludedWhenDisabled() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(), segments: makeSegments(), notes: makeNotes(),
                             mediaFiles: [("video.mp4", "V"), ("s.png", "P")])
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true), includeVideos: false)
        await manager.syncNow()
        XCTAssertFalse(dest.uploadedPaths().contains { $0.hasSuffix("video.mp4") })
        XCTAssertTrue(dest.uploadedPaths().contains { $0.hasSuffix("s.png") })
    }

    func testSecondSyncUploadsNothingAndChangedFileReuploadsAlone() async throws {
        let store = FakeSessionStore()
        let meta = makeMeta()
        try store.addSession(meta, segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        let firstCount = dest.uploadedPaths().count
        XCTAssertGreaterThan(firstCount, 0)

        await manager.syncNow()
        XCTAssertEqual(dest.uploadedPaths().count, firstCount, "unchanged files must not re-upload")

        var segments = makeSegments()
        segments.append(TranscriptSegment(id: 2, words: [TranscriptWord(text: "New", start: 5, end: 5.5, speaker: .slot(0))]))
        store.segments[meta.id] = segments
        await manager.syncNow()
        let newPaths = Array(dest.uploadedPaths().dropFirst(firstCount))
        XCTAssertEqual(newPaths.compactMap { $0.hasSuffix("/transcript.txt") ? $0 : nil }.count, 1, newPaths.description)
        XCTAssertEqual(newPaths.count, 1, "only the changed transcript should re-upload: \(newPaths)")
        let syncedNow = await manager.isSynced(meta.id)
        XCTAssertTrue(syncedNow)
    }

    func testChangingComputerUploadsEverythingAgain() async throws {
        let store = FakeSessionStore()
        let meta = makeMeta()
        try store.addSession(meta, segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        XCTAssertEqual(dest.uploadedPaths().count, 3)

        try await manager.save(SyncSettings(kind: .tailscale, serverURL: URL(string: "https://other.tailnet.ts.net"),
                                            username: "iconiq", wifiOnly: false), password: nil)
        let syncedBefore = await manager.isSynced(meta.id)
        XCTAssertFalse(syncedBefore)
        await manager.syncNow()
        XCTAssertEqual(dest.uploadedPaths().count, 6)
    }

    func testLectureFinishedDuringASyncIsIncluded() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(title: "First"), segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        dest.gateOpen = false
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        async let first: Void = manager.syncNow()
        while dest.maxConcurrent == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        let second = makeMeta(title: "Second")
        try store.addSession(second, segments: makeSegments(), notes: makeNotes())
        async let again: Void = manager.syncNow()
        try await Task.sleep(nanoseconds: 200_000_000)
        dest.releaseGate()
        _ = await (first, again)
        let synced = await manager.isSynced(second.id)
        XCTAssertTrue(synced)
    }

    func testRenameKeepsSameRemoteFolder() async throws {
        let store = FakeSessionStore()
        var meta = makeMeta(title: "Original Title")
        try store.addSession(meta, segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        let firstFolder = dest.uploadedPaths().first?.split(separator: "/").dropFirst().first.map(String.init)
        XCTAssertNotNil(firstFolder)

        meta.title = "Renamed Completely Different"
        try await store.save(meta)
        await manager.syncNow()
        let later = Array(dest.uploadedPaths().dropFirst(3))
        for path in later {
            XCTAssertTrue(path.contains("/\(firstFolder!)/"), "rename must not move folder: \(path) vs \(firstFolder!)")
        }
        XCTAssertEqual(Set(dest.uploadedPaths().map { $0.split(separator: "/").dropFirst().first.map(String.init) ?? "" }).count, 1)
    }

    func testUnsafeTitleProducesSafeFolderName() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(title: "../../evil:bad?#title/withslashes..."), segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        let first = dest.uploadedPaths().first ?? ""
        let components = first.split(separator: "/").map(String.init)
        XCTAssertEqual(components.count, 3, first) // Iconiq / folder / file
        let folder = components[1]
        XCTAssertFalse(folder.contains(".."), folder)
        XCTAssertFalse(folder.contains(":"), folder)
        XCTAssertFalse(folder.contains("?"), folder)
        XCTAssertFalse(folder.contains("#"), folder)
        XCTAssertTrue(folder.hasPrefix("2023-11-14-"), folder)
    }

    func testSameTitleSessionsGetDifferentFolders() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(title: "Same Lecture"), segments: makeSegments(), notes: makeNotes())
        try store.addSession(makeMeta(title: "Same Lecture"), segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        let folders = Set(dest.uploadedPaths().compactMap { path -> String? in
            let parts = path.split(separator: "/")
            return parts.count > 2 ? String(parts[1]) : nil
        })
        XCTAssertEqual(folders.count, 2, dest.uploadedPaths().description)
    }

    func testWiFiOnlyWaitsOffWiFiThenSyncs() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(), segments: makeSegments(), notes: makeNotes())
        let network = FakeNetwork(wifi: false)
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: network, wifiOnly: true)
        await manager.syncNow()
        XCTAssertTrue(dest.uploadedPaths().isEmpty)
        network.setWiFi(true)
        await manager.syncNow()
        XCTAssertFalse(dest.uploadedPaths().isEmpty)
    }

    func testConcurrentSyncNowCallsCoalesceIntoOneRun() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(), segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        dest.gateOpen = false
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        async let a: Void = manager.syncNow()
        async let b: Void = manager.syncNow()
        async let c: Void = manager.syncNow()
        try? await Task.sleep(nanoseconds: 300_000_000)
        dest.releaseGate()
        _ = await (a, b, c)
        XCTAssertEqual(dest.maxConcurrent, 1)
        // 3 export files uploaded exactly once each.
        XCTAssertEqual(dest.uploadedPaths().count, 3, dest.uploadedPaths().description)
    }

    func testFailureResumesWithOnlyRemainingFiles() async throws {
        let store = FakeSessionStore()
        let meta = makeMeta()
        try store.addSession(meta, segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        dest.failOncePathContains = "notes.md"
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.syncNow()
        XCTAssertEqual(dest.uploadedPaths().map { $0.split(separator: "/").last.map(String.init) ?? "" }, ["transcript.txt"])
        let syncedNow = await manager.isSynced(meta.id)
        XCTAssertFalse(syncedNow)

        await manager.syncNow()
        let names = dest.uploadedPaths().map { $0.split(separator: "/").last.map(String.init) ?? "" }
        XCTAssertEqual(names, ["transcript.txt", "notes.md", "session.json"], names.description)
        let syncedLater = await manager.isSynced(meta.id)
        XCTAssertTrue(syncedLater)
    }

    func testTestUploadsSmallFileAndReportsFailure() async throws {
        let store = FakeSessionStore()
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        try await manager.test()
        XCTAssertTrue(dest.uploadedPaths().contains { $0.hasSuffix(".iconiq-sync-test.txt") }, dest.uploadedPaths().description)

        dest.checkError = SyncError.unauthorized
        do { try await manager.test(); XCTFail("expected throw") }
        catch let error as SyncError { XCTAssertEqual(error, .unauthorized) }
        catch { XCTFail("wrong error \(error)") }
    }

    func testPasswordGoesThroughSecretStoreNotDefaults() async throws {
        let store = FakeSessionStore()
        let dest = FakeDestination()
        let secrets = MemorySecretStore()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true), secrets: secrets)
        XCTAssertEqual(try secrets.read(SyncSupport.webDAVPasswordKey), "pw-secret")
        let persisted = defaults.data(forKey: "sync.settings").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(persisted.contains("pw-secret"), persisted)
        // nil password keeps the saved one.
        try await manager.save(SyncSettings(kind: .tailscale, serverURL: URL(string: "https://pc.tailnet.ts.net"), username: "iconiq"), password: nil)
        XCTAssertEqual(try secrets.read(SyncSupport.webDAVPasswordKey), "pw-secret")
    }

    func testStatusStreamEmitsCurrentStatusFirst() async throws {
        let store = FakeSessionStore()
        try store.addSession(makeMeta(), segments: makeSegments(), notes: makeNotes())
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        let stream = await manager.statuses()
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .idle(lastSync: nil))
        await manager.syncNow()
        let second = await iterator.next()
        XCTAssertEqual(second, .syncing(done: 0, total: 3))
    }

    func testGoogleClientIDStoredSeparatelyFromSettings() async throws {
        let store = FakeSessionStore()
        let dest = FakeDestination()
        let (manager, _) = try await makeManager(store: store, destination: dest, network: FakeNetwork(wifi: true))
        await manager.setGoogleClientID("999-xyz.apps.googleusercontent.com")
        let clientID = await manager.googleClientID()
        XCTAssertEqual(clientID, "999-xyz.apps.googleusercontent.com")
        let persisted = defaults.data(forKey: "sync.settings").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(persisted.contains("999-xyz"), persisted)
        XCTAssertEqual(defaults.string(forKey: "google.oauthClientID"), "999-xyz.apps.googleusercontent.com")
    }

    func testConnectGoogleWithoutClientIDExplainsSetGoogleClientID() async throws {
        let store = FakeSessionStore()
        let dest = FakeDestination()
        let manager = SyncManager(sessionStore: store, secrets: MemorySecretStore(), defaults: defaults,
                                  network: FakeNetwork(wifi: true), makeDestination: { _ in dest },
                                  googleAuth: GoogleAuth(clientID: "", secrets: MemorySecretStore(), session: stubSession()))
        do { try await manager.connectGoogleDrive(); XCTFail("expected throw") }
        catch let error as SyncError {
            guard case .signInFailed(let message) = error else { return XCTFail("wrong case \(error)") }
            XCTAssertTrue(message.contains("setGoogleClientID"), message)
        }
    }
}
