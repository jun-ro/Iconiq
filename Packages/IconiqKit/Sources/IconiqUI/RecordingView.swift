import SwiftUI
import IconiqCore

enum SheetKind: Equatable { case none, voice, notes }

struct TopBarView: View {
    var leftSystem: String?
    var leftLabel: String?
    var onLeft: (() -> Void)?
    var title: String
    var subtitle: String = ""
    var rightSystem: String?
    var rightLabel: String?
    var onRight: (() -> Void)?

    var body: some View {
        HStack(alignment: .center) {
            if let leftSystem, let onLeft {
                Button(action: onLeft) { ThickIcon(systemName: leftSystem).iqIconButton() }
                    .buttonStyle(.plain).accessibilityLabel(leftLabel ?? "")
            } else { Spacer().frame(width: 42, height: 42) }

            VStack(spacing: 0) {
                Text(title).font(.system(.headline, design: .rounded, weight: .bold)).foregroundStyle(IQ.cream).lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle).font(IQ.captionBold).foregroundStyle(IQ.muted).monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity)

            if let rightSystem, let onRight {
                Button(action: onRight) { ThickIcon(systemName: rightSystem).iqIconButton() }
                    .buttonStyle(.plain).accessibilityLabel(rightLabel ?? "")
            } else { Spacer().frame(width: 42, height: 42) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

/// Idle + live recording screen: circle on top, lyric text, liquid controls, ASCII at the bottom.
struct RecordingView: View {
    var app: any AppControlling
    var stable: Bool
    var initialSheet: SheetKind = .none
    var onOpenSessions: () -> Void
    var onOpenSettings: () -> Void
    var onFinished: (UUID?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    @State private var sheet: SheetKind = .none
    @State private var follow = ScrollFollowState()
    @State private var startError: String? = nil
    @State private var finishing = false
    @State private var nemotronState: ModelState? = nil
    @State private var downloadDismissed = false

    private var live: (any LiveSessionControlling)? { app.live }

    var body: some View {
        ZStack(alignment: .bottom) {
            IQ.bg.ignoresSafeArea()

            if let live {
                liveBody(live)
            } else {
                idleBody
            }

            if sheet != .none {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { sheet = .none }
                sheetView
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom))
            }
        }
        .onAppear { if sheet == .none { sheet = initialSheet } }
        .animation(reduceMotion ? nil : IQ.fade, value: sheet)
        .task {
            for await update in await app.models.updates(for: .nemotronSpeech) { nemotronState = update }
            nemotronState = await app.models.state(of: .nemotronSpeech)
        }
    }

    // MARK: Idle

    private var idleBody: some View {
        VStack(spacing: 0) {
            TopBarView(leftSystem: "line.3.horizontal", leftLabel: "Sessions", onLeft: onOpenSessions,
                       title: "Iconiq", rightSystem: "gearshape", rightLabel: "Settings", onRight: onOpenSettings)
            Spacer().frame(height: 22)
            circleButton(level: 0.08, hot: false, size: circleSize, action: nil)
            Spacer().frame(height: 20)
            VStack(alignment: .leading, spacing: 7) {
                Text("Put your phone down.").font(IQ.liveText).foregroundStyle(IQ.cream.opacity(0.38))
                Text("Just listen.").font(IQ.liveText).foregroundStyle(IQ.cream)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            downloadPrompt
            if let message = startError {
                banner(message) { startError = nil }
            }
            Spacer(minLength: 8)
            LiquidControls(mode: .idle, level: 0, time: stableTime, stable: stable, initialSplit: 0,
                           onFinish: {}, onTogglePause: {}, onNotes: {},
                           onStart: { startTapped() })
                .padding(.horizontal, 8)
        }
    }

    // MARK: Live

    @ViewBuilder
    private func liveBody(_ live: any LiveSessionControlling) -> some View {
        let isLive = live.status == .recording
        let isPaused = live.status == .paused
        let focusedName = focusedSpeakerName(live)
        let focusedSpeaking = isLive && live.activeSlot != nil && live.activeSlot == live.meta.focusedSlot
        let mode: LiquidControls.Mode = isPaused ? .paused : .live
        let heat = focusedSpeaking ? 1.0 : 0.0

        ZStack(alignment: .bottom) {
            if isLive || isPaused {
                timelineView(live: live, heat: heat, mode: mode)
            }
            VStack(spacing: 0) {
                TopBarView(leftSystem: "line.3.horizontal", leftLabel: "Sessions", onLeft: onOpenSessions,
                           title: live.meta.title,
                           subtitle: isPaused ? "Paused \(IQFormat.clock(live.elapsed))" : IQFormat.clock(live.elapsed),
                           rightSystem: "gearshape", rightLabel: "Settings", onRight: onOpenSettings)
                Spacer().frame(height: 14)
                circleButton(level: Double(live.level), hot: focusedSpeaking || (live.meta.focusedSlot != nil && isUsingFocus(live)), size: circleSize, action: { sheet = .voice })
                    .accessibilityLabel("Choose voice")
                Spacer().frame(height: 12)
                HStack {
                    Spacer()
                    Button { sheet = .voice } label: {
                        Text(focusedName)
                            .font(IQ.captionBold)
                            .padding(.horizontal, 16).padding(.vertical, 7)
                            .background(focusedSpeaking ? IQ.orange : IQ.chipFill, in: Capsule())
                            .foregroundStyle(focusedSpeaking ? IQ.orangeDark : IQ.cream)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Following \(focusedName). Choose voice.")
                    Spacer()
                }
                .frame(height: 32)

                statusBanner(live)

                LiveTranscriptView(segments: live.segments, hiddenWords: live.hiddenWords,
                                   partialText: isLive ? live.partialText : "",
                                   focusedSlot: live.meta.focusedSlot, follow: $follow, live: isLive)
                    .frame(height: transcriptHeight)

                suggestionCard(live)

                Spacer(minLength: 0)
                LiquidControls(mode: mode, level: Double(live.level), time: stableTime, stable: stable,
                               initialSplit: stable ? 1 : 0,
                               onFinish: { finishTapped(live) },
                               onTogglePause: { togglePause(live) },
                               onNotes: { sheet = .notes },
                               onStart: {})
                    .padding(.horizontal, 8)
            }
        }
    }

    @ViewBuilder
    private func timelineView(live: any LiveSessionControlling, heat: Double, mode: LiquidControls.Mode) -> some View {
        if stable || reduceMotion || scenePhase != .active {
            ASCIIVisualizer(level: Double(live.level), heat: heat, time: stableTime, split: mode == .idle ? 0 : 1)
                .frame(height: 200)
                .frame(maxHeight: .infinity, alignment: .bottom)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scenePhase != .active)) { context in
                ASCIIVisualizer(level: Double(live.level), heat: heat, time: context.date.timeIntervalSinceReferenceDate, split: 1)
                    .frame(height: 200)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }

    // MARK: Nemotron download prompt (372pt-reference layout: iPhone 14 Pro, 393x852)

    private var modelMissing: Bool {
        guard app.preferredEngine == .nemotron, let state = nemotronState else { return false }
        if case .installed = state { return false }
        return true
    }

    @ViewBuilder
    private var downloadPrompt: some View {
        if modelMissing, !downloadDismissed, let state = nemotronState {
            VStack(alignment: .leading, spacing: 8) {
                Text("Speech model").font(IQ.rowTitle).foregroundStyle(IQ.cream)
                switch state {
                case .downloading(let fraction):
                    Text("Downloading over Wi-Fi — about 600 MB. You can start now: audio is recorded straight away and turned into text once the model is ready.")
                        .font(IQ.caption).foregroundStyle(IQ.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    ProgressView(value: min(max(fraction, 0), 1)).tint(IQ.orange)
                    HStack(spacing: 10) {
                        Text("\(Int(fraction * 100))%").font(IQ.captionBold).foregroundStyle(IQ.softInk)
                        Spacer()
                        Button("Cancel") { Task { await app.models.cancel(.nemotronSpeech) } }
                            .font(IQ.captionBold).foregroundStyle(IQ.orange)
                    }
                case .failed(let message):
                    Text(message.isEmpty ? "The speech model download failed. Your recording still works — audio is saved and turned into text when the model is ready." : message)
                        .font(IQ.caption).foregroundStyle(IQ.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Download over Wi-Fi") { Task { await app.models.install(.nemotronSpeech, allowCellular: false) } }
                            .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                            .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
                        Button("Later") { downloadDismissed = true }
                            .font(IQ.captionBold).foregroundStyle(IQ.muted)
                    }
                case .unavailable(let reason):
                    Text(reason).font(IQ.caption).foregroundStyle(IQ.muted)
                default:
                    Text("Download once over Wi-Fi — about 600 MB for accurate lecture speech. You can start now: audio is recorded straight away and turned into text once the model is ready.")
                        .font(IQ.caption).foregroundStyle(IQ.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Download over Wi-Fi") { Task { await app.models.install(.nemotronSpeech, allowCellular: false) } }
                            .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                            .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
                        Button("Not now") { downloadDismissed = true }
                            .font(IQ.captionBold).foregroundStyle(IQ.muted)
                    }
                }
            }
            .padding(14)
            .background(IQ.raised, in: RoundedRectangle(cornerRadius: IQ.radiusCard, style: .continuous))
            .padding(.horizontal, 24).padding(.top, 12)
            .accessibilityElement(children: .contain)
        }
    }

    // MARK: Pieces

    private var circleSize: CGFloat {
        let base: CGFloat = dynamicTypeSize.isAccessibilitySize ? 196 : 236
        return min(base, UIScreen.main.bounds.width * 0.62)
    }
    private var transcriptHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? 150 : 138 }
    private var stableTime: Double { 8.4 }

    @ViewBuilder
    private func circleButton(level: Double, hot: Bool, size: CGFloat, action: (() -> Void)?) -> some View {
        let animated = LevelCircle(level: level, hot: hot, stable: stable, reduceMotion: reduceMotion,
                                   reduceTransparency: reduceTransparency, size: size)
        if let action {
            Button(action: action) { animated }
                .buttonStyle(.plain)
        } else {
            animated
        }
    }

    @ViewBuilder
    private func banner(_ message: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(message).font(IQ.captionBold).foregroundStyle(IQ.softInk)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("OK", action: action).font(IQ.captionBold).foregroundStyle(IQ.orange)
        }
        .padding(12)
        .background(IQ.raised, in: RoundedRectangle(cornerRadius: IQ.radiusCard, style: .continuous))
        .padding(.horizontal, 16).padding(.top, 8)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func statusBanner(_ live: any LiveSessionControlling) -> some View {
        let message: String? = {
            switch live.status {
            case .preparing: return "Getting ready…"
            case .interrupted: return "Paused by a call or another app. Tap the centre button to resume."
            case .failed(let m): return m.isEmpty ? "Recording stopped. Tap the centre button to start again." : m
            case .finishing: return "Finishing…"
            case .recording, .paused:
                if modelMissing { return "Recording audio now. Text will appear once the speech model is ready." }
                return PlainError.notesStatus(live.notesStatus)
            }
        }()
        if let message {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill").font(.system(size: 15, weight: .bold)).foregroundStyle(IQ.orange)
                Text(message).font(IQ.captionBold).foregroundStyle(IQ.softInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(IQ.raised, in: Capsule())
            .padding(.top, 6)
            .accessibilityLabel(message)
        }
    }

    @ViewBuilder
    private func suggestionCard(_ live: any LiveSessionControlling) -> some View {
        if let suggestion = live.suggestion {
            VStack(alignment: .leading, spacing: 8) {
                Text("This sounds like \(suggestion.voice.name).")
                    .font(IQ.bodyBold).foregroundStyle(IQ.cream)
                HStack(spacing: 10) {
                    Button("Use this voice") { live.answerSuggestion(accept: true) }
                        .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                        .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
                    Button("Not now") { live.answerSuggestion(accept: false) }
                        .font(IQ.captionBold).foregroundStyle(IQ.muted)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(IQ.raised, in: RoundedRectangle(cornerRadius: IQ.radiusCard, style: .continuous))
            .padding(.horizontal, 24)
            .accessibilityElement(children: .contain)
        }
    }

    // MARK: Sheets

    @ViewBuilder
    private var sheetView: some View {
        VStack {
            Spacer()
            if let live {
                if sheet == .voice {
                    SheetShell(onClose: { sheet = .none }) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Follow a voice").font(IQ.sheetTitle).foregroundStyle(IQ.cream)
                            Text("The full transcript is always kept.").font(IQ.caption).foregroundStyle(IQ.muted)
                            voiceRows(live)
                        }
                    }
                } else if sheet == .notes {
                    SheetShell(onClose: { sheet = .none }) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Live notes").font(IQ.sheetTitle).foregroundStyle(IQ.cream)
                                Spacer()
                                Text("1 min ago").font(IQ.caption).foregroundStyle(IQ.muted)
                            }
                            if let msg = PlainError.notesStatus(live.notesStatus) {
                                Text(msg).font(IQ.captionBold).foregroundStyle(IQ.orange)
                            }
                            ScrollView(.vertical, showsIndicators: false) {
                                NotesContentView(notes: live.notes,
                                                 segmentStarts: Dictionary(uniqueKeysWithValues: live.segments.map { ($0.id, $0.start) }))
                            }
                            .frame(maxHeight: 240)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func voiceRows(_ live: any LiveSessionControlling) -> some View {
        let focused = live.meta.focusedSlot
        Button { live.focus(on: nil); sheet = .none } label: {
            IQRow(selected: focused == nil) {
                IQAvatar(text: "All", selected: focused == nil)
                IQRowText(title: "Everyone", selected: focused == nil)
            }
        }.buttonStyle(.plain).accessibilityLabel("Everyone")
        ForEach(live.meta.speakers) { speaker in
            Button { live.focus(on: speaker.slot); sheet = .none } label: {
                IQRow(selected: focused == speaker.slot) {
                    IQAvatar(text: initials(speaker.displayName), selected: focused == speaker.slot)
                    IQRowText(title: speaker.displayName,
                              message: speaker.heardSeconds > 0 ? "Heard \(IQFormat.durationWords(speaker.heardSeconds))" : nil,
                              selected: focused == speaker.slot)
                }
            }.buttonStyle(.plain)
            .accessibilityLabel(speaker.displayName)
        }
        if live.meta.speakers.isEmpty {
            Text("Voices appear here while the lecture runs.").font(IQ.caption).foregroundStyle(IQ.muted)
        }
    }

    // MARK: Actions

    private func startTapped() {
        startError = nil
        Task {
            do { try await app.startSession() }
            catch { startError = PlainError.text(error) }
        }
    }

    private func togglePause(_ live: any LiveSessionControlling) {
        switch live.status {
        case .recording: live.pause()
        case .paused, .interrupted: live.resume()
        case .failed: Task { do { try await app.startSession() } catch { startError = PlainError.text(error) } }
        default: break
        }
    }

    private func finishTapped(_ live: any LiveSessionControlling) {
        guard !finishing else { return }
        finishing = true
        sheet = .none
        Task {
            await live.finish()
            finishing = false
            onFinished(app.sessions.first?.id)
        }
    }

    private func focusedSpeakerName(_ live: any LiveSessionControlling) -> String {
        guard let slot = live.meta.focusedSlot else { return "Everyone" }
        return live.meta.speakers.first { $0.slot == slot }?.displayName ?? "Speaker \(slot + 1)"
    }

    private func isUsingFocus(_ live: any LiveSessionControlling) -> Bool { live.speakerFocus == .active }
    private func initials(_ name: String) -> String {
        let parts = name.split(separator: " ")
        if parts.count >= 2 { return String(parts[0].first ?? "?") + String(parts[1].first ?? "?") }
        if let first = name.first { return String(first) }
        return "?"
    }
}

/// Circle whose internal rotation follows level; freezes for demo / Reduce Motion.
private struct LevelCircle: View {
    var level: Double
    var hot: Bool
    var stable: Bool
    var reduceMotion: Bool
    var reduceTransparency: Bool
    var size: CGFloat = 236

    var body: some View {
        if stable || reduceMotion {
            CircleView(level: level, hot: hot, time: 8.4, reduceTransparency: reduceTransparency)
                .frame(width: size, height: size)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                CircleView(level: level, hot: hot, time: context.date.timeIntervalSinceReferenceDate,
                           reduceTransparency: reduceTransparency)
                    .frame(width: size, height: size)
            }
        }
    }
}

extension DynamicTypeSize {
    var isAccessibilitySize: Bool { self >= .accessibility1 }
}
