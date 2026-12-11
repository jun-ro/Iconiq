import Foundation
import XCTest
@testable import IconiqCore

final class ContractRoundTripTests: XCTestCase {
    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        let data = try makeEncoder().encode(value)
        let decoded = try makeDecoder().decode(T.self, from: data)
        XCTAssertEqual(decoded, value, file: file, line: line)
        return decoded
    }

    func testSpeakerLabelRoundTrip() throws {
        let labels: [SpeakerLabel] = [.pending, .unknown, .overlap, .slot(0), .slot(7)]
        for label in labels {
            _ = try roundTrip(label)
        }
    }

    func testSpeakerLabelWireFormat() throws {
        // Synthesized Codable encodes every case as a single-key object.
        let pending = try makeEncoder().encode(SpeakerLabel.pending)
        XCTAssertEqual(String(data: pending, encoding: .utf8), "{\"pending\":{}}")
        let slot = try makeEncoder().encode(SpeakerLabel.slot(7))
        XCTAssertEqual(String(data: slot, encoding: .utf8), "{\"slot\":{\"_0\":7}}")
        let decoded = try makeDecoder().decode(SpeakerLabel.self, from: Data("{\"overlap\":{}}".utf8))
        XCTAssertEqual(decoded, .overlap)
    }

    func testTranscriptWordAndSegmentRoundTrip() throws {
        let segment = TranscriptSegment(id: 12, words: [
            TranscriptWord(text: "Hello", start: 0, end: 0.5, speaker: .slot(1)),
            TranscriptWord(text: "world", start: 0.5, end: 1.1, speaker: .pending),
            TranscriptWord(text: "again", start: 1.1, end: 1.6, speaker: .overlap),
        ])
        let decoded = try roundTrip(segment)
        XCTAssertEqual(decoded.text, "Hello world again")
        XCTAssertEqual(decoded.text(focusedOn: 1), "Hello")
        XCTAssertEqual(decoded.text(focusedOn: nil), "Hello world again")
        XCTAssertEqual(decoded.start, 0)
        XCTAssertEqual(decoded.end, 1.6)
    }

    func testNotePatchExactWireFormat() throws {
        let patch = NotePatch(baseRevision: 1, ops: [
            NoteOp(op: .appendBullet, section: "s1", id: "b4", text: "Photosynthesis makes oxygen.", sources: [12]),
        ])
        let data = try makeEncoder().encode(patch)
        let json = String(data: data, encoding: .utf8)
        XCTAssertEqual(
            json,
            "{\"baseRevision\":1,\"ops\":[{\"id\":\"b4\",\"op\":\"appendBullet\",\"section\":\"s1\",\"sources\":[12],\"text\":\"Photosynthesis makes oxygen.\"}]}"
        )

        // The exact flat shape shown in Notes.swift must decode to the same value.
        let wire = "{\"baseRevision\":1,\"ops\":[{\"op\":\"appendBullet\",\"section\":\"s1\",\"id\":\"b4\",\"text\":\"Photosynthesis makes oxygen.\",\"sources\":[12]}]}"
        let decoded = try makeDecoder().decode(NotePatch.self, from: Data(wire.utf8))
        XCTAssertEqual(decoded, patch)
    }

    func testNotePatchAllOpKindsRoundTrip() throws {
        let patch = NotePatch(baseRevision: 3, ops: [
            NoteOp(op: .setTitle, text: "Lecture 4"),
            NoteOp(op: .appendSection, id: "s2"),
            NoteOp(op: .appendBullet, section: "s2", id: "b1", text: "First", sources: [1, 2]),
            NoteOp(op: .replaceBullet, section: "s2", id: "b1", text: "First, revised", sources: [3]),
            NoteOp(op: .removeBullet, section: "s2", id: "b9"),
        ])
        _ = try roundTrip(patch)
    }

    func testLectureNotesRoundTrip() throws {
        let notes = LectureNotes(
            title: "Cells",
            revision: 2,
            sections: [NoteSection(id: "s1", title: "Intro", bullets: [
                NoteBullet(id: "b1", text: "Cells are the unit of life.", sources: [0]),
            ])],
            coveredThrough: 12
        )
        _ = try roundTrip(notes)
    }

    func testScenePlanRoundTrip() throws {
        let plan = ScenePlan(title: "Derivatives", scenes: [
            TeachingScene(
                id: "sc1",
                purpose: .keyTerms,
                heading: "Slope",
                narration: ["The derivative measures slope.", "Here is the definition."],
                sources: [4, 5],
                content: SceneContent(bullets: [
                    SceneItem(id: "e1", text: "Slope of a curve"),
                    SceneItem(id: "e2", text: "Limit of secants"),
                ]),
                reveals: [Reveal(element: "e1", sentence: 0), Reveal(element: "e2", sentence: 1)],
                altText: "Two bullets naming slope and secants."
            ),
            TeachingScene(
                id: "sc2",
                purpose: .example,
                heading: "A line",
                narration: ["A straight line has constant slope."],
                sources: [6],
                content: SceneContent(graph: SceneGraph(
                    xLabel: "x", yLabel: "y", xRange: [0, 4], yRange: [0, 8],
                    series: [SceneGraph.Series(id: "g1", label: "2x", kind: .linear, coefficients: [2, 0])]
                )),
                altText: "Graph of y equals 2x."
            ),
        ])
        let decoded = try roundTrip(plan)
        XCTAssertEqual(decoded.version, ScenePlan.currentVersion)
        XCTAssertEqual(decoded.scenes.count, 2)
        XCTAssertEqual(decoded.scenes[0].content.bullets?.count, 2)
        XCTAssertEqual(decoded.scenes[1].content.graph?.series.first?.kind, .linear)
    }

    func testSessionMetaRoundTrip() throws {
        let id = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC") ?? UUID()
        let meta = SessionMeta(
            id: id,
            title: "Biology 101",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            duration: 123.5,
            phase: .needsMedia,
            engine: .nemotron,
            speakers: [SessionSpeaker(slot: 0, name: "Lecturer", heardSeconds: 100)],
            focusedSlot: 0
        )
        _ = try roundTrip(meta)
    }

    func testProviderAndSyncSettingsRoundTrip() throws {
        _ = try roundTrip(ProviderSettings(
            preset: .custom,
            baseURL: URL(string: "https://example.com/v1") ?? URL(fileURLWithPath: "/tmp"),
            model: "some-model"
        ))
        _ = try roundTrip(SyncSettings(
            kind: .tailscale,
            serverURL: URL(string: "https://computer.tailnet.ts.net/webdav") ?? URL(fileURLWithPath: "/tmp"),
            username: "user",
            folderName: "Lectures",
            wifiOnly: true,
            includeVideos: false
        ))
    }

    func testVoiceProfileAndMediaResultRoundTrip() throws {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try roundTrip(VoiceProfile(
            id: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA") ?? UUID(),
            name: "Lecturer",
            embedding: [0.1, -0.2, 0.3],
            createdAt: created
        ))
        _ = try roundTrip(MediaResult(
            videoFileName: "video.mp4",
            videoDuration: 42.5,
            stills: [MediaResult.Still(id: "sc1", fileName: "sc1.png", altText: "First scene.")],
            droppedScenes: 1
        ))
        _ = try roundTrip(SpeechEngineID.nemotron)
        _ = try roundTrip(SessionPhase.recording)
    }
}
