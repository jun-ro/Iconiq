import XCTest
@testable import IconiqSync
import IconiqCore

final class IconiqSyncTests: XCTestCase {
    func testModuleNamespaceExists() {
        XCTAssertNotNil(IconiqSync.self)
    }

    func testFolderNameSlugifiesUnsafeTitles() {
        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let name = SyncExportBuilder.sessionFolderName(title: "../../etc/passwd: Lecture?", createdAt: Date(timeIntervalSince1970: 0), id: id)
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(".."))
        XCTAssertTrue(name.hasSuffix("-aaaaaaaa"), name)
        XCTAssertTrue(name.hasPrefix("1970-01-01-"), name)
    }

    func testHashMatchesKnownSHA256() {
        XCTAssertEqual(SyncFileHash.sha256Hex(data: Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testTranscriptGroupingBySpeakerRun() {
        let segments = [TranscriptSegment(id: 1, words: [
            TranscriptWord(text: "Hello", start: 61, end: 61.5, speaker: .slot(0)),
            TranscriptWord(text: "there.", start: 61.5, end: 62, speaker: .slot(0)),
            TranscriptWord(text: "Hi", start: 63, end: 63.5, speaker: .overlap),
        ])]
        let text = SyncExportBuilder.transcriptText(segments: segments,
                                                    speakers: [SessionSpeaker(slot: 0, name: "Ada")])
        XCTAssertEqual(text, "[01:01] Ada: Hello there.\n[01:03] Overlap: Hi\n")
    }
}
