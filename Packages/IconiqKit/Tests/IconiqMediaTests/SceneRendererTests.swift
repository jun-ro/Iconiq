import XCTest
@testable import IconiqCore
@testable import IconiqMedia

final class SceneRendererTests: XCTestCase {
    private func timing(for scene: TeachingScene, perSentence: TimeInterval = 1.2) -> SceneTiming {
        var starts: [TimeInterval] = []
        var t: TimeInterval = 0.4
        for _ in scene.narration { starts.append(t); t += perSentence }
        return SceneTiming(duration: t + 1.2, sentenceStarts: starts)
    }

    func testEveryKindRendersFinalStillAt1080p() throws {
        for scene in MediaTestData.plan.scenes {
            let timing = timing(for: scene)
            let still = try SceneRenderer.finalStill(scene: scene, timing: timing)
            XCTAssertEqual(still.width, 1920, scene.id)
            XCTAssertEqual(still.height, 1080, scene.id)
            XCTAssertGreaterThan(distinctColors(still), 8, "\(scene.id) frame looks blank")
        }
    }

    func testMidRevealFramesDifferAndAreDeterministic() throws {
        let scene = MediaTestData.plan.scenes[0] // bullets, reveals e1@0 e2@1
        let timing = timing(for: scene)
        let early = try SceneRenderer.render(scene: scene, timing: timing, time: timing.start(ofSentence: 0) + 0.1)
        let late = try SceneRenderer.render(scene: scene, timing: timing, time: timing.duration)
        let lateAgain = try SceneRenderer.render(scene: scene, timing: timing, time: timing.duration)
        XCTAssertNotEqual(distinctColors(early), distinctColors(late))
        // Pure function: same inputs, same pixels.
        XCTAssertEqual(distinctColors(late), distinctColors(lateAgain))
    }

    func testRecallAnswerHiddenBeforePause() throws {
        let scene = MediaTestData.plan.scenes[6] // check
        let timing = timing(for: scene)
        let duringQuestion = try SceneRenderer.render(scene: scene, timing: timing, time: timing.start(ofSentence: 0) + 0.2)
        let afterPause = try SceneRenderer.render(scene: scene, timing: timing, time: timing.duration)
        XCTAssertLessThan(distinctColors(duringQuestion), distinctColors(afterPause))
    }

    func testLongTextIsRejectedRatherThanOverflowing() {
        var scene = MediaTestData.plan.scenes[0]
        scene.content = SceneContent(bullets: [
            SceneItem(id: "e1", text: String(repeating: "a very long photosynthesis sentence that keeps going and going ", count: 12)),
        ])
        XCTAssertThrowsError(try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene))) { error in
            XCTAssertEqual(error as? SceneRendererError, .textOverflow(element: "e1"))
        }
    }

    func testLongTableCellRejected() {
        var scene = MediaTestData.plan.scenes[5]
        scene.content = SceneContent(comparison: SceneTable(
            columns: ["Stage", "Input", "Output"],
            rows: [SceneTable.Row(id: "r1", cells: ["Light", String(repeating: "word ", count: 40), "6 oxygen"])]))
        XCTAssertThrowsError(try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene)))
    }

    func testShortAndLongContentBothFit() throws {
        // Shortest possible bullets and a full six-bullet scene with near-limit text.
        for count in [1, 6] {
            var scene = MediaTestData.plan.scenes[0]
            let text = count == 1 ? "Short" : "Chlorophyll catches sunlight inside the chloroplast today"
            scene.content = SceneContent(bullets: (1...count).map { SceneItem(id: "e\($0)", text: text) })
            XCTAssertNoThrow(try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene)), "\(count) bullets")
        }
    }

    func testGraphClipsSteepExponential() throws {
        var scene = MediaTestData.plan.scenes[2]
        scene.content = SceneContent(graph: SceneGraph(xLabel: "Light", yLabel: "Rate", xRange: [0, 10], yRange: [0, 5],
                                                       series: [SceneGraph.Series(id: "g1", label: "Steep", kind: .exponential, coefficients: [1, 2])]))
        scene.sources = [5]
        let still = try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene))
        XCTAssertEqual(still.width, 1920)
        XCTAssertGreaterThan(distinctColors(still), 8)
    }

    func testEquationTileIsDrawnCentered() async throws {
        let tile = try await FakeEquationRenderer().render(latex: "6CO_2 + 6H_2O")
        let scene = MediaTestData.plan.scenes[1]
        let still = try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene), equationTiles: ["e1": tile])
        XCTAssertEqual(still.width, 1920)
        XCTAssertGreaterThan(distinctColors(still), 8)
    }

    func testKaTeXRendererTypesetsOneEquation() async throws {
        let renderer = KaTeXEquationRenderer(timeout: 8)
        let image: CGImage
        do {
            image = try await renderer.render(latex: "\\frac{1}{2}x^2 + 1")
        } catch EquationRendererError.timedOut {
            // A WKWebView needs a UIApplication/window server; logic-test hosts may not provide
            // one. The renderer must time out cleanly there instead of hanging (asserted by the
            // invalid-LaTeX test), and the real path is verified in the app host.
            throw XCTSkip("WKWebView unavailable in this test host")
        }
        XCTAssertGreaterThan(image.width, 10)
        XCTAssertGreaterThan(image.height, 10)
        XCTAssertGreaterThan(distinctColors(image), 2)
    }

    func testKaTeXRejectsInvalidLaTeX() async {
        let renderer = KaTeXEquationRenderer(timeout: 8)
        do {
            _ = try await renderer.render(latex: "\\frac{1}")
            XCTFail("invalid LaTeX should throw")
        } catch let error as EquationRendererError {
            switch error {
            case .kaTeX, .timedOut: break
            default: XCTFail("unexpected equation error \(error)")
            }
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}
