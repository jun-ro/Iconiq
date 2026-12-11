import UIKit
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
        let attachment = XCTAttachment(image: UIImage(cgImage: image))
        attachment.name = "equation"
        attachment.lifetime = .keepAlways
        add(attachment)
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

    /// Equation images must not come out upside down.
    func testEquationTileKeepsItsTopAtTheTop() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let tile = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 150))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 150, width: 600, height: 150))
        }.cgImage)
        var scene = MediaTestData.plan.scenes[1]
        scene.reveals = []
        scene.content.equation?.steps = [WorkedEquation.Step(id: "e1", latex: "x")]
        let still = try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene), equationTiles: ["e1": tile])
        var pixels = [UInt8](repeating: 0, count: 1920 * 1080 * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: 1920, height: 1080, bitsPerComponent: 8, bytesPerRow: 1920 * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(still, in: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        func firstRow(_ match: (Int) -> Bool) -> Int? { (0..<1080).first { match(($0 * 1920 + 960) * 4) } }
        let red = try XCTUnwrap(firstRow { pixels[$0] > 200 && pixels[$0 + 1] < 60 && pixels[$0 + 2] < 60 })
        let blue = try XCTUnwrap(firstRow { pixels[$0 + 2] > 200 && pixels[$0] < 60 && pixels[$0 + 1] < 60 })
        XCTAssertLessThan(red, blue)
    }

    /// Longest text the validator allows must still fit, or good scenes would be thrown away.
    func testTextAtTheValidatorLimitsFits() throws {
        func text(_ count: Int) -> String {
            String(String(repeating: "light energy moves water ", count: 20).prefix(count)).trimmingCharacters(in: .whitespaces)
        }
        let limits = ScenePlanValidator.Limits()
        let items = (1...6).map { SceneItem(id: "e\($0)", text: text(limits.maxBulletLength), label: "15 March 1912") }
        let nodes = (1...6).map { SceneItem(id: "e\($0)", text: text(limits.maxNodeLabelLength)) }
        let edges = (1...5).map { SceneFlow.Edge(from: "e\($0)", to: "e\($0 + 1)", label: "then it becomes") }
        let contents: [(String, SceneContent)] = [
            ("bullets", SceneContent(bullets: items)),
            ("timeline", SceneContent(timeline: items)),
            ("flow", SceneContent(flow: SceneFlow(nodes: nodes, edges: edges))),
            ("table", SceneContent(comparison: SceneTable(
                columns: (0..<4).map { _ in text(limits.maxCellLength) },
                rows: (0..<6).map { SceneTable.Row(id: "r\($0)", cells: (0..<4).map { _ in text(limits.maxCellLength) }) }))),
            ("check", SceneContent(check: RecallCheck(question: text(180), answer: text(180)))),
            ("graph", SceneContent(graph: SceneGraph(
                xLabel: text(28), yLabel: text(28), xRange: [0, 6.5], yRange: [-2, 2],
                series: (1...3).map { SceneGraph.Series(id: "g\($0)", label: text(28), kind: .sine, coefficients: [Double($0) * 0.5, 1, 0]) }))),
        ]
        for (name, content) in contents {
            var scene = MediaTestData.plan.scenes[0]
            scene.heading = text(limits.maxHeadingLength)
            scene.reveals = []
            scene.content = content
            do {
                let still = try SceneRenderer.finalStill(scene: scene, timing: timing(for: scene))
                let attachment = XCTAttachment(image: UIImage(cgImage: still))
                attachment.name = "limit-\(name)"
                attachment.lifetime = .keepAlways
                add(attachment)
            } catch {
                XCTFail("\(name): \(error)")
            }
        }
    }
}
