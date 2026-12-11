import SwiftUI

/// Matte glowing circle. Reacts to microphone level with soft gradients inside a dark disc;
/// no glossy highlight. `time` is frozen at a stable frame in demo mode or with Reduce Motion.
struct CircleView: View {
    var level: Double = 0
    var hot: Bool = false
    var time: Double = 0
    var reduceTransparency: Bool = false

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            let baseR = min(size.width, size.height) * 0.365
            let radius = baseR * (0.94 + min(max(level, 0), 1) * 0.09)
            // Restrained outer glow (mockup `orb` radial wash).
            let glowAlpha = reduceTransparency ? 0.05 : 0.14 + level * 0.18
            let glow = Gradient(colors: [
                Color(red: 1, green: hot ? 0.51 : 0.82, blue: hot ? 0.16 : 0.75).opacity(glowAlpha),
                .clear,
            ])
            ctx.fill(Path(ellipseIn: CGRect(x: cx - radius * 1.35, y: cy - radius * 1.35, width: radius * 2.7, height: radius * 2.7)),
                     with: .radialGradient(glow, center: CGPoint(x: cx, y: cy), startRadius: radius * 0.8, endRadius: radius * 1.35))

            ctx.save()
            ctx.clip(Path(ellipseIn: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)))
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(IQ.discFill))

            let palette: [(Double, Double, Double)] = hot
                ? [(1, 0.48, 0.11), (1, 0.70, 0.36), (0.81, 0.24, 0.08), (1, 0.84, 0.66), (0.55, 0.25, 0.16)]
                : [(0.7, 0.55, 0.42), (0.85, 0.62, 0.42), (0.55, 0.38, 0.3), (0.9, 0.72, 0.55), (0.5, 0.38, 0.28)]
            for i in 0..<5 {
                let a = time * (0.22 + Double(i) * 0.07) + Double(i) * 1.9
                let rr = radius * (0.5 + 0.16 * sin(time * 0.5 + Double(i)))
                let x = cx + cos(a) * rr
                let y = cy + sin(a * 1.15) * rr * 0.8 + radius * 0.06
                let z = radius * (0.66 + level * 0.34)
                let c = palette[i]
                let alpha = (hot ? 0.32 : 0.20) + level * 0.16
                let grad = Gradient(colors: [
                    Color(red: c.0, green: c.1, blue: c.2).opacity(reduceTransparency ? alpha * 0.5 : alpha),
                    .clear,
                ])
                ctx.fill(Path(ellipseIn: CGRect(x: x - z, y: y - z, width: z * 2, height: z * 2)),
                         with: .radialGradient(grad, center: CGPoint(x: x, y: y), startRadius: 0, endRadius: z))
            }
            // Soft rim light at the bottom of the disc (matte, not a highlight streak).
            let rim = Gradient(colors: [
                .clear,
                Color(red: 1, green: hot ? 0.59 : 0.84, blue: hot ? 0.25 : 0.72).opacity(hot ? 0.34 : 0.18),
            ])
            ctx.fill(Path(ellipseIn: CGRect(x: cx - radius * 1.02, y: cy - radius * 1.02, width: radius * 2.04, height: radius * 2.04)),
                     with: .radialGradient(rim, center: CGPoint(x: cx, y: cy + radius * 0.06), startRadius: radius * 0.62, endRadius: radius * 1.02))
            ctx.restore()
        }
        .accessibilityHidden(true)
    }
}

/// Play triangle drawn over a finished circle, thick and rounded like the mockup.
struct PlayGlyph: View {
    var size: CGFloat = 60
    var body: some View {
        Canvas { ctx, bounds in
            let w = bounds.width, h = bounds.height
            var p = Path()
            p.move(to: CGPoint(x: w * 0.32, y: h * 0.22))
            p.addLine(to: CGPoint(x: w * 0.32, y: h * 0.78))
            p.addLine(to: CGPoint(x: w * 0.78, y: h * 0.5))
            p.closeSubpath()
            ctx.fill(p, with: .color(IQ.cream))
            ctx.stroke(p, with: .color(IQ.cream), style: StrokeStyle(lineWidth: 10, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
