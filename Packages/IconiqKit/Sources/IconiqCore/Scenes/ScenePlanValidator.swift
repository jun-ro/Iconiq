import Foundation

/// One problem found by `ScenePlanValidator`. `needsReview` issues do not block a scene; they are
/// numbers the validator could only derive, so a person (or the next model pass) should look at them.
public struct SceneValidationIssue: Codable, Hashable, Sendable {
    public enum Severity: String, Codable, Sendable {
        case error
        case needsReview
    }

    public var sceneID: String?
    public var field: String
    public var message: String
    public var severity: Severity

    public init(sceneID: String? = nil, field: String, message: String, severity: Severity = .error) {
        self.sceneID = sceneID
        self.field = field
        self.message = message
        self.severity = severity
    }

    public var isError: Bool { severity == .error }
}

/// Result of validating a whole plan. Errors are grouped so they can be sent back to the model.
public struct ScenePlanValidation: Hashable, Sendable {
    public var planIssues: [SceneValidationIssue]
    public var sceneIssues: [String: [SceneValidationIssue]]
    /// Scenes with no error issues, in plan order.
    public var validSceneIDs: [String]

    public init(planIssues: [SceneValidationIssue], sceneIssues: [String: [SceneValidationIssue]], validSceneIDs: [String]) {
        self.planIssues = planIssues
        self.sceneIssues = sceneIssues
        self.validSceneIDs = validSceneIDs
    }

    public var isValid: Bool { planIssues.allSatisfy { !$0.isError } && sceneIssues.values.allSatisfy { $0.allSatisfy { !$0.isError } } }

    public func issues(for sceneID: String) -> [SceneValidationIssue] { sceneIssues[sceneID] ?? [] }
    public func hasErrors(for sceneID: String) -> Bool { issues(for: sceneID).contains { $0.isError } }

    /// Plain text the planner can hand back to the model for a repair round.
    public func repairPrompt() -> String {
        var lines: [String] = []
        for issue in planIssues where issue.isError {
            lines.append("- plan: \(issue.message)")
        }
        for sceneID in sceneIssues.keys.sorted() {
            for issue in sceneIssues[sceneID] ?? [] where issue.isError {
                lines.append("- scene \(sceneID) (\(issue.field)): \(issue.message)")
            }
        }
        return lines.isEmpty ? "No errors." : lines.joined(separator: "\n")
    }
}

/// Pure, deterministic checks on a `ScenePlan` against the transcript segments it cites.
/// No I/O, no model calls: the same plan and segments always give the same report.
public enum ScenePlanValidator {
    public struct Limits: Hashable, Sendable {
        public var minScenes: Int
        public var maxScenes: Int
        public var maxHeadingLength: Int
        public var maxNarrationSentences: Int
        public var maxSentenceLength: Int
        public var maxBulletLength: Int
        public var maxBullets: Int
        public var maxCellLength: Int
        public var maxNodeLabelLength: Int
        public var maxTimelineLabelLength: Int
        public var maxGraphLabelLength: Int
        public var maxLatexLength: Int
        public var maxProblemLength: Int
        public var maxAnswerLength: Int
        public var maxQuestionLength: Int
        public var maxAltTextLength: Int

        public init(
            minScenes: Int = 4, maxScenes: Int = 10, maxHeadingLength: Int = 64,
            maxNarrationSentences: Int = 6, maxSentenceLength: Int = 320, maxBulletLength: Int = 92,
            maxBullets: Int = 6, maxCellLength: Int = 30, maxNodeLabelLength: Int = 44,
            maxTimelineLabelLength: Int = 18, maxGraphLabelLength: Int = 28, maxLatexLength: Int = 140,
            maxProblemLength: Int = 180, maxAnswerLength: Int = 180, maxQuestionLength: Int = 180,
            maxAltTextLength: Int = 320
        ) {
            self.minScenes = minScenes; self.maxScenes = maxScenes
            self.maxHeadingLength = maxHeadingLength
            self.maxNarrationSentences = maxNarrationSentences
            self.maxSentenceLength = maxSentenceLength
            self.maxBulletLength = maxBulletLength; self.maxBullets = maxBullets
            self.maxCellLength = maxCellLength; self.maxNodeLabelLength = maxNodeLabelLength
            self.maxTimelineLabelLength = maxTimelineLabelLength
            self.maxGraphLabelLength = maxGraphLabelLength
            self.maxLatexLength = maxLatexLength; self.maxProblemLength = maxProblemLength
            self.maxAnswerLength = maxAnswerLength; self.maxQuestionLength = maxQuestionLength
            self.maxAltTextLength = maxAltTextLength
        }
    }

