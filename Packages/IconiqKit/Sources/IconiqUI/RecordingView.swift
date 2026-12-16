import SwiftUI
import IconiqCore

enum SheetKind: Equatable { case none, voice, notes }

extension EnvironmentValues {
    @Entry var lessonActivity: LessonActivity? = nil
}

private struct LessonIndicator: View {
    let activity: LessonActivity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var label: String {
        switch activity {
        case .notes: return "Writing notes"
        case .planning: return "Planning video"
        case .video(let done, let total): return total > 0 ? "Video \(done)/\(total)" : "Making video"
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if case .video(let done, let total) = activity, done > 0, total > 0 {
                ZStack {
                    Circle().stroke(IQ.orange.opacity(0.22), lineWidth: 3)
                    Circle().trim(from: 0, to: min(1, CGFloat(done) / CGFloat(total)))
                        .stroke(IQ.orange, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: done)
                }
                .frame(width: 13, height: 13)
            } else {
                ProgressView().controlSize(.mini).tint(IQ.orange)
            }
            Text(label).font(IQ.captionBold).monospacedDigit().foregroundStyle(IQ.orange)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

struct TopBarView: View {
    @Environment(\.lessonActivity) private var activity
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
                HStack(spacing: 8) {
                    if !subtitle.isEmpty {
                        Text(subtitle).font(IQ.captionBold).foregroundStyle(IQ.muted).monospacedDigit()
                    }
                    if let activity { LessonIndicator(activity: activity) }
                }
                .lineLimit(1).minimumScaleFactor(0.8)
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
    var onFinished: (UUID) -> Void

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
    @State private var smoother = LevelSmoother()
    @State private var naming: SessionSpeaker? = nil
    @State private var nameText = ""
    @State private var voiceMessage: String? = nil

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
                    .transition(.opacity)
                    .zIndex(1)
                    .onTapGesture { sheet = .none }
                sheetView
                    .zIndex(2)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom))
            }
        }
        .onAppear { if sheet == .none { sheet = initialSheet } }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: sheet)
        .onChange(of: sheet) { _, current in
            voiceMessage = nil
            if current != .voice { (live as? LiveSession)?.cancelVoiceLock() }
        }
        .onDisappear { (live as? LiveSession)?.cancelVoiceLock() }
        .onChange(of: (live as? LiveSession)?.lockedVoice) { _, slot in
            guard sheet == .voice, let slot,
                  let speaker = live?.meta.speakers.first(where: { $0.slot == slot }) else { return }
            nameText = speaker.name ?? ""
            naming = speaker
            voiceMessage = "Voice added. Now following this speaker."
        }
        .alert("Name this voice", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }),
               presenting: naming) { speaker in
            TextField("Name", text: $nameText)
            Button("Save") { saveName(speaker.slot, remember: false) }
            Button("Save and remember") { saveName(speaker.slot, remember: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Remember keeps a voiceprint on this phone, so Iconiq can recognise this person next time.")
        }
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
            circleButton(session: nil, hot: false, size: circleSize, action: nil)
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
            animated { time in
                LiquidControls(mode: .idle, level: 0, time: time, stable: stable, initialSplit: 0,
                               onFinish: {}, onTogglePause: {}, onNotes: {},
                               onStart: { startTapped() })
            }
            .padding(.horizontal, 8)
        }
    }

    // MARK: Live

    @ViewBuilder
    private func liveBody(_ live: any LiveSessionControlling) -> some View {
        let isLive = live.status == .recording
        let isPaused = live.status == .paused
        let isStopped = isPaused || live.status == .interrupted || live.status.isFailure
        let focusedName = focusedSpeakerName(live)
        let focusedSpeaking = isLive && live.activeSlot != nil && live.activeSlot == live.meta.focusedSlot
        let mode: LiquidControls.Mode = isStopped ? .paused : .live
        let heat = focusedSpeaking ? 1.0 : 0.0

        ZStack(alignment: .bottom) {
            if isLive || isPaused {
                visualizer(live: live, heat: heat)
                    .transaction { $0.animation = nil }
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                RecordingHeader(live: live, sessions: onOpenSessions, settings: onOpenSettings)
                Spacer().frame(height: 14)
                circleButton(session: live, hot: focusedSpeaking || (live.meta.focusedSlot != nil && isUsingFocus(live)), size: circleSize, action: { sheet = .voice })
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
                    .frame(minHeight: 60, maxHeight: transcriptHeight)


                Spacer(minLength: 0)
                animated { time in
                    LiquidControls(mode: mode, level: shownLevel(live, at: time), time: time, stable: stable,
                                   initialSplit: stable ? 1 : 0,
                                   onFinish: { finishTapped(live) },
                                   onTogglePause: { togglePause(live) },
                                   onNotes: { sheet = .notes },
                                   onStart: {})
                }
                .padding(.horizontal, 8)
                .disabled(live.status == .finishing)
            }
        }
    }

    private func visualizer(live: any LiveSessionControlling, heat: Double) -> some View {
        GeometryReader { geo in
            let inset = geo.safeAreaInsets.bottom
            animated { time in
                ASCIIVisualizer(level: shownLevel(live, at: time), heat: heat, time: time, split: 1, bottomInset: inset)
            }
            .frame(height: 200 + inset)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: .bottom)
        }
    }

    /// Runs `content` at 30 frames per second, or once for demos and Reduce Motion.
    @ViewBuilder
    private func animated<Content: View>(@ViewBuilder _ content: @escaping (Double) -> Content) -> some View {
        if stable || reduceMotion {
            content(stableTime)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scenePhase != .active)) { context in
                content(context.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private func shownLevel(_ live: any LiveSessionControlling, at time: Double) -> Double {
        let level = Double(live.level)
        return stable || reduceMotion ? level : smoother.value(toward: level, at: time)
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
        let base: CGFloat = dynamicTypeSize.isAccessibilitySize ? 200 : 252
        return min(base, UIScreen.main.bounds.width * 0.64)
    }
    private var transcriptHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? 190 : 172 }
    private var stableTime: Double { 8.4 }

    @ViewBuilder
    private func circleButton(session: (any LiveSessionControlling)?, hot: Bool, size: CGFloat, action: (() -> Void)?) -> some View {
        let animated = LevelCircle(session: session, hot: hot, stable: stable, reduceMotion: reduceMotion,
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
            case .failed: return "Recording stopped. Everything so far is saved. Hold the tick to finish."
            case .finishing: return "Finishing…"
            case .recording, .paused:
                if modelMissing { return "Recording audio now. Text will appear once the speech model is ready." }
                // Notes update every minute or so. A banner each time would
                // make the text jump.
                return live.notesStatus == .updating ? nil : PlainError.notesStatus(live.notesStatus)
            }
        }()
        if let message {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill").font(.system(size: 15, weight: .bold)).foregroundStyle(IQ.orange)
                Text(message).font(IQ.captionBold).foregroundStyle(IQ.softInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(IQ.raised, in: RoundedRectangle(cornerRadius: IQ.radiusCard, style: .continuous))
            .padding(.horizontal, 24)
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
                    Button("Use this voice") {
                        live.answerSuggestion(accept: true)
                        live.focus(on: suggestion.slot)
                        sheet = .none
                    }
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
                            ViewThatFits(in: .vertical) {
                                VStack(alignment: .leading, spacing: 8) { voiceRows(live) }
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 8) { voiceRows(live) }
                                }
                            }
                        }
                    }
                } else if sheet == .notes {
                    SheetShell(onClose: { sheet = .none }) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Live notes").font(IQ.sheetTitle).foregroundStyle(IQ.cream)
                                Spacer()
                                if let covered = live.segments.last(where: { $0.id <= live.notes.coveredThrough }) {
                                    Text("Up to \(IQFormat.clock(covered.end))").font(IQ.caption).foregroundStyle(IQ.muted)
                                }
                            }
                            if let msg = PlainError.notesStatus(live.notesStatus) {
                                Text(msg).font(IQ.captionBold).foregroundStyle(IQ.orange)
                            }
                            ScrollView(.vertical, showsIndicators: false) {
                                NotesContentView(notes: live.notes,
                                                 segmentStarts: Dictionary(live.segments.map { ($0.id, $0.start) }, uniquingKeysWith: { first, _ in first }))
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
    private func addVoice(_ session: LiveSession) -> some View {
        if let progress = session.voiceLockProgress {
            IQRow {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Please let only this person speak.").font(IQ.rowTitle).foregroundStyle(IQ.cream)
                    ProgressView(value: progress).tint(IQ.orange).accessibilityLabel("Listening for one voice")
                    Text("Listening for three seconds of clear speech…").font(IQ.caption).foregroundStyle(IQ.muted)
                }
                Button("Cancel") { session.cancelVoiceLock() }
                    .font(IQ.captionBold).foregroundStyle(IQ.orange)
            }
        } else if session.canAddVoice {
            Button {
                voiceMessage = nil
                session.startVoiceLock()
            } label: {
                IQRow {
                    Label("Add new voice", systemImage: "person.badge.plus")
                        .font(IQ.rowTitle).foregroundStyle(IQ.orange)
                    Spacer()
                }
            }.buttonStyle(.plain)
        } else {
            Text(voiceHelp(session)).font(IQ.captionBold).foregroundStyle(IQ.muted)
        }
    }

    private func voiceHelp(_ session: LiveSession) -> String {
        if session.status != .recording { return "Resume recording to add a voice." }
        switch session.speakerFocus {
        case .off: return "Enable Voice focus in Settings before starting a lecture."
        case .failed: return "Voice focus is unavailable. Check the speaker model in Settings."
        case .suspended: return "Voice focus is paused while the phone cools."
        default: return "Getting voice focus ready…"
        }
    }

    @ViewBuilder
    private func voiceRows(_ live: any LiveSessionControlling) -> some View {
        let session = live as? LiveSession
        let speakers = live.meta.speakers.filter { session?.addedVoiceSlots.contains($0.slot) ?? true }
        let focused = live.meta.focusedSlot
        if let session { addVoice(session) }
        if session?.voiceLockProgress == nil {
            suggestionCard(live)
        }
        Button { live.focus(on: nil); sheet = .none } label: {
            IQRow(selected: focused == nil) {
                IQAvatar(text: "All", selected: focused == nil)
                IQRowText(title: "Everyone", selected: focused == nil)
            }
        }.buttonStyle(.plain).accessibilityLabel("Everyone")
        ForEach(speakers) { speaker in
            let selected = focused == speaker.slot
            IQRow(selected: selected) {
                Button { live.focus(on: speaker.slot); sheet = .none } label: {
                    HStack(spacing: 12) {
                        IQAvatar(text: initials(speaker.displayName), selected: selected)
                        IQRowText(title: speaker.displayName,
                                  message: speaker.heardSeconds > 0 ? "Heard \(IQFormat.durationWords(speaker.heardSeconds))" : nil,
                                  selected: selected)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(speaker.displayName)
                Button {
                    nameText = speaker.name ?? ""
                    naming = speaker
                } label: {
                    ThickIcon(systemName: "pencil", size: 17).frame(width: 44, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Name \(speaker.displayName)")
            }
        }
        if let voiceMessage {
            Text(voiceMessage).font(IQ.captionBold).foregroundStyle(IQ.orange)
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
        default: break
        }
    }

    private func finishTapped(_ live: any LiveSessionControlling) {
        guard !finishing else { return }
        finishing = true
        sheet = .none
        let id = live.meta.id
        Task {
            await live.finish()
            finishing = false
            onFinished(id)
        }
    }

    private func saveName(_ slot: Int, remember: Bool) {
        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let live, !name.isEmpty else { return }
        live.rename(slot: slot, to: name)
        guard remember else { return }
        Task {
            do {
                try await live.rememberVoice(slot: slot)
                voiceMessage = "\(name) is remembered on this phone."
            } catch {
                voiceMessage = PlainError.text(error)
            }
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

/// Keep sample-clock updates local to the header.
private struct RecordingHeader: View {
    let live: any LiveSessionControlling
    let sessions: () -> Void
    let settings: () -> Void

    var body: some View {
        let time = IQFormat.clock(live.elapsed)
        TopBarView(leftSystem: "line.3.horizontal", leftLabel: "Sessions", onLeft: sessions,
                   title: live.meta.title, subtitle: live.status == .paused ? "Paused \(time)" : time,
                   rightSystem: "gearshape", rightLabel: "Settings", onRight: settings)
    }
}

/// Circle whose internal rotation follows level; freezes for demo / Reduce Motion.
private struct LevelCircle: View {
    var session: (any LiveSessionControlling)?
    private var level: Double { Double(session?.level ?? 0.08) }
    @Environment(\.scenePhase) private var phase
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
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: phase != .active)) { context in
                CircleView(level: level, hot: hot, time: context.date.timeIntervalSinceReferenceDate,
                           reduceTransparency: reduceTransparency)
                    .frame(width: size, height: size)
            }
        }
    }
}

extension RecordingStatus {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

extension DynamicTypeSize {
    var isAccessibilitySize: Bool { self >= .accessibility1 }
}
