import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// One liquid control: a single Start blob that splits into three drops while live.
/// Left drop = hold to finish (pulls together; letting go early cancels; a quick tap dips it as a hint).
/// Centre = pause/resume (tap). Right = notes (tap). Icons only; VoiceOver gets normal actions.
struct LiquidControls: View {
    enum Mode { case idle, live, paused }

    var mode: Mode
    var level: Double
    var time: Double
    var stable: Bool                       // demo / reduce-motion: no pulsing
    var initialSplit: Double = 0
    var onFinish: () -> Void
    var onTogglePause: () -> Void
    var onNotes: () -> Void
    var onStart: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var split: Double
    @State private var hold = HoldController()
    @State private var dip: Double = 0            // quick-tap dip of the left drop toward centre
    @State private var holdTask: Task<Void, Never>?

    init(mode: Mode, level: Double, time: Double, stable: Bool, initialSplit: Double = 0,
         onFinish: @escaping () -> Void, onTogglePause: @escaping () -> Void,
         onNotes: @escaping () -> Void, onStart: @escaping () -> Void) {
        self.mode = mode; self.level = level; self.time = time; self.stable = stable
        self.initialSplit = initialSplit
        self.onFinish = onFinish; self.onTogglePause = onTogglePause
        self.onNotes = onNotes; self.onStart = onStart
        _split = State(initialValue: initialSplit)
    }

    private var isLiveLike: Bool { mode != .idle }
    private var frozen: Bool { stable || reduceMotion }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let scale = w / 318
            let cx = w / 2
            let cy = h * 0.53
            let sep = 92 * split * scale
            let bob = (!frozen && mode == .live) ? sin(time * 1.7) * 4 * scale + level * 5 * scale : 0
            let leftX = cx - sep + bob * 0.8 - dip * 14 * scale
            let rightX = cx + sep - bob
            let sideY = cy + 2 * scale + (mode == .live && !frozen ? sin(time * 1.3 + 2) * 3 * scale : 0)
            let leftY = cy + 2 * scale + (mode == .live && !frozen ? sin(time * 1.3 - 2) * 3 * scale : 0)

