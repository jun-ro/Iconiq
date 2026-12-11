import XCTest
@testable import IconiqCore

final class ScenePlanValidatorTests: XCTestCase {
    private func segment(_ id: Int, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, words: text.split(separator: " ").map {
            TranscriptWord(text: String($0), start: 0, end: 1)
        })
    }

    private var segments: [TranscriptSegment] {
        [
            segment(1, "Photosynthesis uses sunlight and water. Chlorophyll is in chloroplasts. Oxygen is released with 6 water molecules and 6 carbon dioxide."),
            segment(2, "The equation is 6 CO2 plus 6 H2O gives glucose C6H12O6 plus 6 O2 energy 2870 kilojoules."),
            segment(3, "Light reaction splits 12 water and makes oxygen ATP NADPH. Calvin cycle fixes 3 carbon into glucose."),
        ]
    }

    private func bulletsScene(id: String = "s1", sources: [Int] = [1]) -> TeachingScene {
        TeachingScene(
            id: id, purpose: .keyTerms, heading: "Key terms",
            narration: ["Three things matter here.", "Chlorophyll catches sunlight."],
            sources: sources,
            content: SceneContent(bullets: [
                SceneItem(id: "e1", text: "Chlorophyll catches sunlight"),
                SceneItem(id: "e2", text: "Water is split for oxygen"),
            ]),
            reveals: [Reveal(element: "e1", sentence: 0), Reveal(element: "e2", sentence: 1)],
            altText: "Two key terms about chlorophyll and water."
        )
    }

    private func validPlan() -> ScenePlan {
        ScenePlan(title: "Photosynthesis", scenes: [
            bulletsScene(),
            TeachingScene(id: "s2", purpose: .claim, heading: "Inputs",
                narration: ["Six water and six carbon dioxide go in."],
                sources: [1, 2],
                content: SceneContent(flow: SceneFlow(
                    nodes: [SceneItem(id: "n1", text: "Sunlight"), SceneItem(id: "n2", text: "6 water + 6 CO2")],
                    edges: [SceneFlow.Edge(from: "n1", to: "n2")])),
                reveals: [Reveal(element: "n1", sentence: 0)],
                altText: "Sunlight plus 6 water and 6 carbon dioxide."),
            TeachingScene(id: "s3", purpose: .example, heading: "Worked equation",
                narration: ["The balanced equation uses 6 and 6."],
                sources: [2],
                content: SceneContent(equation: WorkedEquation(
                    problem: "Balance with 6 CO2 and 6 H2O.",
                    steps: [WorkedEquation.Step(id: "e1", latex: "6CO_2 + 6H_2O \\rightarrow C_6H_{12}O_6 + 6O_2")],
                    answer: "Glucose plus 6 O2.")),
                reveals: [Reveal(element: "e1", sentence: 0)],
                altText: "Balanced photosynthesis equation."),
            TeachingScene(id: "s4", purpose: .check, heading: "Recall",
                narration: ["How many waters are split?"],
                sources: [3],
                content: SceneContent(check: RecallCheck(question: "How many waters are split?", answer: "12 water molecules.")),
                altText: "Recall question about splitting 12 water."),
        ])
    }

    func testValidPlanPasses() {
        let report = ScenePlanValidator.validate(validPlan(), segments: segments)
        XCTAssertTrue(report.isValid, report.repairPrompt())
        XCTAssertEqual(report.validSceneIDs, ["s1", "s2", "s3", "s4"])
    }

    func testVersionAndSceneCount() {
        var plan = validPlan(); plan.version = 99
        let report = ScenePlanValidator.validate(plan, segments: segments)
        XCTAssertFalse(report.isValid)
        XCTAssertTrue(report.planIssues.contains { $0.field == "version" })
    }

    func testDuplicateSceneIDsAndTwoKinds() {
        var plan = validPlan()
        plan.scenes[1] = bulletsScene(id: "s1")
        plan.scenes[1] = TeachingScene(id: "s1", purpose: .claim, heading: "Both",
            narration: ["Text."], sources: [1],
            content: SceneContent(bullets: [SceneItem(id: "e1", text: "One")],
                                  timeline: [SceneItem(id: "e1", text: "Two")]),
            altText: "Alt.")
        let report = ScenePlanValidator.validate(plan, segments: segments)
        XCTAssertTrue(report.hasErrors(for: "s1"))
        XCTAssertTrue(report.issues(for: "s1").contains { $0.field == "content" && $0.message.contains("exactly one") })
    }

    func testUnknownSourceRevealAndSentence() {
        var plan = validPlan()
        plan.scenes[0] = TeachingScene(id: "s1", purpose: .keyTerms, heading: "Terms",
            narration: ["One sentence."], sources: [999],
            content: SceneContent(bullets: [SceneItem(id: "e1", text: "Chlorophyll")]),
            reveals: [Reveal(element: "nope", sentence: 7)],
            altText: "Alt.")
        let issues = ScenePlanValidator.validate(plan, segments: segments).issues(for: "s1")
        XCTAssertTrue(issues.contains { $0.message.contains("999") })
        XCTAssertTrue(issues.contains { $0.message.contains("nope") })
        XCTAssertTrue(issues.contains { $0.message.contains("sentence 7") })
    }

    func testUngroundedNumberIsErrorAndDerivedWorkedNumberIsReview() {
        var plan = validPlan()
        var bad = plan.scenes[0]
        bad.heading = "42 facts"
        plan.scenes[0] = bad
        var report = ScenePlanValidator.validate(plan, segments: segments)
        XCTAssertTrue(report.issues(for: "s1").contains { $0.field == "heading" && $0.isError })

        // 6 + 6 = 12 is derived from segment 1 (which cites 6 but not 12);
        // in a worked step it is allowed but flagged for review.
        plan = validPlan()
        var eq = plan.scenes[2]
        eq.sources = [1]
        eq.content = SceneContent(equation: WorkedEquation(
            problem: "Balance the equation.",
            steps: [WorkedEquation.Step(id: "e1", latex: "6 + 6 = 12")],
            answer: "Glucose."))
        plan.scenes[2] = eq
        report = ScenePlanValidator.validate(plan, segments: segments)
        let eqIssues = report.issues(for: "s3")
        XCTAssertFalse(eqIssues.contains { $0.isError }, "\(eqIssues)")
        XCTAssertTrue(eqIssues.contains { $0.severity == .needsReview })
    }

    func testGraphRangesCoefficientsAndFinite() {
        var plan = validPlan()
        plan.scenes[1] = TeachingScene(id: "s2", purpose: .claim, heading: "Growth",
            narration: ["Growth depends on light."], sources: [3],
            content: SceneContent(graph: SceneGraph(xLabel: "Light", yLabel: "Rate",
                xRange: [5, -5], yRange: [0, .infinity],
                series: [.init(id: "g1", label: "Rate", kind: .exponential, coefficients: [1, 900])])),
            altText: "Growth graph.")
        let issues = ScenePlanValidator.validate(plan, segments: segments).issues(for: "s2")
        XCTAssertTrue(issues.contains { $0.message.contains("reversed") })
        XCTAssertTrue(issues.contains { $0.message.contains("non-finite") })
    }

    func testFlowEdgesAndTableWidths() {
        var plan = validPlan()
        plan.scenes[1] = TeachingScene(id: "s2", purpose: .claim, heading: "Flow",
            narration: ["Flow."], sources: [1],
            content: SceneContent(flow: SceneFlow(
                nodes: [SceneItem(id: "n1", text: "A"), SceneItem(id: "n2", text: "B")],
                edges: [SceneFlow.Edge(from: "n1", to: "ghost")])),
            altText: "Flow.")
        plan.scenes[2] = TeachingScene(id: "s3", purpose: .example, heading: "Table",
            narration: ["Table."], sources: [2],
            content: SceneContent(comparison: SceneTable(
                columns: ["A", "B"],
                rows: [SceneTable.Row(id: "r1", cells: ["1", "2", "3"])])),
            altText: "Table.")
        let report = ScenePlanValidator.validate(plan, segments: segments)
        XCTAssertTrue(report.issues(for: "s2").contains { $0.message.contains("ghost") })
        XCTAssertTrue(report.issues(for: "s3").contains { $0.message.contains("3 cells") })
    }

    func testLongBulletRejected() {
        var plan = validPlan()
        let long = String(repeating: "word ", count: 30)
        plan.scenes[0] = TeachingScene(id: "s1", purpose: .keyTerms, heading: "Terms",
            narration: ["One."], sources: [1],
            content: SceneContent(bullets: [SceneItem(id: "e1", text: long)]),
            altText: "Alt.")
        let issues = ScenePlanValidator.validate(plan, segments: segments).issues(for: "s1")
        XCTAssertTrue(issues.contains { $0.field == "bullets" && $0.isError })
    }

    func testNumberExtraction() {
        XCTAssertEqual(ScenePlanValidator.numbers(in: "0.99 and -2.5 and 12"), [0.99, -2.5, 12])
    }
}
