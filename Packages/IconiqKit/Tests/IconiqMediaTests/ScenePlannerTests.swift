import XCTest
@testable import IconiqCore
@testable import IconiqMedia

final class ScenePlannerTests: XCTestCase {
    func testValidPlanAcceptedInOneCall() async throws {
        let llm = FakeLLM(replies: [MediaTestData.planJSON])
        let planner = ScenePlanner(llm: llm)
        let result = try await planner.plan(session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
        XCTAssertEqual(result.plan.scenes.count, 7)
        XCTAssertEqual(result.droppedScenes, 0)
        XCTAssertEqual(llm.callCount, 1)
        XCTAssertTrue(result.validation.isValid, result.validation.repairPrompt())
    }

    func testRepairLoopFixesInvalidPlan() async throws {
        var badScenes = MediaTestData.plan.scenes
        badScenes[0].heading = "999 impossible heading"
        let badJSON = String(data: try JSONEncoder().encode(ScenePlan(title: "Bad", scenes: badScenes)), encoding: .utf8)!
        let llm = FakeLLM(replies: [badJSON, MediaTestData.planJSON])
        let planner = ScenePlanner(llm: llm)
        let result = try await planner.plan(session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
        XCTAssertEqual(llm.callCount, 2)
        XCTAssertEqual(result.plan.scenes.count, 7)
        XCTAssertTrue(llm.requests[1].user.contains("999"), "repair prompt should carry the validator error")
    }

    func testPersistentlyBadSceneIsDroppedAfterTwoRepairs() async throws {
        var scenes = MediaTestData.plan.scenes
        scenes[2].heading = "777 bad graph heading" // one bad scene among seven valid ones
        let badJSON = String(data: try JSONEncoder().encode(ScenePlan(title: "Mixed", scenes: scenes)), encoding: .utf8)!
        let llm = FakeLLM(replies: [badJSON])
        let planner = ScenePlanner(llm: llm, maxRepairs: 2)
        let result = try await planner.plan(session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
        XCTAssertEqual(llm.callCount, 3) // initial + 2 repairs
        XCTAssertEqual(result.droppedScenes, 1)
        XCTAssertEqual(result.plan.scenes.count, 6)
        XCTAssertFalse(result.plan.scenes.map(\.id).contains("s3"))
    }

    func testTranscriptExcerptPrefersCitedSegments() {
        let excerpt = ScenePlanner.excerpt(notes: MediaTestData.notes, segments: MediaTestData.segments, maxCharacters: 200)
        XCTAssertTrue(excerpt.contains("[seg 2]"))
        XCTAssertTrue(excerpt.contains("[seg 7]"))
        XCTAssertLessThan(excerpt.count, 260)
    }

    func testCannedPlanIsValidAfterJSONRoundTrip() throws {
        let decoded = try ScenePlanner.decode(MediaTestData.planJSON)
        let report = ScenePlanValidator.validate(decoded, segments: MediaTestData.segments)
        XCTAssertTrue(report.isValid, report.repairPrompt())
        XCTAssertEqual(report.validSceneIDs.count, 7)
    }

    func testUndecodableReplyThrows() async {
        let planner = ScenePlanner(llm: FakeLLM(replies: ["not json at all"]))
        do {
            _ = try await planner.plan(session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
            XCTFail("should throw")
        } catch {
            guard case ScenePlannerError.undecodable = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testUnreadableReplyGetsASecondChance() async throws {
        let llm = FakeLLM(replies: ["Sure, here is your plan!", MediaTestData.planJSON])
        let result = try await ScenePlanner(llm: llm).plan(
            session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
        XCTAssertEqual(llm.callCount, 2)
        XCTAssertEqual(result.plan.scenes.count, 7)
    }

    func testModelIsToldTheShapeOfThePlan() async throws {
        let llm = FakeLLM(replies: [MediaTestData.planJSON])
        _ = try await ScenePlanner(llm: llm).plan(
            session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
        let system = try XCTUnwrap(llm.requests.first?.system)
        for field in ["narration", "sources", "reveals", "altText", "comparison", "coefficients"] {
            XCTAssertTrue(system.contains(field), field)
        }
    }

    func testRepeatedSceneIDKeepsOnlyOneScene() async throws {
        var scenes = MediaTestData.plan.scenes
        scenes.append(scenes[0])
        let json = String(decoding: try JSONEncoder().encode(ScenePlan(title: "Twice", scenes: scenes)), as: UTF8.self)
        let result = try await ScenePlanner(llm: FakeLLM(replies: [json])).plan(
            session: UUID(), notes: MediaTestData.notes, segments: MediaTestData.segments)
        XCTAssertEqual(result.plan.scenes.map(\.id), MediaTestData.plan.scenes.map(\.id))
        XCTAssertEqual(result.droppedScenes, 1)
    }
}
