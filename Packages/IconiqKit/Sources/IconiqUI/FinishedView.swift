import SwiftUI
import AVKit
import IconiqCore

enum FinishedTab: String, CaseIterable { case notes, images, transcript }

struct FinishedView: View {
    var app: any AppControlling
    var detail: any SessionDetailControlling
    var stable: Bool
    var initialTab: FinishedTab = .notes
    var onBack: () -> Void
    var onOpenSettings: () -> Void

    @State private var tab: FinishedTab = .notes
    @State private var playing = false
    @State private var videoMessage: String? = nil

    var body: some View {
        ZStack {
            IQ.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    TopBarView(leftSystem: "line.3.horizontal", leftLabel: "Sessions", onLeft: onBack,
                               title: detail.meta.title,
                               subtitle: subtitle,
                               rightSystem: nil, rightLabel: nil, onRight: nil)
                    shareRow
                    lessonPlayer
                    Text("Play lesson  \(mediaDurationText)").font(IQ.captionBold).foregroundStyle(IQ.cream)
                        .padding(.top, 8)
                    if let videoMessage {
                        Text(videoMessage).font(IQ.captionBold).foregroundStyle(IQ.orange).padding(.top, 4)
                    }
                   (segmented).padding(.horizontal, 20).padding(.top, 14)
                    tabContent.padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 28)
                }
            }
        }
        .onAppear {
            tab = initialTab
            Task { await detail.load() }
        }
        .task { await detail.load() }
    }

    private var subtitle: String {
        var parts = [IQFormat.durationWords(detail.meta.duration)]
        if detail.isSynced { parts.append("synced") }
        return parts.joined(separator: " · ")
    }

    private var mediaDurationText: String {
        if case .finished(let result) = detail.media { return IQFormat.durationWords(result.videoDuration) }
        return IQFormat.durationWords(detail.meta.duration)
    }

    @ViewBuilder
    private var shareRow: some View {
        HStack {
            Spacer()
            ShareLink(item: exportText, subject: Text(detail.meta.title)) {
                ThickIcon(systemName: "square.and.arrow.up").iqIconButton()
            }
            .accessibilityLabel("Share and export")
            .padding(.trailing, 16)
        }
        .offset(y: -42)
        .frame(height: 0)
    }

    private var exportText: String {
        var out = detail.meta.title + "\n\n"
        if let notes = detail.notes {
            out += "Notes\n"
            for section in notes.sections {
                out += "\n" + section.title + "\n"
                for b in section.bullets { out += "• " + LatexConverter.convert(b.text) + "\n" }
            }
        }
        out += "\nTranscript\n" + detail.segments.map { speakerName(for: $0) + ": " + $0.text }.joined(separator: "\n")
        return out
    }

    @ViewBuilder
    private var lessonPlayer: some View {
        if playing, let url = videoURL {
            VideoPlayer(player: AVPlayer(url: url))
                .frame(height: 236)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .padding(.horizontal, 24)
                .accessibilityLabel("Lesson video")
        } else {
            ZStack {
                CircleView(level: 0.22, hot: true, time: 8.4, reduceTransparency: false)
                    .frame(width: 236, height: 236)
                PlayGlyph(size: 64)
            }
            .frame(width: 236, height: 236)
            .contentShape(Circle())
            .onTapGesture { playTapped() }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Play lesson")
        }
    }

    private var videoURL: URL? {
        guard case .finished(let result) = detail.media, let name = result.videoFileName,
              let dir = detail.mediaDirectory else { return nil }
        let url = dir.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func playTapped() {
        if videoURL != nil { playing = true; videoMessage = nil }
        else {
            switch detail.media {
            case .finished: videoMessage = "The video file is not on this phone yet. Tap Make media to create it again."
            default: videoMessage = "The lesson video is still being made. You can read the notes meanwhile."
            }
        }
    }

    private var segmented: some View {
        HStack(spacing: 2) {
            ForEach(FinishedTab.allCases, id: \.self) { t in
                Button { tab = t } label: {
                    Text(t.rawValue.capitalized)
                        .font(IQ.captionBold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(tab == t ? IQ.cream : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(tab == t ? IQ.orangeDark : IQ.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.rawValue.capitalized)
                .accessibilityAddTraits(tab == t ? [.isSelected] : [])
            }
        }
        .padding(4)
        .background(IQ.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch tab {
        case .notes: notesTab
        case .images: imagesTab
        case .transcript: transcriptTab
        }
    }

    @ViewBuilder
    private var notesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let notes = detail.notes {
                NotesContentView(notes: notes,
                                 segmentStarts: Dictionary(uniqueKeysWithValues: detail.segments.map { ($0.id, $0.start) }))
            } else {
                notesEmpty
            }
            if case .failed(let e) = detail.notesStatus {
                HStack {
                    Text(PlainError.text(e)).font(IQ.captionBold).foregroundStyle(IQ.orange)
                    Spacer()
                    Button("Retry notes") { Task { await detail.retryNotes() } }
                        .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                        .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
                }
            } else if detail.notes == nil {
                Button("Retry notes") { Task { await detail.retryNotes() } }
                    .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
            }
            mediaActions
        }
    }

    @ViewBuilder
    private var notesEmpty: some View {
        let message: String = {
            switch detail.notesStatus {
            case .off: return "Notes are off. Add a provider in Settings — your transcript is already saved."
            case .updating: return "Making notes…"
            case .waitingForNetwork: return "Notes are waiting for internet. They will make themselves when you reconnect."
            case .retrying: return "Notes will retry soon."
            case .failed(let e): return PlainError.text(e)
            case .idle: return "No notes yet for this session."
            }
        }()
        VStack(alignment: .leading, spacing: 10) {
            Text(message).font(IQ.bodyBold).foregroundStyle(IQ.softInk)
            if detail.notesStatus == .updating { ProgressView().tint(IQ.orange) }
            if case .off = detail.notesStatus {
                Button("Open Settings") { onOpenSettings() }
                    .font(IQ.captionBold).foregroundStyle(IQ.orange)
            }
        }
    }

    @ViewBuilder
    private var mediaActions: some View {
        switch detail.media {
        case .finished(let result):
            Text("Video ready · \(result.stills.count) images\(result.droppedScenes > 0 ? " · \(result.droppedScenes) scenes dropped" : "")")
                .font(IQ.captionBold).foregroundStyle(IQ.muted)
        case .planning:
            labelRow("Making the lesson video…")
        case .narrating(let done, let total):
            labelRow("Narrating scene \(done + 1) of \(total)…")
        case .rendering(let done, let total):
            labelRow("Rendering scene \(done + 1) of \(total)…")
        case .paused:
            actionRow("Video paused. It will carry on next time you open the app.", button: "Make media") { Task { await detail.makeMedia() } }
        case .failed(let m):
            actionRow(m.isEmpty ? "The video could not be made. Your notes and transcript are safe." : m, button: "Make media") { Task { await detail.makeMedia() } }
        case nil:
            actionRow("No lesson video yet.", button: "Make media") { Task { await detail.makeMedia() } }
        }
    }

    private func labelRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().tint(IQ.orange)
            Text(text).font(IQ.captionBold).foregroundStyle(IQ.muted)
        }
    }
    private func actionRow(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(text).font(IQ.captionBold).foregroundStyle(IQ.muted).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(button, action: action)
                .font(IQ.captionBold).padding(.horizontal, 12).padding(.vertical, 8)
                .background(IQ.orange, in: Capsule()).foregroundStyle(IQ.orangeDark)
        }
    }

    @ViewBuilder
    private var imagesTab: some View {
        if case .finished(let result) = detail.media, !result.stills.isEmpty {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(result.stills) { still in
                    VStack(alignment: .leading, spacing: 6) {
                        stillImage(still)
                            .frame(height: 120)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        Text(still.altText).font(IQ.caption).foregroundStyle(IQ.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(still.altText)
                }
            }
            if let url = videoURL {
                ShareLink(item: url) {
                    Label("Share video", systemImage: "square.and.arrow.up")
                        .font(IQ.captionBold).foregroundStyle(IQ.orange)
                }
                .padding(.top, 10)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text("No images yet.").font(IQ.bodyBold).foregroundStyle(IQ.softInk)
                mediaActions
            }
        }
    }

    @ViewBuilder
    private func stillImage(_ still: MediaResult.Still) -> some View {
        if let dir = detail.mediaDirectory {
            let url = dir.appendingPathComponent(still.fileName)
            if let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().scaledToFill()
            } else { stillPlaceholder }
        } else { stillPlaceholder }
    }

    private var stillPlaceholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(IQ.raised)
            CircleView(level: 0.3, hot: true, time: 3, reduceTransparency: false).frame(width: 90, height: 90)
            ThickIcon(systemName: "photo", size: 22).foregroundStyle(IQ.cream.opacity(0.7))
        }
    }

    @ViewBuilder
    private var transcriptTab: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if detail.segments.isEmpty {
                Text("No transcript words yet.").font(IQ.bodyBold).foregroundStyle(IQ.muted)
            }
            ForEach(detail.segments) { segment in
                TranscriptParagraph(segment: segment,
                                    hidden: detail.hiddenWords[segment.id] ?? [],
                                    speakerName: speakerName(for: segment))
            }
        }
    }

    private func speakerName(for segment: TranscriptSegment) -> String {
        guard let first = segment.words.first, case .slot(let slot) = first.speaker else { return "Everyone" }
        return detail.meta.speakers.first { $0.slot == slot }?.displayName ?? "Speaker \(slot + 1)"
    }
}
