import Foundation
import XCTest
@testable import IconiqCore

final class FileSessionStoreTests: XCTestCase {
    private var root: URL!
    private var store: FileSessionStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconiqTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Sessions", isDirectory: true)
        store = FileSessionStore(root: root)
    }

    override func tearDownWithError() throws {
        if let parent = root?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    private func meta(title: String = "Lecture", createdAt: Date) -> SessionMeta {
        SessionMeta(title: title, createdAt: createdAt, engine: .nemotron)
    }

    private func segment(_ id: Int, text: String = "hello") -> TranscriptSegment {
        TranscriptSegment(id: id, words: [
            TranscriptWord(text: text, start: Double(id), end: Double(id) + 0.5, speaker: .slot(0)),
        ])
    }

    func testSaveLoadListRoundTripNewestFirst() async throws {
        let older = meta(title: "Older", createdAt: Date(timeIntervalSince1970: 1_000))
        let newer = meta(title: "Newer", createdAt: Date(timeIntervalSince1970: 2_000))
        try await store.save(older)
        try await store.save(newer)

        let loaded = try await store.load(older.id)
        XCTAssertEqual(loaded, older)
        let listed = try await store.list()
        XCTAssertEqual(listed.map(\.id), [newer.id, older.id])
    }

    func testLoadMissingThrowsNotFound() async {
        let id = UUID()
        do {
            _ = try await store.load(id)
            XCTFail("expected throw")
        } catch let error as FileSessionStoreError {
            XCTAssertEqual(error, .sessionNotFound(id))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testListSkipsCorruptAndMissingMeta() async throws {
        let good = meta(createdAt: Date(timeIntervalSince1970: 10))
        try await store.save(good)

        let corruptDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: corruptDir.appendingPathComponent("session.json"))

        let emptyDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        // A stray file in Sessions is ignored too.
        try Data("x".utf8).write(to: root.appendingPathComponent("stray.txt"))

        let listed = try await store.list()
        XCTAssertEqual(listed.map(\.id), [good.id])
    }

    func testDamagedMetaWithTranscriptIsRecovered() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1_000))
        try await store.save(session)
        try await store.append([segment(0), segment(1)], to: session.id)
        let file = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("session.json")
        try Data("not json".utf8).write(to: file)

        let listed = try await store.list()
        XCTAssertEqual(listed.map(\.id), [session.id])
        XCTAssertEqual(listed.first?.phase, .needsNotes)
        XCTAssertEqual(listed.first?.duration, 1.5)
        let loaded = try await store.load(session.id)
        XCTAssertEqual(loaded.title, "Recovered lecture")
    }

    func testAppendStillWritesWhenCallerIsCancelled() async throws {
        let session = meta(createdAt: .now)
        try await store.save(session)
        let store = try XCTUnwrap(self.store)
        let words = segment(7)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            try await store.append([words], to: session.id)
        }
        task.cancel()
        try await task.value
        let saved = try await store.transcript(session.id)
        XCTAssertEqual(saved, [words])
    }

    func testListEmptyWhenRootMissing() async throws {
        let listed = try await store.list()
        XCTAssertEqual(listed, [])
    }

    func testTranscriptAppendAndLastLinePerIDWinsSorted() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        try await store.append([segment(2, text: "two"), segment(0, text: "zero")], to: session.id)
        try await store.append([segment(1, text: "one"), segment(2, text: "two revised")], to: session.id)

        let transcript = try await store.transcript(session.id)
        XCTAssertEqual(transcript.map(\.id), [0, 1, 2])
        XCTAssertEqual(transcript.last?.text, "two revised")
    }

    func testTornLastLineIgnoredOnRead() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        try await store.append([segment(0)], to: session.id)

        let file = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("transcript.jsonl")
        let handle = try FileHandle(forUpdating: file)
        handle.seekToEndOfFile()
        try handle.write(contentsOf: Data("{\"id\":1,\"words\":[{\"text\":\"tor".utf8))
        try? handle.close()

        let transcript = try await store.transcript(session.id)
        XCTAssertEqual(transcript.map(\.id), [0])
    }

    func testAppendAfterTornLineDoesNotCorruptNextAppend() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        try await store.append([segment(0)], to: session.id)

        let file = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("transcript.jsonl")
        let handle = try FileHandle(forUpdating: file)
        handle.seekToEndOfFile()
        try handle.write(contentsOf: Data("{\"id\":1,\"words\":[{\"text\":\"tor".utf8))
        try? handle.close()

        try await store.append([segment(1, text: "after")], to: session.id)
        try await store.append([segment(2, text: "later")], to: session.id)

        let transcript = try await store.transcript(session.id)
        XCTAssertEqual(transcript.map(\.id), [0, 1, 2])
        XCTAssertEqual(transcript[1].text, "after")
        XCTAssertEqual(transcript[2].text, "later")
    }

    func testAppendAfterValidLineWithoutNewlineKeepsIt() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        try await store.append([segment(0)], to: session.id)

        // Simulate a crash that lost only the trailing newline.
        let file = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("transcript.jsonl")
        var data = try Data(contentsOf: file)
        if data.last == 0x0A { data.removeLast() }
        try data.write(to: file)

        try await store.append([segment(1, text: "next")], to: session.id)
        let transcript = try await store.transcript(session.id)
        XCTAssertEqual(transcript.map(\.id), [0, 1])
    }

    func testCorruptMiddleLineSkippedOthersKept() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        try await store.append([segment(0), segment(1), segment(2)], to: session.id)

        let file = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("transcript.jsonl")
        var lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        lines[1] = "garbage{"
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: false, encoding: .utf8)

        let transcript = try await store.transcript(session.id)
        XCTAssertEqual(transcript.map(\.id), [0, 2])
    }

    func testTranscriptOfUnknownSessionThrows() async throws {
        let id = UUID()
        do {
            _ = try await store.transcript(id)
            XCTFail("expected throw")
        } catch let error as FileSessionStoreError {
            XCTAssertEqual(error, .sessionNotFound(id))
        }
    }

    func testTranscriptOfSessionWithoutFileIsEmpty() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        let transcript = try await store.transcript(session.id)
        XCTAssertEqual(transcript, [])
    }

    func testNotesAndPlanRoundTripAndMissingIsNil() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        let missingNotes = try await store.notes(session.id)
        XCTAssertNil(missingNotes)
        let missingPlan = try await store.plan(session.id)
        XCTAssertNil(missingPlan)

        let notes = LectureNotes(title: "Cells", revision: 2, coveredThrough: 4)
        try await store.save(notes, for: session.id)
        let savedNotes = try await store.notes(session.id)
        XCTAssertEqual(savedNotes, notes)

        let plan = ScenePlan(title: "Cells", scenes: [])
        try await store.save(plan, for: session.id)
        let savedPlan = try await store.plan(session.id)
        XCTAssertEqual(savedPlan, plan)
    }

    func testCorruptNotesThrows() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        let file = root.appendingPathComponent(session.id.uuidString).appendingPathComponent("notes.json")
        try Data("{bad".utf8).write(to: file)
        do {
            _ = try await store.notes(session.id)
            XCTFail("expected throw")
        } catch let error as FileSessionStoreError {
            XCTAssertEqual(error, .corruptSession(session.id))
        }
    }

    func testDeleteRemovesSessionAndIsIdempotent() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        try await store.append([segment(0)], to: session.id)
        try await store.delete(session.id)
        let remaining = try await store.list()
        XCTAssertEqual(remaining, [])
        try await store.delete(session.id) // second delete: no throw
    }

    func testMediaDirectoryCreated() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        let dir = try await store.mediaDirectory(session.id)
        XCTAssertEqual(dir.lastPathComponent, "media")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    func testVoicesBesideSessionsRoundTrip() async throws {
        XCTAssertEqual(store.voicesURL.deletingLastPathComponent(), root.deletingLastPathComponent())
        XCTAssertEqual(store.voicesURL.lastPathComponent, "voices.json")
        let initialVoices = try await store.voices()
        XCTAssertEqual(initialVoices, [])

        let voices = [
            VoiceProfile(name: "Lecturer", embedding: [0.1, 0.2], createdAt: Date(timeIntervalSince1970: 5)),
            VoiceProfile(name: "Guest", embedding: [0.3], createdAt: Date(timeIntervalSince1970: 6)),
        ]
        try await store.save(voices)
        let savedVoices = try await store.voices()
        XCTAssertEqual(savedVoices, voices)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.voicesURL.path))
    }

    func testDefaultRootEndsInSessions() {
        XCTAssertEqual(FileSessionStore.defaultRoot.lastPathComponent, "Sessions")
        XCTAssertEqual(FileSessionStore.defaultVoicesURL.lastPathComponent, "voices.json")
    }

    func testAtomicSaveLeavesNoTempFiles() async throws {
        let session = meta(createdAt: Date(timeIntervalSince1970: 1))
        try await store.save(session)
        let dir = root.appendingPathComponent(session.id.uuidString)
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(contents, ["session.json"])
    }
}
