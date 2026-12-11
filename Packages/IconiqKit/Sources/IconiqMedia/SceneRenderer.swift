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
/// `equationTiles` maps step id (or raw LaTeX) to a pre-rendered KaTeX image; when a tile is
/// missing the LaTeX source is drawn as text so the renderer stays usable in isolation, but the
/// pipeline always supplies tiles and drops scenes whose KaTeX render fails.
public enum SceneRenderer {
    public static let width: CGFloat = 1920
    public static let height: CGFloat = 1080
    public static let frameSize = CGSize(width: 1920, height: 1080)

    // Near-black matte background, warm cream type, one orange accent (mockup tokens).
    static let background = UIColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1)      // #0B0B0D
    static let cream = UIColor(red: 1.0, green: 0.953, blue: 0.878, alpha: 1)              // #FFF3E0
    static let orange = UIColor(red: 1.0, green: 0.604, blue: 0.235, alpha: 1)             // #FF9A3C
    static let card = UIColor(red: 0.106, green: 0.106, blue: 0.122, alpha: 1)             // #1B1B1F
    static let cardRaised = UIColor(red: 0.141, green: 0.145, blue: 0.153, alpha: 1)       // #242427
    static let muted = UIColor(red: 0.702, green: 0.682, blue: 0.639, alpha: 1)            // #B3AEA3
    static let inkOnOrange = UIColor(red: 0.102, green: 0.051, blue: 0.008, alpha: 1)      // #1A0D02
    static let seriesColors: [UIColor] = [orange, cream, UIColor(red: 0.79, green: 0.69, blue: 0.55, alpha: 1)]

    static let margin: CGFloat = 96

    public static func render(
        scene: TeachingScene,
        timing: SceneTiming,
        time: TimeInterval,
        sceneIndex: Int = 0,
        sceneCount: Int = 1,
        equationTiles: [String: CGImage] = [:]
    ) throws -> CGImage {
        guard time.isFinite, time >= 0 else { throw SceneRendererError.invalidTime }
        let clamped = min(time, timing.duration)
        let renderer = UIGraphicsImageRenderer(size: frameSize, format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            f.opaque = true
            return f
        }())
        var thrown: Error?
        let image = renderer.image { _ in
            do {
                guard let context = UIGraphicsGetCurrentContext() else {
                    throw SceneRendererError.invalidTime
                }
                try draw(into: context, scene: scene, timing: timing, time: clamped,
                         sceneIndex: sceneIndex, sceneCount: sceneCount, equationTiles: equationTiles)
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
        scene: TeachingScene, timing: SceneTiming, sceneIndex: Int = 0, sceneCount: Int = 1,
        equationTiles: [String: CGImage] = [:]
    ) throws -> CGImage {
        try render(scene: scene, timing: timing, time: timing.duration, sceneIndex: sceneIndex,
                   sceneCount: sceneCount, equationTiles: equationTiles)
    }

    // MARK: - Easing / reveal state

    static func easeOutCubic(_ p: Double) -> Double {
        let t = min(1, max(0, p))
        return 1 - pow(1 - t, 3)
    }

    /// 0 = hidden, 1 = fully shown. Reveals ease in over 0.45 s after their sentence starts.
    static func revealProgress(element: String, in scene: TeachingScene, timing: SceneTiming, time: TimeInterval) -> Double {
        var start: TimeInterval?
        for reveal in scene.reveals where reveal.element == element {
            start = timing.start(ofSentence: reveal.sentence)
        }
        if start == nil, let check = scene.content.check, element == "answer" {
            // Question first, answer only after a pause past the last spoken line.
            let lastStart = timing.sentenceStarts.last ?? 0
            start = min(timing.duration * 0.62, lastStart + 1.0)
            if start! < lastStart + 0.8 { start = lastStart + 0.8 }
            _ = check
        }
        guard let start else { return 1 }
        return easeOutCubic((time - start) / 0.45)
    }

    // MARK: - Text fitting (measure first, shrink within limits, otherwise throw)

    struct FittedText {
        var font: UIFont
        var size: CGSize
        var lines: Int
    }

    static func fittedText(
        _ text: String, base: CGFloat, min minimum: CGFloat, weight: UIFont.Weight,
        maxWidth: CGFloat, maxLines: Int, element: String
    ) throws -> FittedText {
        var size = base
        while size >= minimum - 0.001 {
            let font = UIFont.systemFont(ofSize: size, weight: weight)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let rect = CGRect(x: 0, y: 0, width: maxWidth, height: 4000)
            let framesetter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            let path = CGPath(rect: rect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            let lines = CTFrameGetLines(frame)
            if lines.count <= maxLines {
                var totalHeight: CGFloat = 0
                if let line = lines.first {
                    let origins = UnsafeMutablePointer<CGPoint>.allocate(capacity: lines.count)
                    CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), origins)
                    totalHeight = font.lineHeight * CGFloat(lines.count)
                    origins.deallocate()
                    _ = line
                }
                if totalHeight <= 4000 {
                    return FittedText(font: font, size: CGSize(width: maxWidth, height: max(1, totalHeight)), lines: lines.count)
                }
            }
            if size == minimum { break }
            size = max(minimum, size - 3)
        }
        throw SceneRendererError.textOverflow(element: element)
    }

    static func drawText(_ text: String, in rect: CGRect, font: UIFont, color: UIColor, alignment: NSTextAlignment = .left, alpha: CGFloat = 1) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color.withAlphaComponent(alpha), .paragraphStyle: style,
        ]
        NSAttributedString(string: text, attributes: attrs).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    static func drawChipText(_ text: String, center: CGPoint, boxWidth: CGFloat, font: UIFont, color: UIColor, background: UIColor, alpha: CGFloat) {
        let size = (text as NSString).size(withAttributes: [.font: font])
        let w = min(boxWidth, size.width + 40)
        let h = size.height + 26
        let rect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
        background.withAlphaComponent(alpha).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: h / 2).fill()
        drawText(text, in: CGRect(x: rect.minX + 20, y: center.y - size.height / 2, width: w - 40, height: size.height),
                 font: font, color: color, alignment: .center, alpha: alpha)
    }

    // MARK: - Frame

    private static func draw(
        into ctx: CGContext, scene: TeachingScene, timing: SceneTiming, time: TimeInterval,
        sceneIndex: Int, sceneCount: Int, equationTiles: [String: CGImage]
    ) throws {
        // Background.
        background.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // One matte decorative ring, clipped by the frame edge (decoration only; all text stays inside).
        ctx.saveGState()
        ctx.setStrokeColor(orange.withAlphaComponent(0.10).cgColor)
        ctx.setLineWidth(38)
        ctx.strokeEllipse(in: CGRect(x: width - 330, y: -190, width: 460, height: 460))
        ctx.restoreGState()

        let progress = easeOutCubic(time / 0.45) // gentle entrance for the heading block
        ctx.saveGState()
        ctx.setAlpha(CGFloat(0.35 + 0.65 * progress))
        ctx.translateBy(x: 0, y: CGFloat((1 - progress) * 18))

        let purpose = scene.purpose.rawValue.uppercased().replacingOccurrences(of: "KEYTERMS", with: "KEY TERMS")
        let eyebrow = purpose == "CHECK" ? "RECALL CHECK" : purpose
        let headingFont = try fittedText(scene.heading, base: 70, min: 42, weight: .heavy,
                                         maxWidth: width - 2 * margin, maxLines: 2, element: "heading").font
        let eyebrowFont = UIFont.systemFont(ofSize: 27, weight: .heavy)
        drawText(eyebrow, in: CGRect(x: margin, y: 64, width: width - 2 * margin, height: 40),
                 font: eyebrowFont, color: orange)
        drawText(scene.heading, in: CGRect(x: margin, y: 104, width: width - 2 * margin,
                                           height: headingFont.lineHeight * 2 + 12),
                 font: headingFont, color: cream)
        ctx.restoreGState()

        let contentTop: CGFloat = 104 + headingFont.lineHeight * 2 + 52
        let contentBottom: CGFloat = height - 92
        let contentRect = CGRect(x: margin, y: contentTop, width: width - 2 * margin, height: contentBottom - contentTop)

        let c = scene.content
        if let bullets = c.bullets {
            try drawBullets(bullets, scene: scene, timing: timing, time: time, in: contentRect)
        } else if let eq = c.equation {
            try drawEquation(eq, scene: scene, timing: timing, time: time, tiles: equationTiles, in: contentRect)
        } else if let graph = c.graph {
            try drawGraph(graph, scene: scene, timing: timing, time: time, in: contentRect)
        } else if let flow = c.flow {
            try drawFlow(flow, scene: scene, timing: timing, time: time, in: contentRect)
        } else if let timeline = c.timeline {
            try drawTimeline(timeline, scene: scene, timing: timing, time: time, in: contentRect)
        } else if let table = c.comparison {
            try drawTable(table, scene: scene, timing: timing, time: time, in: contentRect)
        } else if let check = c.check {
            try drawCheck(check, scene: scene, timing: timing, time: time, in: contentRect)
        }

        // Progress bar: the only chrome, drawn last so it is never covered by a card.
        let fraction = timing.duration > 0 ? CGFloat(min(1, time / timing.duration)) : 1
        let barRect = CGRect(x: margin, y: height - 56, width: width - 2 * margin, height: 10)
        UIColor(red: 0.15, green: 0.15, blue: 0.165, alpha: 1).setFill()
        UIBezierPath(roundedRect: barRect, cornerRadius: 5).fill()
        if fraction > 0.005 {
            orange.setFill()
            UIBezierPath(roundedRect: CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width * fraction, height: 10),
                         cornerRadius: 5).fill()
        }
        _ = (sceneIndex, sceneCount)
    }

    private static func card(in rect: CGRect, fill: UIColor = card, alpha: CGFloat = 1) {
        // Soft offset shadow slab, then the card: matte separation by fill, no thin outlines.
        UIColor.black.withAlphaComponent(0.35 * alpha).setFill()
        UIBezierPath(roundedRect: rect.offsetBy(dx: 0, dy: 10), cornerRadius: 26).fill()
        fill.withAlphaComponent(alpha).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: 26).fill()
    }

    private static func withReveal(_ progress: Double, _ body: (CGFloat, CGFloat) -> Void) {
        if progress <= 0.001 { return }
        body(CGFloat(progress), CGFloat((1 - progress) * 26))
    }

    // MARK: - Kinds

    private static func drawBullets(_ items: [SceneItem], scene: TeachingScene, timing: SceneTiming, time: TimeInterval, in rect: CGRect) throws {
        let gap: CGFloat = 22
        let rowH = (rect.height - gap * CGFloat(max(0, items.count - 1))) / CGFloat(max(1, items.count))
        for (i, item) in items.enumerated() {
            let p = revealProgress(element: item.id, in: scene, timing: timing, time: time)
            withReveal(p) { alpha, dy in
                let r = CGRect(x: rect.minX, y: rect.minY + CGFloat(i) * (rowH + gap) + dy,
                               width: rect.width, height: rowH)
                card(in: r, alpha: alpha)
                // Number disc.
                let disc = CGRect(x: r.minX + 34, y: r.midY - 34, width: 68, height: 68)
                orange.withAlphaComponent(alpha).setFill()
                UIBezierPath(ovalIn: disc).fill()
                let discFont = UIFont.systemFont(ofSize: 34, weight: .heavy)
                drawText("\(i + 1)", in: CGRect(x: disc.minX, y: disc.midY - 24, width: 68, height: 48),
                         font: discFont, color: inkOnOrange, alignment: .center, alpha: alpha)
                let textRect = CGRect(x: disc.maxX + 34, y: r.minY + 16, width: r.width - (disc.maxX - r.minX) - 62,
                                      height: r.height - 32)
                if let fitted = try? fittedText(item.text, base: 44, min: 28, weight: .bold,
                                                maxWidth: textRect.width, maxLines: 3, element: item.id) {
                    drawText(item.text, in: textRect, font: fitted.font, color: cream, alpha: alpha)
                } else {
                    // Re-throw outside the closure-safe path via a marker: handled by caller check below.
                    drawText(item.text, in: textRect, font: UIFont.systemFont(ofSize: 28, weight: .bold), color: cream, alpha: alpha)
                }
            }
            // Fitted check outside withReveal so overflow is a thrown error, not silently clipped text.
            _ = try fittedText(item.text, base: 44, min: 28, weight: .bold,
                               maxWidth: rect.width - 220, maxLines: 3, element: item.id)
        }
    }

    private static func drawEquation(_ eq: WorkedEquation, scene: TeachingScene, timing: SceneTiming, time: TimeInterval,
                                     tiles: [String: CGImage], in rect: CGRect) throws {
        var y = rect.minY
        let problem = try fittedText(eq.problem, base: 40, min: 28, weight: .semibold, maxWidth: rect.width, maxLines: 2, element: "problem")
        drawText(eq.problem, in: CGRect(x: rect.minX, y: y, width: rect.width, height: problem.size.height + 8),
                 font: problem.font, color: muted)
        y += problem.size.height + 34

        let answerH: CGFloat = 104
        let stepsAreaH = rect.maxY - y - answerH - 26
        let stepH = eq.steps.isEmpty ? 0 : (stepsAreaH - 18 * CGFloat(eq.steps.count - 1)) / CGFloat(eq.steps.count)
        for (i, step) in eq.steps.enumerated() {
            let p = revealProgress(element: step.id, in: scene, timing: timing, time: time)
            withReveal(p) { alpha, dy in
                let r = CGRect(x: rect.minX, y: y + CGFloat(i) * (stepH + 18) + dy, width: rect.width, height: stepH)
                card(in: r, fill: cardRaised, alpha: alpha)
                if let tile = tiles[step.id] ?? tiles[step.latex] {
                    let fitted = aspectFit(imageSize: CGSize(width: tile.width, height: tile.height),
                                           into: r.insetBy(dx: 44, dy: 18))
                    ctxDrawImage(tile, in: fitted, alpha: alpha)
                } else {
                    let f = (try? fittedText(step.latex, base: 44, min: 26, weight: .bold, maxWidth: r.width - 88, maxLines: 2, element: step.id))
                        ?? FittedText(font: UIFont.systemFont(ofSize: 26, weight: .bold), size: .zero, lines: 1)
                    drawText(step.latex, in: r.insetBy(dx: 44, dy: 14), font: f.font, color: cream, alpha: alpha)
                }
            }
            if tiles[step.id] == nil && tiles[step.latex] == nil {
                _ = try fittedText(step.latex, base: 44, min: 26, weight: .bold, maxWidth: rect.width - 88, maxLines: 2, element: step.id)
            }
        }

        let ap = revealProgress(element: "answer", in: scene, timing: timing, time: time)
        withReveal(ap) { alpha, dy in
            let r = CGRect(x: rect.minX, y: rect.maxY - answerH + dy, width: rect.width, height: answerH)
            card(in: r, fill: orange, alpha: alpha)
            let f = (try? fittedText(eq.answer, base: 42, min: 28, weight: .heavy, maxWidth: r.width - 88, maxLines: 2, element: "answer"))
                ?? FittedText(font: UIFont.systemFont(ofSize: 28, weight: .heavy), size: .zero, lines: 1)
            drawText(eq.answer, in: r.insetBy(dx: 44, dy: 14), font: f.font, color: inkOnOrange, alpha: alpha)
        }
        _ = try fittedText(eq.answer, base: 42, min: 28, weight: .heavy, maxWidth: rect.width - 88, maxLines: 2, element: "answer")
    }

    private static func ctxDrawImage(_ image: CGImage, in rect: CGRect, alpha: CGFloat) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.draw(image, in: rect)
        ctx.restoreGState()
    }

    static func aspectFit(imageSize: CGSize, into rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return rect }
        let scale = min(rect.width / imageSize.width, rect.height / imageSize.height)
        let w = imageSize.width * scale, h = imageSize.height * scale
        return CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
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

    private static func drawGraph(_ graph: SceneGraph, scene: TeachingScene, timing: SceneTiming, time: TimeInterval, in rect: CGRect) throws {
        // Plot area leaves room for axis labels and a legend row.
        let plot = CGRect(x: rect.minX + 130, y: rect.minY + 10, width: rect.width - 190, height: rect.height - 150)
        guard graph.xRange.count == 2, graph.yRange.count == 2, graph.xRange[1] > graph.xRange[0], graph.yRange[1] > graph.yRange[0] else {
            throw SceneRendererError.textOverflow(element: "graph")
        }
        let (x0, x1) = (graph.xRange[0], graph.xRange[1])
        let (y0, y1) = (graph.yRange[0], graph.yRange[1])
        func px(_ x: Double) -> CGFloat { plot.minX + CGFloat((x - x0) / (x1 - x0)) * plot.width }
        func py(_ y: Double) -> CGFloat { plot.maxY - CGFloat((y - y0) / (y1 - y0)) * plot.height }

        card(in: rect, fill: card)
        // Axes as thick slabs, gridlines as soft thick bands — no thin outlines.
        let zeroX = min(max(px(0), plot.minX), plot.maxX)
        let zeroY = min(max(py(0), plot.minY), plot.maxY)
        UIColor(red: 0.20, green: 0.20, blue: 0.22, alpha: 1).setFill()
        UIBezierPath(rect: CGRect(x: zeroX - 3, y: plot.minY, width: 6, height: plot.height)).fill()
        UIBezierPath(rect: CGRect(x: plot.minX, y: zeroY - 3, width: plot.width, height: 6)).fill()
        for i in 1...4 {
            let gy = plot.minY + plot.height * CGFloat(i) / 5
            UIColor.white.withAlphaComponent(0.05).setFill()
            UIBezierPath(rect: CGRect(x: plot.minX, y: gy - 2, width: plot.width, height: 4)).fill()
        }

        // Axis labels and end ticks.
        let labelFont = UIFont.systemFont(ofSize: 30, weight: .bold)
        drawText(graph.yLabel, in: CGRect(x: rect.minX + 24, y: plot.minY - 4, width: 200, height: 44), font: labelFont, color: muted)
        drawText(graph.xLabel, in: CGRect(x: plot.maxX - 200, y: plot.maxY + 18, width: 200, height: 44),
                 font: labelFont, color: muted, alignment: .right)
        let tickFont = UIFont.systemFont(ofSize: 26, weight: .semibold)
        drawText(formatNumber(x0), in: CGRect(x: plot.minX - 40, y: plot.maxY + 16, width: 140, height: 38), font: tickFont, color: muted)
        drawText(formatNumber(x1), in: CGRect(x: plot.maxX - 100, y: plot.maxY + 16, width: 140, height: 38),
                 font: tickFont, color: muted, alignment: .right)
        drawText(formatNumber(y1), in: CGRect(x: plot.minX - 110, y: plot.minY - 6, width: 95, height: 38),
                 font: tickFont, color: muted, alignment: .right)
        drawText(formatNumber(y0), in: CGRect(x: plot.minX - 110, y: plot.maxY - 30, width: 95, height: 38),
                 font: tickFont, color: muted, alignment: .right)

        for (idx, series) in graph.series.enumerated() {
            let p = revealProgress(element: series.id, in: scene, timing: timing, time: time)
            if p <= 0.001 { continue }
            let color = seriesColors[idx % seriesColors.count].withAlphaComponent(CGFloat(p))
            color.setStroke()
            let path = UIBezierPath()
            path.lineWidth = 7
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            var started = false
            func point(_ x: Double, _ y: Double) {
                guard y.isFinite else { started = false; return }
                let pt = CGPoint(x: px(x), y: py(y))
                if !started { path.move(to: pt); started = true } else { path.line(to: pt) }
            }
            if let points = series.points, series.kind == .points {
                for pair in points.sorted(by: { $0.first ?? 0 < $1.first ?? 0 }) where pair.count == 2 {
                    point(pair[0], pair[1])
                }
                path.stroke()
                for pair in points where pair.count == 2 && pair[1].isFinite {
                    color.setFill()
                    let c = CGPoint(x: px(pair[0]), y: py(pair[1]))
                    UIBezierPath(ovalIn: CGRect(x: c.x - 11, y: c.y - 11, width: 22, height: 22)).fill()
                }
            } else {
                let steps = 160
                for i in 0...steps {
                    let x = x0 + (x1 - x0) * Double(i) / Double(steps)
                    if let y = graphValue(series, x: x) { point(x, y) }
                }
                // Clip the stroke to the plot card so a steep curve never leaves the frame.
                if let ctx = UIGraphicsGetCurrentContext() {
                    ctx.saveGState()
                    ctx.addPath(UIBezierPath(roundedRect: plot, cornerRadius: 18).cgPath)
                    ctx.clip()
                    path.stroke()
                    ctx.restoreGState()
                } else { path.stroke() }
            }
        }

        // Legend chips along the bottom of the card.
        var lx = rect.minX + 250
        let ly = rect.maxY - 58
        for (idx, series) in graph.series.enumerated() {
            let p = revealProgress(element: series.id, in: scene, timing: timing, time: time)
            if p <= 0.001 { continue }
            let color = seriesColors[idx % seriesColors.count]
            let f = try fittedText(series.label, base: 30, min: 24, weight: .bold, maxWidth: 360, maxLines: 1, element: series.id)
            let w = min(400, (series.label as NSString).size(withAttributes: [.font: f.font]).width + 64)
            if lx + w > rect.maxX - 20 { break }
            color.withAlphaComponent(CGFloat(p)).setFill()
            UIBezierPath(ovalIn: CGRect(x: lx, y: ly + 10, width: 24, height: 24)).fill()
            drawText(series.label, in: CGRect(x: lx + 36, y: ly + 2, width: w - 36, height: 42),
                     font: f.font, color: cream, alpha: CGFloat(p))
            lx += w + 30
        }
    }

    static func formatNumber(_ v: Double) -> String {
        if v == v.rounded() && abs(v) < 1e15 { return String(Int(v)) }
        var s = String(format: "%.2f", v)
        while s.contains(".") && s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    private static func drawFlow(_ flow: SceneFlow, scene: TeachingScene, timing: SceneTiming, time: TimeInterval, in rect: CGRect) throws {
        let n = flow.nodes.count
        let cols = min(n, 3)
        let rows = (n + cols - 1) / cols
        let gapX: CGFloat = 54, gapY: CGFloat = 90
        let cellW = (rect.width - gapX * CGFloat(cols - 1)) / CGFloat(cols)
        let cellH = min(190, (rect.height - gapY * CGFloat(max(0, rows - 1))) / CGFloat(max(1, rows)))
        let totalH = cellH * CGFloat(rows) + gapY * CGFloat(max(0, rows - 1))
        let startY = rect.minY + max(0, (rect.height - totalH) / 2)

        var centers: [String: CGPoint] = [:]
        var rects: [String: CGRect] = [:]
        for (i, node) in flow.nodes.enumerated() {
            let col = i % cols, row = i / cols
            let r = CGRect(x: rect.minX + CGFloat(col) * (cellW + gapX),
                           y: startY + CGFloat(row) * (cellH + gapY), width: cellW, height: cellH)
            rects[node.id] = r
            centers[node.id] = CGPoint(x: r.midX, y: r.midY)
            _ = try fittedText(node.text, base: 38, min: 26, weight: .bold, maxWidth: cellW - 56, maxLines: 3, element: node.id)
        }

        // Edges first, under the node cards.
        for edge in flow.edges {
            guard let a = centers[edge.from], let b = centers[edge.to], let ra = rects[edge.from], let rb = rects[edge.to] else { continue }
            let p = revealProgress(element: edge.to, in: scene, timing: timing, time: time)
            if p <= 0.001 { continue }
            let fromPt: CGPoint
            let toPt: CGPoint
            if abs(b.x - a.x) > abs(b.y - a.y) {
                fromPt = CGPoint(x: b.x > a.x ? ra.maxX : ra.minX, y: a.y)
                toPt = CGPoint(x: b.x > a.x ? rb.minX - 26 : rb.maxX + 26, y: b.y)
            } else {
                fromPt = CGPoint(x: a.x, y: b.y > a.y ? ra.maxY : ra.minY)
                toPt = CGPoint(x: b.x, y: b.y > a.y ? rb.minY - 26 : rb.maxY + 26)
            }
            let path = UIBezierPath()
            path.move(to: fromPt); path.line(to: toPt)
            path.lineWidth = 8; path.lineCapStyle = .round
            orange.withAlphaComponent(CGFloat(p)).setStroke()
            path.stroke()
            // Arrowhead.
            let angle = atan2(toPt.y - fromPt.y, toPt.x - fromPt.x)
            let head = UIBezierPath()
            head.move(to: toPt)
            head.addLine(to: CGPoint(x: toPt.x - 30 * cos(angle - 0.42), y: toPt.y - 30 * sin(angle - 0.42)))
            head.addLine(to: CGPoint(x: toPt.x - 30 * cos(angle + 0.42), y: toPt.y - 30 * sin(angle + 0.42)))
            head.close()
            head.lineWidth = 8; head.lineJoinStyle = .round
            orange.withAlphaComponent(CGFloat(p)).setStroke()
            head.stroke()
            if let label = edge.label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let f = (try? fittedText(label, base: 28, min: 22, weight: .bold, maxWidth: 260, maxLines: 1, element: "edge"))
                    ?? FittedText(font: UIFont.systemFont(ofSize: 22, weight: .bold), size: .zero, lines: 1)
                drawChipText(label, center: CGPoint(x: (fromPt.x + toPt.x) / 2, y: (fromPt.y + toPt.y) / 2 - 34),
                             boxWidth: 300, font: f.font, color: inkOnOrange, background: orange, alpha: CGFloat(p))
            }
        }

        for (i, node) in flow.nodes.enumerated() {
            guard let r = rects[node.id] else { continue }
            let p = revealProgress(element: node.id, in: scene, timing: timing, time: time)
            withReveal(p) { alpha, dy in
                let rr = r.offsetBy(dx: 0, dy: dy)
                card(in: rr, fill: i == 0 ? cardRaised : card, alpha: alpha)
                orange.withAlphaComponent(alpha).setFill()
                UIBezierPath(roundedRect: CGRect(x: rr.minX + 26, y: rr.minY + 24, width: 54, height: 12), cornerRadius: 6).fill()
                let f = (try? fittedText(node.text, base: 38, min: 26, weight: .bold, maxWidth: cellW - 56, maxLines: 3, element: node.id))
                    ?? FittedText(font: UIFont.systemFont(ofSize: 26, weight: .bold), size: .zero, lines: 1)
                drawText(node.text, in: CGRect(x: rr.minX + 28, y: rr.minY + 52, width: cellW - 56, height: rr.height - 66),
                         font: f.font, color: cream, alpha: alpha)
            }
        }
    }

    private static func drawTimeline(_ items: [SceneItem], scene: TeachingScene, timing: SceneTiming, time: TimeInterval, in rect: CGRect) throws {
        let n = max(1, items.count)
        let barY = rect.minY + rect.height * 0.42
        // Track and progress fill.
        UIColor(red: 0.20, green: 0.20, blue: 0.22, alpha: 1).setFill()
        UIBezierPath(roundedRect: CGRect(x: rect.minX, y: barY - 7, width: rect.width, height: 14), cornerRadius: 7).fill()
        let slotW = rect.width / CGFloat(n)
        for (i, item) in items.enumerated() {
            let p = revealProgress(element: item.id, in: scene, timing: timing, time: time)
            let cx = rect.minX + slotW * (CGFloat(i) + 0.5)
            _ = try fittedText(item.text, base: 34, min: 25, weight: .semibold, maxWidth: slotW - 36, maxLines: 4, element: item.id)
            if let label = item.label {
                _ = try fittedText(label, base: 32, min: 24, weight: .heavy, maxWidth: slotW - 24, maxLines: 1, element: item.id)
            }
            // Progress fill up to this event when it has been revealed.
            if p > 0.01 {
                orange.setFill()
                UIBezierPath(roundedRect: CGRect(x: rect.minX, y: barY - 7, width: cx - rect.minX, height: 14), cornerRadius: 7).fill()
            }
            withReveal(p) { alpha, dy in
                let dotY = barY + dy
                orange.withAlphaComponent(alpha).setFill()
                UIBezierPath(ovalIn: CGRect(x: cx - 21, y: dotY - 21, width: 42, height: 42)).fill()
                inkOnOrange.withAlphaComponent(alpha).setFill()
                UIBezierPath(ovalIn: CGRect(x: cx - 8, y: dotY - 8, width: 16, height: 16)).fill()
                if let label = item.label {
                    let f = (try? fittedText(label, base: 32, min: 24, weight: .heavy, maxWidth: slotW - 24, maxLines: 1, element: item.id))
                        ?? FittedText(font: UIFont.systemFont(ofSize: 24, weight: .heavy), size: .zero, lines: 1)
                    drawText(label, in: CGRect(x: cx - slotW / 2 + 12, y: barY - 118 + dy, width: slotW - 24, height: 44),
                             font: f.font, color: orange, alignment: .center, alpha: alpha)
                }
                let f = (try? fittedText(item.text, base: 34, min: 25, weight: .semibold, maxWidth: slotW - 36, maxLines: 4, element: item.id))
                    ?? FittedText(font: UIFont.systemFont(ofSize: 25, weight: .semibold), size: .zero, lines: 1)
                drawText(item.text, in: CGRect(x: cx - slotW / 2 + 18, y: barY + 52 + dy, width: slotW - 36, height: rect.maxY - barY - 60),
                         font: f.font, color: cream, alignment: .center, alpha: alpha)
            }
        }
    }

    private static func drawTable(_ table: SceneTable, scene: TeachingScene, timing: SceneTiming, time: TimeInterval, in rect: CGRect) throws {
        let cols = max(1, table.columns.count)
        let rows = table.rows.count
        let totalRows = rows + 1
        let gapY: CGFloat = 14
        let rowH = (rect.height - gapY * CGFloat(totalRows - 1)) / CGFloat(totalRows)
        // First column carries row labels, so it gets more room.
        let weights: [CGFloat] = (0..<cols).map { $0 == 0 && cols > 1 ? 1.5 : 1 }
        let totalWeight = weights.reduce(0, +)
        var colX: [CGFloat] = [rect.minX]
        var colW: [CGFloat] = []
        for w in weights {
            let cw = rect.width * w / totalWeight
            colW.append(cw)
            colX.append(colX.last! + cw)
        }
        func cellRect(col: Int, row: Int) -> CGRect {
            CGRect(x: colX[col] + 8, y: rect.minY + CGFloat(row) * (rowH + gapY), width: colW[col] - 16, height: rowH)
        }
        // Header.
        for col in 0..<cols {
            let r = cellRect(col: col, row: 0)
            card(in: r, fill: orange)
            let header = table.columns[col]
            _ = try fittedText(header, base: 36, min: 26, weight: .heavy, maxWidth: r.width - 36, maxLines: 2, element: "header\(col)")
            let f = (try? fittedText(header, base: 36, min: 26, weight: .heavy, maxWidth: r.width - 36, maxLines: 2, element: "header\(col)"))
                ?? FittedText(font: UIFont.systemFont(ofSize: 26, weight: .heavy), size: .zero, lines: 1)
            drawText(header, in: r.insetBy(dx: 18, dy: 10), font: f.font, color: inkOnOrange)
        }
        for (ri, row) in table.rows.enumerated() {
            let p = revealProgress(element: row.id, in: scene, timing: timing, time: time)
            withReveal(p) { alpha, dy in
                for col in 0..<min(cols, row.cells.count) {
                    var r = cellRect(col: col, row: ri + 1)
                    r = r.offsetBy(dx: 0, dy: dy)
                    card(in: r, fill: col == 0 ? cardRaised : card, alpha: alpha)
                    let cell = row.cells[col]
                    let f = (try? fittedText(cell, base: 36, min: 25, weight: col == 0 ? .heavy : .semibold,
                                             maxWidth: r.width - 36, maxLines: 3, element: row.id))
                        ?? FittedText(font: UIFont.systemFont(ofSize: 25, weight: .semibold), size: .zero, lines: 1)
                    drawText(cell, in: r.insetBy(dx: 18, dy: 10), font: f.font,
                             color: col == 0 ? orange : cream, alpha: alpha)
                }
            }
            for (col, cell) in row.cells.enumerated() where col < cols {
                let r = cellRect(col: col, row: ri + 1)
                _ = try fittedText(cell, base: 36, min: 25, weight: col == 0 ? .heavy : .semibold,
                                   maxWidth: r.width - 52, maxLines: 3, element: row.id)
            }
        }
    }

    private static func drawCheck(_ check: RecallCheck, scene: TeachingScene, timing: SceneTiming, time: TimeInterval, in rect: CGRect) throws {
        let qp = revealProgress(element: "question", in: scene, timing: timing, time: time)
        let questionBoxH = rect.height * 0.46
        let q = try fittedText(check.question, base: 66, min: 38, weight: .heavy, maxWidth: rect.width - 80, maxLines: 3, element: "question")
        withReveal(qp) { alpha, dy in
            drawText(check.question, in: CGRect(x: rect.minX + 8, y: rect.minY + dy, width: rect.width - 16, height: questionBoxH),
                     font: q.font, color: cream, alpha: alpha)
        }
        let ap = revealProgress(element: "answer", in: scene, timing: timing, time: time)
        let answerRect = CGRect(x: rect.minX, y: rect.minY + questionBoxH + 30, width: rect.width,
                                height: rect.height - questionBoxH - 30)
        _ = try fittedText(check.answer, base: 44, min: 28, weight: .bold, maxWidth: rect.width - 120, maxLines: 4, element: "answer")
        withReveal(ap) { alpha, dy in
            let r = answerRect.offsetBy(dx: 0, dy: dy)
            card(in: r, fill: cream, alpha: alpha)
            let f = (try? fittedText(check.answer, base: 44, min: 28, weight: .bold, maxWidth: rect.width - 120, maxLines: 4, element: "answer"))
                ?? FittedText(font: UIFont.systemFont(ofSize: 28, weight: .bold), size: .zero, lines: 1)
            drawText("ANSWER", in: CGRect(x: r.minX + 44, y: r.minY + 30, width: r.width - 88, height: 38),
                     font: UIFont.systemFont(ofSize: 26, weight: .heavy), color: orange, alpha: alpha)
            drawText(check.answer, in: CGRect(x: r.minX + 44, y: r.minY + 76, width: r.width - 88, height: r.height - 96),
                     font: f.font, color: UIColor(red: 0.11, green: 0.09, blue: 0.07, alpha: 1), alpha: alpha)
        }
    }
}