    public static func validate(
        _ plan: ScenePlan,
        segments: [TranscriptSegment],
        limits: Limits = Limits()
    ) -> ScenePlanValidation {
        var planIssues: [SceneValidationIssue] = []
        var sceneIssues: [String: [SceneValidationIssue]] = [:]

        if plan.version != ScenePlan.currentVersion {
            planIssues.append(.init(field: "version", message: "unsupported schema version \(plan.version); expected \(ScenePlan.currentVersion)"))
        }
        let trimmedTitle = plan.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty || trimmedTitle.count > 90 {
            planIssues.append(.init(field: "title", message: "title must be 1...90 characters"))
        }
        if plan.scenes.count < limits.minScenes || plan.scenes.count > limits.maxScenes {
            planIssues.append(.init(field: "scenes", message: "plan must have \(limits.minScenes)...\(limits.maxScenes) scenes, got \(plan.scenes.count)"))
        }

        let segmentByID = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        var seenSceneIDs = Set<String>()
        var validIDs: [String] = []

        for scene in plan.scenes {
            var issues: [SceneValidationIssue] = []
            func err(_ field: String, _ message: String, review: Bool = false) {
                issues.append(.init(sceneID: scene.id, field: field, message: message, severity: review ? .needsReview : .error))
            }

            if scene.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                err("id", "scene id is empty")
            }
            if !seenSceneIDs.insert(scene.id).inserted {
                err("id", "duplicate scene id '\(scene.id)'")
            }
            if scene.heading.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                err("heading", "heading is empty")
            } else if scene.heading.count > limits.maxHeadingLength {
                err("heading", "heading is \(scene.heading.count) characters; limit is \(limits.maxHeadingLength)")
            }
            if scene.altText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                err("altText", "altText is empty; stills need text alternatives")
            } else if scene.altText.count > limits.maxAltTextLength {
                err("altText", "altText is \(scene.altText.count) characters; limit is \(limits.maxAltTextLength)")
            }
            if scene.narration.isEmpty {
                err("narration", "narration is empty")
            }
            if scene.narration.count > limits.maxNarrationSentences {
                err("narration", "narration has \(scene.narration.count) sentences; limit is \(limits.maxNarrationSentences)")
            }
            for (i, sentence) in scene.narration.enumerated() {
                let t = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { err("narration", "sentence \(i) is empty") }
                if sentence.count > limits.maxSentenceLength {
                    err("narration", "sentence \(i) is \(sentence.count) characters; limit is \(limits.maxSentenceLength)")
                }
            }
            if scene.sources.isEmpty {
                err("sources", "scene cites no transcript segments")
            }
            if Set(scene.sources).count != scene.sources.count {
                err("sources", "duplicate source segment ids")
            }
            for source in scene.sources where segmentByID[source] == nil {
                err("sources", "cites transcript segment \(source), which does not exist")
            }

            // Exactly one content kind.
            let kinds = contentKindCount(scene.content)
            if kinds != 1 {
                err("content", "exactly one content kind must be set; got \(kinds)")
            }

            let elementIDs = elementIDs(of: scene)
            validateContent(scene, limits: limits, err: { f, m in err(f, m) })

            // Reveals must name real elements and real sentences.
            var revealed = Set<String>()
            for reveal in scene.reveals {
                if !elementIDs.contains(reveal.element) {
                    err("reveals", "reveal targets unknown element '\(reveal.element)'")
                }
                if reveal.sentence < 0 || reveal.sentence >= scene.narration.count {
                    err("reveals", "reveal for '\(reveal.element)' points at sentence \(reveal.sentence), outside 0..<\(scene.narration.count)")
                }
                if !revealed.insert(reveal.element).inserted {
                    err("reveals", "element '\(reveal.element)' is revealed twice")
                }
            }

            // Numbers in text must be grounded in the cited segments. Derived results are
            // allowed only inside worked-equation steps/answer, and are marked for review.
            let citedNumbers = scene.sources.flatMap { segmentByID[$0].map { numbers(in: $0.text) } ?? [] }
            validateNumbers(scene: scene, cited: citedNumbers, err: { f, m in err(f, m) }, reviewErr: { f, m in err(f, m, review: true) })

            sceneIssues[scene.id] = issues
            if !issues.contains(where: \.isError) && seenSceneIDs.contains(scene.id) {
                // Duplicate-id scenes were flagged above, so only the first copy lands here.
                validIDs.append(scene.id)
            }
        }

        return ScenePlanValidation(planIssues: planIssues, sceneIssues: sceneIssues, validSceneIDs: validIDs)
    }

    // MARK: - Content checks

    private static func contentKindCount(_ c: SceneContent) -> Int {
        [c.bullets != nil, c.equation != nil, c.graph != nil, c.flow != nil,
         c.timeline != nil, c.comparison != nil, c.check != nil].filter { $0 }.count
    }

    /// Element ids a reveal may point at, for this scene's kind.
    public static func elementIDs(of scene: TeachingScene) -> Set<String> {
        let c = scene.content
        if let bullets = c.bullets { return Set(bullets.map(\.id)) }
        if let eq = c.equation { return Set(eq.steps.map(\.id) + ["answer"]) }
        if let graph = c.graph { return Set(graph.series.map(\.id)) }
        if let flow = c.flow { return Set(flow.nodes.map(\.id)) }
        if let timeline = c.timeline { return Set(timeline.map(\.id)) }
        if let table = c.comparison { return Set(table.rows.map(\.id)) }
        if c.check != nil { return ["question", "answer"] }
        return []
    }

    private static func checkUniqueIDs(_ ids: [String], field: String, err: (String, String) -> Void) {
        if Set(ids).count != ids.count { err(field, "duplicate element ids") }
        if ids.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            err(field, "element id is empty")
        }
    }

    private static func validateContent(
        _ scene: TeachingScene, limits: Limits,
        err: (String, String) -> Void
    ) {
        let c = scene.content

        if let bullets = c.bullets {
            if bullets.isEmpty || bullets.count > limits.maxBullets {
                err("bullets", "bullets must have 1...\(limits.maxBullets) items, got \(bullets.count)")
            }
            checkUniqueIDs(bullets.map(\.id), field: "bullets") { f, m in err(f, m) }
            for item in bullets {
                if item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("bullets", "bullet '\(item.id)' is empty") }
                if item.text.count > limits.maxBulletLength {
                    err("bullets", "bullet '\(item.id)' is \(item.text.count) characters; limit is \(limits.maxBulletLength) (it must fit its card)")
                }
            }
        }

        if let eq = c.equation {
            if eq.steps.isEmpty || eq.steps.count > 5 {
                err("equation", "worked equation must have 1...5 steps, got \(eq.steps.count)")
            }
            checkUniqueIDs(eq.steps.map(\.id), field: "equation") { f, m in err(f, m) }
            if eq.problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("equation", "problem is empty") }
            if eq.problem.count > limits.maxProblemLength {
                err("equation", "problem is \(eq.problem.count) characters; limit is \(limits.maxProblemLength)")
            }
            if eq.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("equation", "answer is empty") }
            if eq.answer.count > limits.maxAnswerLength {
                err("equation", "answer is \(eq.answer.count) characters; limit is \(limits.maxAnswerLength)")
            }
            for step in eq.steps {
                if step.latex.count > limits.maxLatexLength {
                    err("equation", "step '\(step.id)' LaTeX is \(step.latex.count) characters; limit is \(limits.maxLatexLength)")
                }
                validateLatex(step.latex, stepID: step.id, err: { f, m in err(f, m) })
            }
        }

        if let graph = c.graph {
            validateGraph(graph, limits: limits, err: { f, m in err(f, m) })
        }

        if let flow = c.flow {
            checkUniqueIDs(flow.nodes.map(\.id), field: "flow") { f, m in err(f, m) }
            if flow.nodes.count < 2 || flow.nodes.count > 6 {
                err("flow", "flow must have 2...6 nodes, got \(flow.nodes.count)")
            }
            for node in flow.nodes {
                if node.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("flow", "node '\(node.id)' label is empty") }
                if node.text.count > limits.maxNodeLabelLength {
                    err("flow", "node '\(node.id)' is \(node.text.count) characters; limit is \(limits.maxNodeLabelLength)")
                }
            }
            let nodeIDs = Set(flow.nodes.map(\.id))
            var seenEdges = Set<String>()
            for edge in flow.edges {
                if !nodeIDs.contains(edge.from) { err("flow", "edge from unknown node '\(edge.from)'") }
                if !nodeIDs.contains(edge.to) { err("flow", "edge to unknown node '\(edge.to)'") }
                if edge.from == edge.to { err("flow", "edge '\(edge.from)' points at itself") }
                let key = edge.from + "->" + edge.to
                if !seenEdges.insert(key).inserted { err("flow", "duplicate edge \(key)") }
                if let label = edge.label, label.count > limits.maxNodeLabelLength {
                    err("flow", "edge label '\(label)' is too long for its slot")
                }
            }
        }

        if let timeline = c.timeline {
            if timeline.isEmpty || timeline.count > 6 {
                err("timeline", "timeline must have 1...6 events, got \(timeline.count)")
            }
            checkUniqueIDs(timeline.map(\.id), field: "timeline") { f, m in err(f, m) }
            for item in timeline {
                if item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("timeline", "event '\(item.id)' text is empty") }
                if item.text.count > limits.maxBulletLength {
                    err("timeline", "event '\(item.id)' is \(item.text.count) characters; limit is \(limits.maxBulletLength)")
                }
                if let label = item.label, label.count > limits.maxTimelineLabelLength {
                    err("timeline", "event '\(item.id)' label is \(label.count) characters; limit is \(limits.maxTimelineLabelLength)")
                }
            }
        }

        if let table = c.comparison {
            if table.columns.count < 2 || table.columns.count > 4 {
                err("comparison", "table must have 2...4 columns, got \(table.columns.count)")
            }
            if table.rows.isEmpty || table.rows.count > 6 {
                err("comparison", "table must have 1...6 rows, got \(table.rows.count)")
            }
            checkUniqueIDs(table.rows.map(\.id), field: "comparison") { f, m in err(f, m) }
            for (i, column) in table.columns.enumerated() {
                if column.count > limits.maxCellLength {
                    err("comparison", "column \(i) header is \(column.count) characters; limit is \(limits.maxCellLength)")
                }
            }
            for row in table.rows {
                if row.cells.count != table.columns.count {
                    err("comparison", "row '\(row.id)' has \(row.cells.count) cells but the table has \(table.columns.count) columns")
                }
                for (i, cell) in row.cells.enumerated() where cell.count > limits.maxCellLength {
                    err("comparison", "row '\(row.id)' cell \(i) is \(cell.count) characters; limit is \(limits.maxCellLength) (it must fit its column)")
                }
            }
        }

        if let check = c.check {
            if check.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("check", "question is empty") }
            if check.question.count > limits.maxQuestionLength {
                err("check", "question is \(check.question.count) characters; limit is \(limits.maxQuestionLength)")
            }
            if check.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { err("check", "answer is empty") }
            if check.answer.count > limits.maxAnswerLength {
                err("check", "answer is \(check.answer.count) characters; limit is \(limits.maxAnswerLength)")
            }
            if scene.purpose != .check {
                err("check", "recall-check content needs purpose .check")
            }
        }
    }

    private static func validateGraph(_ graph: SceneGraph, limits: Limits, err: (String, String) -> Void) {
        func finiteRange(_ range: [Double], name: String) -> Bool {
            guard range.count == 2 else { err("graph", "\(name) range must be [min, max]"); return false }
            guard range.allSatisfy({ $0.isFinite }) else { err("graph", "\(name) range contains a non-finite value"); return false }
            guard range[0] < range[1] else { err("graph", "\(name) range \(range) is empty or reversed"); return false }
            return true
        }
        let xOK = finiteRange(graph.xRange, name: "x")
        _ = finiteRange(graph.yRange, name: "y")
        if graph.xLabel.count > limits.maxGraphLabelLength { err("graph", "x label too long") }
        if graph.yLabel.count > limits.maxGraphLabelLength { err("graph", "y label too long") }
        if graph.series.isEmpty || graph.series.count > 3 {
            err("graph", "graph must have 1...3 series, got \(graph.series.count)")
        }
        checkUniqueIDs(graph.series.map(\.id), field: "graph") { f, m in err(f, m) }

        for series in graph.series {
            if series.label.count > limits.maxGraphLabelLength {
                err("graph", "series '\(series.id)' label is \(series.label.count) characters; limit is \(limits.maxGraphLabelLength)")
            }
            switch series.kind {
            case .linear:
                guard let coeffs = series.coefficients, coeffs.count == 2, coeffs.allSatisfy({ $0.isFinite }) else {
                    err("graph", "linear series '\(series.id)' needs two finite coefficients [a, b]"); continue
                }
                _ = coeffs
            case .quadratic:
                guard let coeffs = series.coefficients, coeffs.count == 3, coeffs.allSatisfy({ $0.isFinite }) else {
                    err("graph", "quadratic series '\(series.id)' needs three finite coefficients [a, b, c]"); continue
                }
                _ = coeffs
            case .exponential:
                guard let coeffs = series.coefficients, coeffs.count == 2, coeffs.allSatisfy({ $0.isFinite }) else {
                    err("graph", "exponential series '\(series.id)' needs two finite coefficients [a, b]"); continue
                }
                // exp(b*x) must stay finite across the plotted range.
                if xOK {
                    let lo = coeffs[0] * Foundation.exp(coeffs[1] * graph.xRange[0])
                    let hi = coeffs[0] * Foundation.exp(coeffs[1] * graph.xRange[1])
                    if !lo.isFinite || !hi.isFinite {
                        err("graph", "exponential series '\(series.id)' overflows its x range")
                    }
                }
            case .sine:
                guard let coeffs = series.coefficients, coeffs.count == 3, coeffs.allSatisfy({ $0.isFinite }) else {
                    err("graph", "sine series '\(series.id)' needs three finite coefficients [a, b, c]"); continue
                }
                _ = coeffs
            case .points:
                guard let points = series.points, points.count >= 2 else {
                    err("graph", "points series '\(series.id)' needs at least two points"); continue
                }
                for point in points {
                    guard point.count == 2, point.allSatisfy({ $0.isFinite }) else {
                        err("graph", "points series '\(series.id)' has a point that is not a finite [x, y] pair"); break
                    }
                }
            }
        }
    }

    private static func validateLatex(_ latex: String, stepID: String, err: (String, String) -> Void) {
        if latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            err("equation", "step '\(stepID)' LaTeX is empty"); return
        }
        let forbidden = ["\\input", "\\include", "\\write", "\\openout", "<script", "javascript:", "\\href"]
        let lowered = latex.lowercased()
        for token in forbidden where lowered.contains(token) {
            err("equation", "step '\(stepID)' LaTeX contains forbidden '\(token)'")
        }
        var depth = 0
        for ch in latex {
            if ch == "{" { depth += 1 }
            if ch == "}" {
                depth -= 1
                if depth < 0 { err("equation", "step '\(stepID)' LaTeX has unbalanced braces"); return }
            }
        }
        if depth != 0 { err("equation", "step '\(stepID)' LaTeX has unbalanced braces") }
    }

    // MARK: - Number grounding

    /// Numbers written as digits in `text` (decimals and negatives included, spelled-out numbers ignored).
    public static func numbers(in text: String) -> [Double] {
        let pattern = "-?\\d+(?:\\.\\d+)?"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            Double(ns.substring(with: $0.range))
        }
    }

    private static func matches(_ value: Double, anyOf candidates: [Double]) -> Bool {
        candidates.contains { numberMatches(value, $0) }
    }

    /// Close enough when the candidate is the value rounded to the digits the scene shows.
    public static func numberMatches(_ a: Double, _ b: Double) -> Bool {
        if a == b { return true }
        let tolerance = max(1e-9, abs(b) * 0.006, 0.0006)
        return abs(a - b) <= tolerance
    }

    private static func derivedNumbers(from cited: [Double]) -> [Double] {
        var out: [Double] = []
        let base = Array(Set(cited))
        for a in base {
            out.append(a / 100); out.append(a * 100); out.append(-a)
            for b in base where b != 0 {
                out.append(a + b); out.append(a - b); out.append(a * b); out.append(a / b)
            }
        }
        return out
    }

    private static func validateNumbers(
        scene: TeachingScene,
        cited: [Double],
        err: (String, String) -> Void, reviewErr: (String, String) -> Void
    ) {
        let derived = derivedNumbers(from: cited)
        func check(_ value: Double, where field: String, allowDerived: Bool) {
            if matches(value, anyOf: cited) { return }
            if allowDerived && matches(value, anyOf: derived) {
                reviewErr(field, "number \(value) is derived from cited segments; marked for review")
                return
            }
            err(field, "number \(value) does not appear in the cited transcript segments")
        }
        func checkText(_ text: String, field: String, allowDerived: Bool = false) {
            for value in numbers(in: text) { check(value, where: field, allowDerived: allowDerived) }
        }

        checkText(scene.heading, field: "heading")
        for sentence in scene.narration { checkText(sentence, field: "narration") }
        checkText(scene.altText, field: "altText")

        let c = scene.content
        if let bullets = c.bullets { for item in bullets { checkText(item.text, field: "bullets") } }
        if let timeline = c.timeline {
            for item in timeline {
                checkText(item.text, field: "timeline")
                if let label = item.label { checkText(label, field: "timeline") }
            }
        }
        if let flow = c.flow {
            for node in flow.nodes { checkText(node.text, field: "flow") }
            for edge in flow.edges { if let label = edge.label { checkText(label, field: "flow") } }
        }
        if let table = c.comparison {
            for column in table.columns { checkText(column, field: "comparison") }
            for row in table.rows { for cell in row.cells { checkText(cell, field: "comparison") } }
        }
        if let graph = c.graph {
            checkText(graph.xLabel, field: "graph"); checkText(graph.yLabel, field: "graph")
            for series in graph.series {
                checkText(series.label, field: "graph")
                if let points = series.points {
                    for point in points { for v in point { check(v, where: "graph", allowDerived: false) } }
                }
            }
        }
        if let eq = c.equation {
            checkText(eq.problem, field: "equation")
            for step in eq.steps { checkText(step.latex, field: "equation", allowDerived: true) }
            checkText(eq.answer, field: "equation", allowDerived: true)
        }
        if let check = c.check {
            checkText(check.question, field: "check")
            checkText(check.answer, field: "check")
        }
    }
}
