import SwiftUI

/// Bottom ASCII visualizer (live only). Valley-shaped, clear gap around the buttons,
/// orange for the followed voice, grey otherwise. Capped at 30 fps by the caller's timeline;
/// static when frozen (demo, Reduce Motion, background, off-screen).
struct ASCIIVisualizer: View {
    var level: Double
    var heat: Double          // 0 grey ... 1 orange (followed voice)
    var time: Double
    var split: Double
    /// Height of the home-indicator area this view also covers.
    var bottomInset: Double = 0

    private static let designHeight = 200.0

    var body: some View {
        Canvas { ctx, size in
            let cellW: CGFloat = 7
            let cellH: CGFloat = Self.designHeight / VisualizerMath.maxRows
            let columns = max(1, Int(size.width / cellW))
            let grey = (132.0, 128.0, 122.0)
            let orange = (255.0, 150.0, 56.0)
            let mix = min(max(heat, 0), 1)
            let color = Color(red: (grey.0 + (orange.0 - grey.0) * mix) / 255,
                              green: (grey.1 + (orange.1 - grey.1) * mix) / 255,
                              blue: (grey.2 + (orange.2 - grey.2) * mix) / 255)
            // Resolve each distinct glyph once per canvas, independent of its opacity.
            var glyphs: [Character: GraphicsContext.ResolvedText] = [:]
            let tick = Int(time * 9)
            let edgeTick = Int(time * 6)
            for x in 0..<columns {
                let rows = VisualizerMath.height(column: x, columns: columns, level: level, time: time)
                let rowCount = Int(ceil(rows))
                for r in 0..<rowCount {
                    let px = Double(x) * Double(cellW) + 3
                    let pyFromBottom = Double(size.height) - Double(r) * Double(cellH)
                    // The buttons sit above the home indicator, this view does not.
                    let gapY = Self.designHeight - (Double(size.height) - pyFromBottom) + bottomInset
                    if VisualizerMath.inButtonGap(x: px, yFromBottom: gapY, width: Double(size.width), height: Self.designHeight, split: split) {
                        continue
                    }
                    let d = rows > 0 ? 1 - Double(r) / rows : 0
                    let edge = rows - Double(r) < 1.6
                    let flickerPhase: Double = Double(x) * 12.9 + Double(r) * 78.2 + Double(tick) * 3.7
                    let flicker: Double = 0.12 * sin(flickerPhase)
                    let k = max(1, min(9, Int(((1 - d * 0.95 + flicker) * 9).rounded())))
                    let ch: Character = edge
                        ? asciiEdge[(x * 7 + edgeTick + r * 3) % asciiEdge.count]
                        : asciiRamp[min(9, k)]
                    if ch == " " && !edge { continue }
                    let glyph: GraphicsContext.ResolvedText
                    if let cached = glyphs[ch] {
                        glyph = cached
                    } else {
                        glyph = ctx.resolve(Text(String(ch)).font(IQ.ascii).foregroundColor(color))
                        glyphs[ch] = glyph
                    }
                    ctx.opacity = edge ? 1.0 : 0.22 + 0.6 * pow(1 - d, 1.2)
                    ctx.draw(glyph, at: CGPoint(x: Double(x) * Double(cellW) + 3, y: Double(size.height) - Double(r + 1) * Double(cellH) + Double(cellH) * 0.72))
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Crumbling ASCII strip along the top edge of a sheet (mockup `.sh canvas`).
struct CrumbleEdgeView: View {
    var sheetColor: Color = IQ.surface
    var body: some View {
        Canvas { ctx, size in
            let cellW: CGFloat = 7, cellH: CGFloat = 9
            let columns = max(1, Int(size.width / cellW))
            let thresholds = [0.16, 0.4, 0.72, 1.0]
            for r in 0..<4 {
                for x in 0..<columns {
                    let v = abs(sin(Double(x) * 12.98 + Double(r) * 37.7) * 437.58).truncatingRemainder(dividingBy: 1)
                    guard v < thresholds[r] else { continue }
                    if r == 3 {
                        ctx.fill(Path(CGRect(x: CGFloat(x) * cellW, y: size.height - 9, width: cellW, height: 9)), with: .color(sheetColor))
                    } else {
                        let chars: [Character] = Array("#%@&*+")
                        let text = Text(String(chars[(x * 5 + r) % chars.count]))
                            .font(.system(size: 11, weight: .heavy, design: .monospaced))
                            .foregroundColor(Color(red: 43 / 255, green: 44 / 255, blue: 49 / 255))
                        ctx.draw(ctx.resolve(text), at: CGPoint(x: CGFloat(x) * cellW, y: CGFloat(r) * cellH + 8))
                    }
                }
            }
        }
        .frame(height: 36)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