            ZStack {
                // Gooey blobs: white metaballs in a filtered Canvas layer used as a mask
                // over a matte orange/grey gradient (mockup SVG goo filter).
                LinearGradient(colors: mode == .paused ? [IQ.coolTop, IQ.coolBottom] : [IQ.dropTop, IQ.dropBottom],
                               startPoint: .top, endPoint: .bottom)
                    .mask {
                        Canvas { ctx, size in
                            ctx.addFilter(.alphaThreshold(min: 0.5))
                            ctx.addFilter(.blur(radius: 7 * scale))
                            ctx.drawLayer { layer in
                                let wobble: Double = mode == .paused ? 0.004 : (frozen ? 0.012 : min(0.028 + level * 0.075, 0.1))
                                let centreR = (43 + (mode == .live ? level * 3 : 0) + hold.progress * 17) * scale
                                layer.fill(blobPath(cx: cx, cy: cy, r: centreR, wobble: wobble, t: time, phase: 0, scale: scale), with: .color(.white))
                                if isLiveLike {
                                    let sideR = 29 * min(1, 0.5 + split * 0.5) * scale
                                    layer.fill(blobPath(cx: leftX, cy: leftY, r: sideR, wobble: wobble * 1.3, t: time, phase: -2, scale: scale), with: .color(.white))
                                    layer.fill(blobPath(cx: rightX, cy: sideY, r: sideR, wobble: wobble * 1.3, t: time, phase: 2, scale: scale), with: .color(.white))
                                }
                            }
                        }
                    }

                // Icons (unblurred, on top).
                Canvas { ctx, size in
                    drawIcons(ctx: ctx, size: size, cx: cx, cy: cy, leftX: leftX, leftY: leftY, rightX: rightX, rightY: sideY, scale: scale)
                }

                if !isLiveLike {
                    Text("Start")
                        .font(.system(size: 20 * scale, weight: .heavy, design: .rounded))
                        .foregroundStyle(IQ.orangeDark)
                        .position(x: cx, y: cy + 2)
                        .accessibilityHidden(true)
                }

                // Hit areas (at least 44pt, following the drops).
                if isLiveLike {
                    // Left: hold to finish.
                    Color.clear
                        .frame(width: 68 * scale, height: 68 * scale)
                        .contentShape(Circle())
                        .position(x: leftX, y: leftY)
                        .gesture(holdGesture())
                        .accessibilityLabel("Hold to finish")
                        .accessibilityHint("Press and hold, or use the Finish action.")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction(named: Text("Finish")) { finishNow() }

                    // Right: notes.
                    Button { tapFeedback(); onNotes() } label: {
                        Color.clear.frame(width: 68 * scale, height: 68 * scale).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .position(x: rightX, y: sideY)
                    .accessibilityLabel("Notes")

                    // Centre: pause / resume.
                    Button { tapFeedback(); onTogglePause() } label: {
                        Color.clear.frame(width: 96 * scale, height: 96 * scale).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .position(x: cx, y: cy)
                    .accessibilityLabel(mode == .paused ? "Resume" : "Pause")
                    .accessibilityAction(named: Text("Finish")) { finishNow() }
                } else {
                    Button { tapFeedback(); onStart() } label: {
                        Color.clear.frame(width: 96 * scale, height: 96 * scale).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .position(x: cx, y: cy)
                    .accessibilityLabel("Start")
                }
            }
        }
        .frame(height: 190)
        .onAppear {
            if !stable { split = isLiveLike ? 1 : 0 }
        }
        .onChange(of: mode) { _, newMode in
            withAnimation(frozen ? nil : IQ.splitSpring) { split = (newMode != .idle) ? 1 : 0 }
            if newMode == .idle { hold.reset() }
        }
        .onDisappear { holdTask?.cancel() }
    }

    // MARK: Drawing helpers

    private func blobPath(cx: Double, cy: Double, r: Double, wobble: Double, t: Double, phase: Double, scale: Double) -> Path {
        var path = Path()
        let steps = 36
        for i in 0...steps {
            let a = Double(i) / Double(steps) * 2 * .pi
            let rr = r * (1 + wobble * (0.5 * sin(a * 3 + t * 2.3 + phase) + 0.3 * sin(a * 5 - t * 3.1 + phase * 2) + 0.35 * sin(a * 2 - t * 1.4)))
            let point = CGPoint(x: cx + cos(a) * rr, y: cy + sin(a) * rr)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }

    private func drawIcons(ctx: GraphicsContext, size: CGSize, cx: Double, cy: Double, leftX: Double, leftY: Double, rightX: Double, rightY: Double, scale: Double) {
        var g = ctx
        let dark = IQ.orangeDark
        let iconOpacity = max(0, min(1, split * 2.6 - 1.6))
        guard isLiveLike else { return }

        if mode == .paused {
            var tri = Path()
            tri.move(to: CGPoint(x: cx - 8 * scale, y: cy - 13 * scale))
            tri.addLine(to: CGPoint(x: cx - 8 * scale, y: cy + 13 * scale))
            tri.addLine(to: CGPoint(x: cx + 13 * scale, y: cy))
            tri.closeSubpath()
            g.fill(tri, with: .color(dark))
            g.stroke(tri, with: .color(dark), style: StrokeStyle(lineWidth: 8 * scale, lineCap: .round, lineJoin: .round))
        } else {
            let b1 = (26 + level * 12) * scale
            let b2 = (26 + level * 12 * abs(sin(time * 9))) * scale
            g.opacity = max(0, 1 - hold.progress * 2.5)
            g.fill(Path(roundedRect: CGRect(x: cx - 15 * scale, y: cy - b1 / 2, width: 11 * scale, height: b1), cornerSize: CGSize(width: 5.5 * scale, height: 5.5 * scale)), with: .color(dark))
            g.fill(Path(roundedRect: CGRect(x: cx + 4 * scale, y: cy - b2 / 2, width: 11 * scale, height: b2), cornerSize: CGSize(width: 5.5 * scale, height: 5.5 * scale)), with: .color(dark))
            g.opacity = 1
        }

        g.opacity = iconOpacity
        // Check on the left drop.
        var check = Path()
        check.move(to: CGPoint(x: leftX - 10 * scale, y: leftY))
        check.addLine(to: CGPoint(x: leftX - 3 * scale, y: leftY + 8 * scale))
        check.addLine(to: CGPoint(x: leftX + 10 * scale, y: leftY - 7 * scale))
        g.stroke(check, with: .color(dark), style: StrokeStyle(lineWidth: 6 * scale, lineCap: .round, lineJoin: .round))

        // Notes lines on the right drop (cycling lengths like the mockup).
        let q = mode == .live && !frozen ? (time * 0.5).truncatingRemainder(dividingBy: 1) : 1.0
        for i in 0..<3 {
            let base: Double = [20, 20, 12][i]
            let len = max(0.1, min(1, q * 3.4 - Double(i))) * base * scale
            let y = rightY + (-9 + Double(i) * 9) * scale
            g.stroke(Path { p in p.move(to: CGPoint(x: rightX - 10 * scale, y: y)); p.addLine(to: CGPoint(x: rightX - 10 * scale + len, y: y)) },
                       with: .color(dark), style: StrokeStyle(lineWidth: 4.6 * scale, lineCap: .round))
        }
        g.opacity = 1

        // Growing check in the centre as the hold completes.
        if hold.progress > 0.3 {
            g.opacity = (hold.progress - 0.3) / 0.7
            var big = Path()
            big.move(to: CGPoint(x: cx - 14 * scale, y: cy + 1))
            big.addLine(to: CGPoint(x: cx - 4 * scale, y: cy + 12 * scale))
            big.addLine(to: CGPoint(x: cx + 15 * scale, y: cy - 11 * scale))
            g.stroke(big, with: .color(dark), style: StrokeStyle(lineWidth: 9 * scale, lineCap: .round, lineJoin: .round))
            g.opacity = 1
        }
    }

    // MARK: Gestures + haptics

    private func holdGesture() -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in if !hold.isHolding { beginHold() } }
            .onEnded { _ in endHold() }
    }

    private func beginHold() {
        hold.begin()
        impact(.medium)
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                let now = Date()
                let dt = min(0.05, now.timeIntervalSince(last)); last = now
                switch hold.update(dt: dt) {
                case .finished:
                    impact(.heavy)
                    onFinish()
                    holdTask = nil
                    return
                default: break
                }
            }
        }
    }

    private func endHold() {
        holdTask?.cancel(); holdTask = nil
        switch hold.end() {
        case .quickTap:
            impact(.light)
            dip = 1
            withAnimation(frozen ? nil : IQ.splitSpring) { dip = 0 }
        case .finished:
            onFinish()
        default:
            impact(.light) // cancelled: drops spring back apart via progress decay in the task below
            decayHold()
        }
    }

    private func decayHold() {
        holdTask = Task { @MainActor in
            var last = Date()
            while hold.progress > 0 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                let now = Date()
                _ = hold.update(dt: min(0.05, now.timeIntervalSince(last))); last = now
            }
            holdTask = nil
        }
    }

    private func finishNow() { impact(.heavy); hold.reset(); onFinish() }
    private func tapFeedback() { impact(.light) }

    private func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        #if canImport(UIKit)
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare(); generator.impactOccurred()
        #endif
    }
}
