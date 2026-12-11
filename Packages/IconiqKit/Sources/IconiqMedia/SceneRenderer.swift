import CoreGraphics
import CoreText
import Foundation
import IconiqCore
import UIKit

/// Measured narration timing for one scene. Sentence starts come from real audio durations.
public struct SceneTiming: Hashable, Sendable {
    public var duration: TimeInterval
    public var sentenceStarts: [TimeInterval]

    public init(duration: TimeInterval, sentenceStarts: [TimeInterval]) {
        self.duration = max(0.5, duration)
        self.sentenceStarts = sentenceStarts
    }

    public func start(ofSentence index: Int) -> TimeInterval {
        guard sentenceStarts.indices.contains(index) else {
            let n = max(1, sentenceStarts.count)
            return duration * Double(index + 1) / Double(n + 1)
        }
        return sentenceStarts[index]
    }
}

public enum SceneRendererError: Error, Equatable, Sendable {
    case textOverflow(element: String)
    case invalidTime
}

/// Draws one teaching scene at 1920x1080 as a pure function of (scene, timing, time).
/// `equationTiles` maps step id to a typeset image. When a tile is missing the LaTeX source is
/// drawn as text so the renderer stays usable alone; the pipeline always supplies tiles.
///
/// Text that does not fit its box throws instead of being cut off. The pipeline draws the final
/// frame first, so a scene that cannot fit is dropped before any of it reaches the video.
public enum SceneRenderer {
    public static let width: CGFloat = 1920
    public static let height: CGFloat = 1080
    public static let frameSize = CGSize(width: 1920, height: 1080)

