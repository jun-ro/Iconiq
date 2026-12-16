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
    @State private var finishedHold = false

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
            let scale = geo.size.width / 318
            let cx = geo.size.width / 2
            let cy = geo.size.height * 0.53
            let sep = 92 * scale

            ZStack {
                LiquidSurface(mode: mode, level: level, time: time, frozen: frozen,
                              hold: hold.progress, split: split, dip: dip)
                    .accessibilityHidden(true)

                // Hit areas stay still, so a finger never slides off a moving drop.
                if isLiveLike {
                    Color.clear
                        .frame(width: 72 * scale, height: 72 * scale)
                        .contentShape(Circle())
                        .gesture(holdGesture())
                        .accessibilityElement()
                        .accessibilityLabel("Finish")
                        .accessibilityHint("Press and hold to finish the session.")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { finishNow() }
                        .position(x: cx - sep, y: cy)

                    tapArea("Notes", size: 72 * scale, action: onNotes)
                        .position(x: cx + sep, y: cy)

                    tapArea(mode == .paused ? "Resume" : "Pause", size: 96 * scale, action: onTogglePause)
                        .position(x: cx, y: cy)
                } else {
                    tapArea("Start", size: 96 * scale, action: onStart)
                        .position(x: cx, y: cy)
                }
            }
        }
        .frame(height: 190)
        .onAppear { setSplit() }
        .onChange(of: mode) { _, newMode in
            setSplit()
            if newMode == .idle { hold.reset() }
        }
        .onDisappear { holdTask?.cancel() }
    }

    private func setSplit() {
        withAnimation(frozen ? nil : IQ.splitSpring) { split = isLiveLike ? 1 : 0 }
    }

    private func tapArea(_ label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button { tapFeedback(); action() } label: {
            Color.clear.frame(width: size, height: size).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: Gestures + haptics

    private func holdGesture() -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                // The finger is still down for a moment after a full hold.
                if !hold.isHolding, !finishedHold { beginHold() }
            }
            .onEnded { _ in
                if finishedHold { finishedHold = false } else { endHold() }
            }
    }

    private func beginHold() {
        let start = ProcessInfo.processInfo.systemUptime
        hold.begin()
        impact(.medium)
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            var last = start
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                let now = ProcessInfo.processInfo.systemUptime
                let dt = now - last
                last = now
                switch hold.update(dt: dt) {
                case .finished:
                    impact(.heavy)
                    finishedHold = true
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
        default:
            impact(.light) // cancelled: drops spring back apart via progress decay in the task below
            decayHold()
        }
    }

    private func decayHold() {
        holdTask = Task { @MainActor in
            var last = Date()
            while hold.progress > 0 && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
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

/// Draws the drops. `Animatable`, because a `Canvas` does not animate state by
/// itself: without it the drops would jump apart instead of stretching.
private struct LiquidSurface: View, Animatable {
    var mode: LiquidControls.Mode
    var level: Double
    var time: Double
    var frozen: Bool
    var hold: Double
    var split: Double
    var dip: Double

    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(split, dip) }
        set { split = newValue.first; dip = newValue.second }
    }

    private var isLiveLike: Bool { mode != .idle }

    var body: some View {
        GeometryReader { geo in
            let scale = geo.size.width / 318
            let cx = geo.size.width / 2
            let cy = geo.size.height * 0.53
            let moving = !frozen && mode == .live
            // Holding pulls the drops back together.
            let open = split * (1 - hold * 0.95)
            let sep = 92 * open * scale
            let bob = moving ? (sin(time * 1.7) * 4 + level * 5) * scale : 0
            let leftX = cx - sep + bob * 0.8 + dip * 14 * scale
            let rightX = cx + sep - bob
            let leftY = cy + (2 + (moving ? sin(time * 1.3 - 2) * 3 : 0)) * scale
            let rightY = cy + (2 + (moving ? sin(time * 1.3 + 2) * 3 : 0)) * scale

            ZStack {
                LinearGradient(colors: mode == .paused ? [IQ.coolTop, IQ.coolBottom] : [IQ.dropTop, IQ.dropBottom],
                               startPoint: .top, endPoint: .bottom)
                    .mask {
                        Canvas { ctx, _ in
                            ctx.addFilter(.alphaThreshold(min: 0.5))
                            ctx.addFilter(.blur(radius: 7 * scale))
                            ctx.drawLayer { layer in
                                let wobble: Double = mode == .paused ? 0.004 : (frozen ? 0.03 : min(0.028 + level * 0.075, 0.1))
                                let centreR = (43 + (mode == .live ? level * 3 : 0) + hold * 17) * scale
                                layer.fill(blobPath(cx: cx, cy: cy, r: centreR, wobble: wobble, phase: 0), with: .color(.white))
                                if isLiveLike {
                                    let sideR = 29 * max(0.5, min(1, 0.5 + open * 0.5)) * scale
                                    layer.fill(blobPath(cx: leftX, cy: leftY, r: sideR, wobble: wobble * 1.3, phase: -2), with: .color(.white))
                                    layer.fill(blobPath(cx: rightX, cy: rightY, r: sideR, wobble: wobble * 1.3, phase: 2), with: .color(.white))
                                }
                            }
                        }
                    }

                Canvas { ctx, _ in
                    drawIcons(ctx: ctx, cx: cx, cy: cy, left: CGPoint(x: leftX, y: leftY),
                              right: CGPoint(x: rightX, y: rightY), open: open, scale: scale)
                }

                if !isLiveLike {
                    Text("Start")
                        .font(.system(size: 20 * scale, weight: .heavy, design: .rounded))
                        .foregroundStyle(IQ.orangeDark)
                        .position(x: cx, y: cy)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func blobPath(cx: Double, cy: Double, r: Double, wobble: Double, phase: Double) -> Path {
        var path = Path()
        let steps = 36
        for i in 0...steps {
            let a = Double(i) / Double(steps) * 2 * .pi
            let waves = 0.5 * sin(a * 3 + time * 2.3 + phase)
                + 0.3 * sin(a * 5 - time * 3.1 + phase * 2)
                + 0.35 * sin(a * 2 - time * 1.4)
            let rr = r * (1 + wobble * waves)
            let point = CGPoint(x: cx + cos(a) * rr, y: cy + sin(a) * rr)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }

    private func drawIcons(ctx: GraphicsContext, cx: Double, cy: Double, left: CGPoint, right: CGPoint, open: Double, scale: Double) {
        guard isLiveLike else { return }
        var g = ctx
        let dark = IQ.orangeDark
        func line(_ points: [CGPoint], width: Double) {
            var path = Path()
            path.addLines(points)
            g.stroke(path, with: .color(dark), style: StrokeStyle(lineWidth: width * scale, lineCap: .round, lineJoin: .round))
        }

        g.opacity = max(0, 1 - hold * 2.5)
        if mode == .paused {
            var triangle = Path()
            triangle.addLines([
                CGPoint(x: cx - 8 * scale, y: cy - 13 * scale),
                CGPoint(x: cx - 8 * scale, y: cy + 13 * scale),
                CGPoint(x: cx + 13 * scale, y: cy),
            ])
            triangle.closeSubpath()
            g.fill(triangle, with: .color(dark))
            g.stroke(triangle, with: .color(dark), style: StrokeStyle(lineWidth: 8 * scale, lineCap: .round, lineJoin: .round))
        } else {
            let heights = [26 + level * 12, 26 + level * 12 * abs(sin(time * 9))]
            for (index, height) in heights.enumerated() {
                let x = cx + (index == 0 ? -15 : 4) * scale
                let bar = CGRect(x: x, y: cy - height * scale / 2, width: 11 * scale, height: height * scale)
                g.fill(Path(roundedRect: bar, cornerRadius: 5.5 * scale), with: .color(dark))
            }
        }

        g.opacity = max(0, min(1, open * 2.6 - 1.6))
        line([CGPoint(x: left.x - 10 * scale, y: left.y),
              CGPoint(x: left.x - 3 * scale, y: left.y + 8 * scale),
              CGPoint(x: left.x + 10 * scale, y: left.y - 7 * scale)], width: 6)

        // Note lines write themselves, then start again.
        let written = mode == .live && !frozen ? (time * 0.5).truncatingRemainder(dividingBy: 1) : 1
        for (index, length) in [20.0, 20, 12].enumerated() {
            let part = max(0, min(1, written * 3.4 - Double(index)))
            guard part > 0 else { continue }
            let y = right.y + (Double(index) * 9 - 9) * scale
            let x = right.x - 10 * scale
            line([CGPoint(x: x, y: y), CGPoint(x: x + max(0.1, part * length) * scale, y: y)], width: 4.6)
        }

        if hold > 0.3 {
            g.opacity = (hold - 0.3) / 0.7
            line([CGPoint(x: cx - 14 * scale, y: cy + 1),
                  CGPoint(x: cx - 4 * scale, y: cy + 12 * scale),
                  CGPoint(x: cx + 15 * scale, y: cy - 11 * scale)], width: 9)
        }
    }
}

/// Microphone levels arrive about 10 times a second. This glides between them.
@MainActor
final class LevelSmoother {
    private var value = 0.0
    private var lastTime: Double?

    func value(toward target: Double, at time: Double) -> Double {
        let step = lastTime.map { max(0, time - $0) } ?? 1
        lastTime = time
        value += (target - value) * (1 - exp(-step * 14))
        return value
    }
}