    // Near-black matte background, warm cream type, one orange accent (mockup tokens).
    static let background = UIColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1)      // #0B0B0D
    static let cream = UIColor(red: 1.0, green: 0.953, blue: 0.878, alpha: 1)              // #FFF3E0
    static let orange = UIColor(red: 1.0, green: 0.604, blue: 0.235, alpha: 1)             // #FF9A3C
    static let card = UIColor(red: 0.106, green: 0.106, blue: 0.122, alpha: 1)             // #1B1B1F
    static let cardRaised = UIColor(red: 0.141, green: 0.141, blue: 0.153, alpha: 1)       // #242427
    static let muted = UIColor(red: 0.702, green: 0.682, blue: 0.639, alpha: 1)            // #B3AEA3
    static let inkOnOrange = UIColor(red: 0.102, green: 0.051, blue: 0.008, alpha: 1)      // #1A0D02
    static let axis = UIColor(red: 0.28, green: 0.28, blue: 0.31, alpha: 1)
    static let seriesColors: [UIColor] = [orange, cream, UIColor(red: 0.45, green: 0.72, blue: 0.78, alpha: 1)]

    static let margin: CGFloat = 96
    static let revealDuration: TimeInterval = 0.45
    /// Time the answer of a one-sentence recall check stays on screen at the end.
    static let answerHold: TimeInterval = 2.5

    public static func render(
        scene: TeachingScene,
        timing: SceneTiming,
        time: TimeInterval,
        equationTiles: [String: CGImage] = [:]
    ) throws -> CGImage {
        guard time.isFinite, time >= 0 else { throw SceneRendererError.invalidTime }
        let clamped = min(time, timing.duration)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: frameSize, format: format)
        var thrown: Error?
        let image = renderer.image { context in
            do {
                try draw(into: context.cgContext, scene: scene, timing: timing, time: clamped, tiles: equationTiles)
            } catch {
                thrown = error
            }
        }
        if let thrown { throw thrown }
        guard let cg = image.cgImage else { throw SceneRendererError.invalidTime }
        return cg
    }

    /// The scene's settled final frame, used for stills.
    public static func finalStill(
        scene: TeachingScene, timing: SceneTiming, equationTiles: [String: CGImage] = [:]
    ) throws -> CGImage {
        try render(scene: scene, timing: timing, time: timing.duration, equationTiles: equationTiles)
    }

    /// Progress line along the bottom of the video. It is drawn on every frame by the writer, so
    /// the scene itself only needs drawing again while something moves. `context` uses Core
    /// Graphics coordinates, with y = 0 at the bottom.
    static func drawProgressBar(in context: CGContext, fraction: Double) {
        let track = CGRect(x: margin, y: 44, width: width - 2 * margin, height: 10)
        context.setFillColor(UIColor(red: 0.15, green: 0.15, blue: 0.165, alpha: 1).cgColor)
        context.addPath(CGPath(roundedRect: track, cornerWidth: 5, cornerHeight: 5, transform: nil))
        context.fillPath()
        let filled = track.width * CGFloat(min(1, max(0, fraction)))
        guard filled >= 10 else { return }
        context.setFillColor(orange.cgColor)
        context.addPath(CGPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: filled, height: 10),
                               cornerWidth: 5, cornerHeight: 5, transform: nil))
        context.fillPath()
    }

    // MARK: - Easing / reveal state

    static func easeOutCubic(_ p: Double) -> Double {
        let t = min(1, max(0, p))
        return 1 - pow(1 - t, 3)
    }

    /// Sentence that brings the answer on screen in a recall check. Nil when the only sentence is
    /// the question, so the answer waits until it has been asked.
    static func answerSentence(in scene: TeachingScene) -> Int? {
        if let reveal = scene.reveals.last(where: { $0.element == "answer" }), reveal.sentence > 0 {
            return reveal.sentence
        }
        return scene.narration.count > 1 ? scene.narration.count - 1 : nil
    }

    /// Time an element starts to appear. Nil means it is there from the beginning.
    static func revealStart(element: String, in scene: TeachingScene, timing: SceneTiming) -> TimeInterval? {
        if scene.content.check != nil, element == "answer" {
            if let sentence = answerSentence(in: scene) { return timing.start(ofSentence: sentence) }
            return max((timing.sentenceStarts.last ?? 0) + 0.8, timing.duration - answerHold)
        }
        if let reveal = scene.reveals.last(where: { $0.element == element }) {
            return timing.start(ofSentence: reveal.sentence)
        }
        // A worked answer must not be visible before the steps that lead to it.
        if scene.content.equation != nil, element == "answer" { return timing.sentenceStarts.last }
        return nil
    }

    /// 0 = hidden, 1 = fully shown.
    static func revealProgress(element: String, in scene: TeachingScene, timing: SceneTiming, time: TimeInterval) -> Double {
        guard let start = revealStart(element: element, in: scene, timing: timing) else { return 1 }
        return easeOutCubic((time - start) / revealDuration)
    }

    /// True when the picture at `now` is the same as the one drawn at `last`.
    static func isUnchanged(from last: TimeInterval, to now: TimeInterval, scene: TeachingScene, timing: SceneTiming) -> Bool {
        var starts: [TimeInterval] = [0] // the heading eases in at the start
        for element in ScenePlanValidator.elementIDs(of: scene) {
            if let start = revealStart(element: element, in: scene, timing: timing) { starts.append(start) }
        }
        return !starts.contains { now > $0 && last < $0 + revealDuration }
    }

    // MARK: - Text fitting (measure first, shrink within limits, otherwise throw)

    struct FittedText {
        var font: UIFont
        var size: CGSize
        var lines: Int
    }

    static func fittedText(
        _ text: String, base: CGFloat, min minimum: CGFloat, weight: UIFont.Weight,
        maxWidth: CGFloat, maxHeight: CGFloat = .greatestFiniteMagnitude, maxLines: Int, element: String
    ) throws -> FittedText {
        var size = base
        while true {
            let font = UIFont.systemFont(ofSize: size, weight: weight)
            let framesetter = CTFramesetterCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.font: font]))
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: max(1, maxWidth), height: 4000), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            let lineCount = CFArrayGetCount(CTFrameGetLines(frame))
            let totalHeight = ceil(font.lineHeight * CGFloat(max(1, lineCount)))
            let longestWord = text.split(whereSeparator: \.isWhitespace)
                .map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            if lineCount <= maxLines, totalHeight <= maxHeight, longestWord <= maxWidth {
                return FittedText(font: font, size: CGSize(width: maxWidth, height: totalHeight), lines: lineCount)
            }
            if size <= minimum { throw SceneRendererError.textOverflow(element: element) }
            size = max(minimum, size - 3)
        }
    }

    static func drawText(_ text: String, in rect: CGRect, font: UIFont, color: UIColor, alignment: NSTextAlignment = .left, alpha: CGFloat = 1) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byWordWrapping
        (text as NSString).draw(in: rect, withAttributes: [
            .font: font, .foregroundColor: color.withAlphaComponent(alpha), .paragraphStyle: style,
        ])
    }

    /// Fits text to a box and draws it centred vertically.
    private static func drawFitted(
        _ text: String, in box: CGRect, base: CGFloat, min minimum: CGFloat, weight: UIFont.Weight,
        maxLines: Int, color: UIColor, alignment: NSTextAlignment = .left, alpha: CGFloat, element: String
    ) throws {
        let fitted = try fittedText(text, base: base, min: minimum, weight: weight, maxWidth: box.width,
                                    maxHeight: box.height, maxLines: maxLines, element: element)
        let height = fitted.size.height
        // A few spare points below: rounding must never make the last line vanish.
        drawText(text, in: CGRect(x: box.minX, y: box.midY - height / 2, width: box.width, height: height + 8),
                 font: fitted.font, color: color, alignment: alignment, alpha: alpha)
    }

    // MARK: - Frame

    private static func draw(
        into ctx: CGContext, scene: TeachingScene, timing: SceneTiming, time: TimeInterval, tiles: [String: CGImage]
    ) throws {
        background.setFill()
        ctx.fill(CGRect(origin: .zero, size: frameSize))
        // One matte decorative ring, clipped by the frame edge.
        ctx.setStrokeColor(orange.withAlphaComponent(0.10).cgColor)
        ctx.setLineWidth(38)
        ctx.strokeEllipse(in: CGRect(x: width - 330, y: -190, width: 460, height: 460))

        let progress = easeOutCubic(time / revealDuration) // gentle entrance for the heading block
        let rise = CGFloat((1 - progress) * 18)
        let headingAlpha = CGFloat(0.35 + 0.65 * progress)
        let textWidth = width - 2 * margin
        drawText(eyebrow(for: scene.purpose), in: CGRect(x: margin, y: 64 + rise, width: textWidth, height: 40),
                 font: UIFont.systemFont(ofSize: 27, weight: .heavy), color: orange, alpha: headingAlpha)
        let heading = try fittedText(scene.heading, base: 70, min: 42, weight: .heavy,
                                     maxWidth: textWidth - 180, maxLines: 2, element: "heading")
        drawText(scene.heading, in: CGRect(x: margin, y: 104 + rise, width: textWidth - 180, height: heading.size.height + 8),
                 font: heading.font, color: cream, alpha: headingAlpha)

        let top = 104 + heading.size.height + 44
        let rect = CGRect(x: margin, y: top, width: textWidth, height: height - 96 - top)
        func shown(_ element: String) -> Double {
            revealProgress(element: element, in: scene, timing: timing, time: time)
        }

        let c = scene.content
        if let bullets = c.bullets {
            try drawBullets(bullets, shown: shown, in: rect)
        } else if let equation = c.equation {
            try drawEquation(equation, tiles: tiles, shown: shown, in: rect)
        } else if let graph = c.graph {
            try drawGraph(graph, shown: shown, in: rect)
        } else if let flow = c.flow {
            try drawFlow(flow, shown: shown, in: rect)
        } else if let timeline = c.timeline {
            try drawTimeline(timeline, shown: shown, in: rect)
        } else if let table = c.comparison {
            try drawTable(table, shown: shown, in: rect)
        } else if let check = c.check {
            try drawCheck(check, shown: shown, in: rect)
        }
    }

    private static func eyebrow(for purpose: TeachingScene.Purpose) -> String {
        switch purpose {
        case .keyTerms: return "KEY TERMS"
        case .claim: return "KEY IDEA"
        case .example: return "EXAMPLE"
        case .check: return "RECALL CHECK"
        }
    }

    private static func card(in rect: CGRect, fill: UIColor = card, alpha: CGFloat = 1) {
        // Soft offset shadow slab, then the card: matte separation by fill, no thin outlines.
        UIColor.black.withAlphaComponent(0.35 * alpha).setFill()
        UIBezierPath(roundedRect: rect.offsetBy(dx: 0, dy: 10), cornerRadius: 26).fill()
        fill.withAlphaComponent(alpha).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: 26).fill()
    }

    private static func withReveal(_ progress: Double, _ body: (CGFloat, CGFloat) throws -> Void) rethrows {
        if progress <= 0.001 { return }
        try body(CGFloat(progress), CGFloat((1 - progress) * 26))
    }

    /// Splits `rect` into equal rows no taller than `maxHeight`, centred as a block.
    private static func rows(_ count: Int, gap: CGFloat, maxHeight: CGFloat, in rect: CGRect) -> [CGRect] {
        guard count > 0 else { return [] }
        let gaps = gap * CGFloat(count - 1)
        let rowHeight = min(maxHeight, (rect.height - gaps) / CGFloat(count))
        let top = rect.minY + (rect.height - rowHeight * CGFloat(count) - gaps) / 2
        return (0..<count).map {
            CGRect(x: rect.minX, y: top + CGFloat($0) * (rowHeight + gap), width: rect.width, height: rowHeight)
        }
    }

    // MARK: - Kinds

    private static func drawBullets(_ items: [SceneItem], shown: (String) -> Double, in rect: CGRect) throws {
        for (i, (item, row)) in zip(items, rows(items.count, gap: 22, maxHeight: 176, in: rect)).enumerated() {
            try withReveal(shown(item.id)) { alpha, dy in
                let r = row.offsetBy(dx: 0, dy: dy)
                card(in: r, alpha: alpha)
                let disc = CGRect(x: r.minX + 34, y: r.midY - 34, width: 68, height: 68)
                orange.withAlphaComponent(alpha).setFill()
                UIBezierPath(ovalIn: disc).fill()
                try drawFitted("\(i + 1)", in: disc, base: 34, min: 34, weight: .heavy, maxLines: 1,
                               color: inkOnOrange, alignment: .center, alpha: alpha, element: item.id)
                try drawFitted(item.text, in: CGRect(x: disc.maxX + 34, y: r.minY + 12, width: r.maxX - disc.maxX - 68, height: r.height - 24),
                               base: 46, min: 28, weight: .bold, maxLines: 3, color: cream, alpha: alpha, element: item.id)
            }
        }
    }

    private static func drawEquation(
        _ equation: WorkedEquation, tiles: [String: CGImage], shown: (String) -> Double, in rect: CGRect
    ) throws {
        let problem = try fittedText(equation.problem, base: 40, min: 28, weight: .semibold,
                                     maxWidth: rect.width, maxLines: 2, element: "problem")
        drawText(equation.problem, in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: problem.size.height + 8),
                 font: problem.font, color: muted)

        let answerHeight: CGFloat = 124
        let answerRow = CGRect(x: rect.minX, y: rect.maxY - answerHeight, width: rect.width, height: answerHeight)
        let stepsTop = rect.minY + problem.size.height + 28
        let stepsRect = CGRect(x: rect.minX, y: stepsTop, width: rect.width, height: answerRow.minY - 26 - stepsTop)
        for (step, row) in zip(equation.steps, rows(equation.steps.count, gap: 18, maxHeight: 190, in: stepsRect)) {
            try withReveal(shown(step.id)) { alpha, dy in
                let r = row.offsetBy(dx: 0, dy: dy)
                card(in: r, fill: cardRaised, alpha: alpha)
                let box = r.insetBy(dx: 44, dy: 16)
                if let tile = tiles[step.id] {
                    UIImage(cgImage: tile).draw(in: equationRect(for: tile, in: box), blendMode: .normal, alpha: alpha)
                } else {
                    try drawFitted(step.latex, in: box, base: 44, min: 26, weight: .bold, maxLines: 2,
                                   color: cream, alignment: .center, alpha: alpha, element: step.id)
                }
            }
        }
        try withReveal(shown("answer")) { alpha, dy in
            let r = answerRow.offsetBy(dx: 0, dy: dy)
            card(in: r, fill: orange, alpha: alpha)
            try drawFitted(equation.answer, in: r.insetBy(dx: 44, dy: 12), base: 44, min: 28, weight: .heavy,
                           maxLines: 3, color: inkOnOrange, alpha: alpha, element: "answer")
        }
    }

    /// Every step uses the same type size unless one is too wide for its card.
    static func equationRect(for tile: CGImage, in box: CGRect) -> CGRect {
        let size = CGSize(width: CGFloat(tile.width) / EquationTile.scale, height: CGFloat(tile.height) / EquationTile.scale)
        guard size.width > 0, size.height > 0 else { return box }
        let scale = min(EquationTile.displayScale, box.width / size.width, box.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
    }

    private static func graphValue(_ series: SceneGraph.Series, x: Double) -> Double? {
        let c = series.coefficients ?? []
        switch series.kind {
        case .linear: return c.count == 2 ? c[0] * x + c[1] : nil
        case .quadratic: return c.count == 3 ? c[0] * x * x + c[1] * x + c[2] : nil
        case .exponential: return c.count == 2 ? c[0] * exp(c[1] * x) : nil
        case .sine: return c.count == 3 ? c[0] * sin(c[1] * x + c[2]) : nil
        case .points: return nil
        }
    }

    private static func drawGraph(_ graph: SceneGraph, shown: (String) -> Double, in rect: CGRect) throws {
        guard graph.xRange.count == 2, graph.yRange.count == 2,
              graph.xRange[1] > graph.xRange[0], graph.yRange[1] > graph.yRange[0] else {
            throw SceneRendererError.textOverflow(element: "graph")
        }
        let (x0, x1) = (graph.xRange[0], graph.xRange[1])
        let (y0, y1) = (graph.yRange[0], graph.yRange[1])
        card(in: rect)

        // Top row: y label on the left, legend on the right. Bottom row: ticks and the x label.
        let plot = CGRect(x: rect.minX + 170, y: rect.minY + 96, width: rect.width - 220, height: rect.height - 176)
        func px(_ x: Double) -> CGFloat { plot.minX + CGFloat((x - x0) / (x1 - x0)) * plot.width }
        // Far-off values are pulled in to just outside the plot, where the clip hides them.
        func py(_ y: Double) -> CGFloat {
            let unit = min(3, max(-2, (y - y0) / (y1 - y0)))
            return plot.maxY - CGFloat(unit) * plot.height
        }

        UIColor.white.withAlphaComponent(0.05).setFill()
        for i in 0...4 {
            UIBezierPath(rect: CGRect(x: plot.minX, y: plot.minY + plot.height * CGFloat(i) / 4 - 2, width: plot.width, height: 4)).fill()
        }
        axis.setFill()
        let zeroX = min(max(px(0), plot.minX), plot.maxX)
        let zeroY = min(max(py(0), plot.minY), plot.maxY)
        UIBezierPath(roundedRect: CGRect(x: zeroX - 3, y: plot.minY, width: 6, height: plot.height), cornerRadius: 3).fill()
        UIBezierPath(roundedRect: CGRect(x: plot.minX, y: zeroY - 3, width: plot.width, height: 6), cornerRadius: 3).fill()

        try drawFitted(graph.yLabel, in: CGRect(x: rect.minX + 40, y: rect.minY + 22, width: 480, height: 44),
                       base: 30, min: 22, weight: .bold, maxLines: 1, color: muted, alpha: 1, element: "yLabel")
        try drawFitted(graph.xLabel, in: CGRect(x: plot.midX - 300, y: plot.maxY + 20, width: 600, height: 44),
                       base: 30, min: 22, weight: .bold, maxLines: 1, color: muted, alignment: .center, alpha: 1, element: "xLabel")
        let tickFont = UIFont.systemFont(ofSize: 28, weight: .semibold)
        drawText(formatNumber(x0), in: CGRect(x: plot.minX, y: plot.maxY + 20, width: 200, height: 40), font: tickFont, color: muted)
        drawText(formatNumber(x1), in: CGRect(x: plot.maxX - 200, y: plot.maxY + 20, width: 200, height: 40),
                 font: tickFont, color: muted, alignment: .right)
        drawText(formatNumber(y1), in: CGRect(x: plot.minX - 160, y: plot.minY - 18, width: 140, height: 40),
                 font: tickFont, color: muted, alignment: .right)
        drawText(formatNumber(y0), in: CGRect(x: plot.minX - 160, y: plot.maxY - 22, width: 140, height: 40),
                 font: tickFont, color: muted, alignment: .right)

        for (index, series) in graph.series.enumerated() {
            let p = shown(series.id)
            if p <= 0.001 { continue }
            let color = seriesColors[index % seriesColors.count].withAlphaComponent(CGFloat(p))
            let samples: [(Double, Double)]
            if series.kind == .points {
                samples = (series.points ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }.sorted { $0.0 < $1.0 }
            } else {
                samples = (0...240).compactMap { i in
                    let x = x0 + (x1 - x0) * Double(i) / 240
                    return graphValue(series, x: x).map { (x, $0) }
                }
            }
            let path = UIBezierPath()
            path.lineWidth = 9
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for (x, y) in samples where y.isFinite {
                let point = CGPoint(x: px(x), y: py(y))
                if path.isEmpty { path.move(to: point) } else { path.addLine(to: point) }
            }
            guard let ctx = UIGraphicsGetCurrentContext() else { throw SceneRendererError.invalidTime }
            ctx.saveGState()
            // Room for the round ends and dots, but a steep curve still never leaves the card.
            UIBezierPath(rect: plot.insetBy(dx: -16, dy: -16)).addClip()
            color.setStroke()
            if !path.isEmpty { path.stroke() }
            if series.kind == .points {
                color.setFill()
                for (x, y) in samples where y.isFinite {
                    UIBezierPath(ovalIn: CGRect(x: px(x) - 14, y: py(y) - 14, width: 28, height: 28)).fill()
                }
            }
            ctx.restoreGState()
        }

        // Legend, right to left so the last chip ends at the card edge.
        var right = rect.maxX - 40
        for (index, series) in graph.series.enumerated().reversed() {
            let fitted = try fittedText(series.label, base: 30, min: 22, weight: .bold, maxWidth: 330, maxLines: 1, element: series.id)
            let textWidth = ceil((series.label as NSString).size(withAttributes: [.font: fitted.font]).width) + 4
            let p = CGFloat(shown(series.id))
            if p > 0.001 {
                drawText(series.label, in: CGRect(x: right - textWidth, y: rect.minY + 44 - fitted.size.height / 2, width: textWidth, height: fitted.size.height + 8),
                         font: fitted.font, color: cream, alpha: p)
                seriesColors[index % seriesColors.count].withAlphaComponent(p).setFill()
                UIBezierPath(ovalIn: CGRect(x: right - textWidth - 36, y: rect.minY + 32, width: 24, height: 24)).fill()
            }
            right -= textWidth + 36 + 34
        }
    }

    static func formatNumber(_ v: Double) -> String {
        if v == v.rounded() && abs(v) < 1e9 { return String(Int(v)) }
        if abs(v) >= 1e9 || abs(v) < 0.01 { return String(format: "%.1e", v) }
        var s = String(format: "%.2f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    private static func drawFlow(_ flow: SceneFlow, shown: (String) -> Double, in rect: CGRect) throws {
        func label(_ edge: SceneFlow.Edge) -> String? {
            let text = edge.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        let count = flow.nodes.count
        let columns = count == 4 ? 2 : min(count, 3)
        let rowCount = (count + columns - 1) / columns
        // Labels sit in the gap above their arrow, so labelled flows get wider gaps.
        let labelled = flow.edges.contains { label($0) != nil }
        let gapX: CGFloat = labelled ? 210 : 110
        let gapY: CGFloat = 110
        let cellWidth = (rect.width - gapX * CGFloat(columns - 1)) / CGFloat(columns)
        let rowRects = rows(rowCount, gap: gapY, maxHeight: 220, in: rect)

        // Rows alternate direction, so a step always sits next to the one before it.
        var rects: [String: CGRect] = [:]
        for (i, node) in flow.nodes.enumerated() {
            let row = i / columns
            let column = row % 2 == 0 ? i % columns : columns - 1 - i % columns
            rects[node.id] = CGRect(x: rect.minX + CGFloat(column) * (cellWidth + gapX), y: rowRects[row].minY,
                                    width: cellWidth, height: rowRects[row].height)
        }

        for edge in flow.edges {
            guard let a = rects[edge.from], let b = rects[edge.to] else { continue }
            let p = CGFloat(min(shown(edge.from), shown(edge.to)))
            if p <= 0.001 { continue }
            let sideways = abs(b.midY - a.midY) < 1
            let start: CGPoint, end: CGPoint
            if sideways {
                let right = b.midX > a.midX
                start = CGPoint(x: right ? a.maxX + 12 : a.minX - 12, y: a.midY)
                end = CGPoint(x: right ? b.minX - 16 : b.maxX + 16, y: b.midY)
            } else {
                let down = b.midY > a.midY
                start = CGPoint(x: a.midX, y: down ? a.maxY + 12 : a.minY - 12)
                end = CGPoint(x: b.midX, y: down ? b.minY - 16 : b.maxY + 16)
            }
            drawArrow(from: start, to: end, color: orange.withAlphaComponent(p))
            if let text = label(edge) {
                let middle = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
                // Beside a downward arrow, on the side with more room.
                let onLeft = !sideways && middle.x > rect.midX
                let box = sideways
                    ? CGRect(x: middle.x - gapX / 2 + 8, y: middle.y - 118, width: gapX - 16, height: 96)
                    : CGRect(x: onLeft ? middle.x - 448 : middle.x + 28, y: middle.y - 44, width: 420, height: 80)
                let fitted = try fittedText(text, base: 28, min: 20, weight: .bold, maxWidth: box.width,
                                            maxHeight: box.height, maxLines: 4, element: "edge")
                // Sideways labels rest on the arrow instead of floating above it.
                let y = sideways ? box.maxY - fitted.size.height : box.midY - fitted.size.height / 2
                drawText(text, in: CGRect(x: box.minX, y: y, width: box.width, height: fitted.size.height + 8),
                         font: fitted.font, color: muted, alignment: sideways ? .center : (onLeft ? .right : .left), alpha: p)
            }
        }

        for (i, node) in flow.nodes.enumerated() {
            guard let base = rects[node.id] else { continue }
            try withReveal(shown(node.id)) { alpha, dy in
                let r = base.offsetBy(dx: 0, dy: dy)
                card(in: r, fill: i == 0 ? cardRaised : card, alpha: alpha)
                orange.withAlphaComponent(alpha).setFill()
                UIBezierPath(roundedRect: CGRect(x: r.minX + 28, y: r.minY + 26, width: 54, height: 12), cornerRadius: 6).fill()
                try drawFitted(node.text, in: CGRect(x: r.minX + 28, y: r.minY + 46, width: r.width - 56, height: r.height - 62),
                               base: 42, min: 26, weight: .bold, maxLines: 4, color: cream, alpha: alpha, element: node.id)
            }
        }
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, color: UIColor) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let path = UIBezierPath()
        path.move(to: start)
        path.addLine(to: end)
        for side in [-0.6, 0.6] as [CGFloat] {
            path.move(to: end)
            path.addLine(to: CGPoint(x: end.x - 30 * cos(angle + side), y: end.y - 30 * sin(angle + side)))
        }
        path.lineWidth = 10
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    private static func drawTimeline(_ items: [SceneItem], shown: (String) -> Double, in rect: CGRect) throws {
        let barY = rect.minY + rect.height * 0.34
        let track = CGRect(x: rect.minX, y: barY - 7, width: rect.width, height: 14)
        UIColor(red: 0.20, green: 0.20, blue: 0.22, alpha: 1).setFill()
        UIBezierPath(roundedRect: track, cornerRadius: 7).fill()

        let slot = rect.width / CGFloat(max(1, items.count))
        func center(_ i: Int) -> CGFloat { rect.minX + slot * (CGFloat(i) + 0.5) }
        // The line grows to the furthest event on screen.
        let filled = items.enumerated().map { (center($0.offset) - rect.minX) * CGFloat(shown($0.element.id)) }.max() ?? 0
        if filled > 14 {
            orange.setFill()
            UIBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: filled, height: 14), cornerRadius: 7).fill()
        }
        for (i, item) in items.enumerated() {
            let x = center(i)
            try withReveal(shown(item.id)) { alpha, dy in
                orange.withAlphaComponent(alpha).setFill()
                UIBezierPath(ovalIn: CGRect(x: x - 23, y: barY - 23, width: 46, height: 46)).fill()
                inkOnOrange.withAlphaComponent(alpha).setFill()
                UIBezierPath(ovalIn: CGRect(x: x - 9, y: barY - 9, width: 18, height: 18)).fill()
                if let label = item.label, !label.isEmpty {
                    try drawFitted(label, in: CGRect(x: x - slot / 2 + 10, y: barY - 112 + dy, width: slot - 20, height: 70),
                                   base: 42, min: 24, weight: .heavy, maxLines: 2, color: orange, alignment: .center, alpha: alpha, element: item.id)
                }
                let top = barY + 52
                let fitted = try fittedText(item.text, base: 38, min: 25, weight: .semibold, maxWidth: slot - 32,
                                            maxHeight: rect.maxY - top, maxLines: 10, element: item.id)
                drawText(item.text, in: CGRect(x: x - slot / 2 + 16, y: top + dy, width: slot - 32, height: fitted.size.height + 8),
                         font: fitted.font, color: cream, alignment: .center, alpha: alpha)
            }
        }
    }

    private static func drawTable(_ table: SceneTable, shown: (String) -> Double, in rect: CGRect) throws {
        let columnCount = max(1, table.columns.count)
        let rowRects = rows(table.rows.count + 1, gap: 14, maxHeight: 136, in: rect)
        // The first column carries row names, so it gets more room.
        let weights: [CGFloat] = (0..<columnCount).map { $0 == 0 && columnCount > 1 ? 1.25 : 1 }
        let total = weights.reduce(0, +)
        var cells: [(x: CGFloat, width: CGFloat)] = []
        var x = rect.minX
        for weight in weights {
            let w = (rect.width - 14 * CGFloat(columnCount - 1)) * weight / total
            cells.append((x, w))
            x += w + 14
        }
        for (column, header) in table.columns.enumerated() {
            let r = CGRect(x: cells[column].x, y: rowRects[0].minY, width: cells[column].width, height: rowRects[0].height)
            card(in: r, fill: orange)
            try drawFitted(header, in: r.insetBy(dx: 24, dy: 8), base: 38, min: 26, weight: .heavy, maxLines: 2,
                           color: inkOnOrange, alpha: 1, element: "header\(column)")
        }
        for (index, row) in table.rows.enumerated() {
            try withReveal(shown(row.id)) { alpha, dy in
                for (column, text) in row.cells.enumerated() where column < columnCount {
                    let r = CGRect(x: cells[column].x, y: rowRects[index + 1].minY + dy,
                                   width: cells[column].width, height: rowRects[index + 1].height)
                    card(in: r, fill: column == 0 ? cardRaised : card, alpha: alpha)
                    try drawFitted(text, in: r.insetBy(dx: 24, dy: 8), base: 38, min: 24, weight: column == 0 ? .heavy : .semibold,
                                   maxLines: 3, color: column == 0 ? orange : cream, alpha: alpha, element: row.id)
                }
            }
        }
    }

    private static func drawCheck(_ check: RecallCheck, shown: (String) -> Double, in rect: CGRect) throws {
        let questionHeight = rect.height * 0.48
        try withReveal(shown("question")) { alpha, dy in
            try drawFitted(check.question, in: CGRect(x: rect.minX, y: rect.minY + dy, width: rect.width, height: questionHeight),
                           base: 74, min: 38, weight: .heavy, maxLines: 5, color: cream, alpha: alpha, element: "question")
        }
        try withReveal(shown("answer")) { alpha, dy in
            let r = CGRect(x: rect.minX, y: rect.minY + questionHeight + 30 + dy, width: rect.width,
                           height: rect.height - questionHeight - 30)
            card(in: r, fill: cream, alpha: alpha)
            drawText("ANSWER", in: CGRect(x: r.minX + 48, y: r.minY + 34, width: 400, height: 40),
                     font: UIFont.systemFont(ofSize: 28, weight: .heavy), color: UIColor(red: 0.69, green: 0.33, blue: 0.04, alpha: 1), alpha: alpha)
            try drawFitted(check.answer, in: CGRect(x: r.minX + 48, y: r.minY + 78, width: r.width - 96, height: r.height - 104),
                           base: 52, min: 28, weight: .bold, maxLines: 5, color: inkOnOrange, alpha: alpha, element: "answer")
        }
    }
}
