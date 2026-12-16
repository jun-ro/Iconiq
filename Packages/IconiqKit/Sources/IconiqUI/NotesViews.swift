import SwiftUI
import IconiqCore

/// Lecture notes with bullets; `$…$` LaTeX is converted to readable Unicode.
struct NotesContentView: View {
    var notes: LectureNotes
    var segmentStarts: [Int: TimeInterval] = [:]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(notes.sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(section.title).font(IQ.rowTitle).foregroundStyle(IQ.cream)
                        Spacer()
                        if let first = section.bullets.flatMap({ $0.sources }).first, let start = segmentStarts[first] {
                            Text(IQFormat.clock(start)).font(IQ.caption).foregroundStyle(IQ.muted)
                        }
                    }
                    ForEach(section.bullets) { bullet in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Circle().fill(IQ.orange).frame(width: 7, height: 7)
                                .offset(y: -2)
                            Text(AttributedString(LatexConverter.convert(bullet.text)))
                                .font(IQ.body).foregroundStyle(IQ.softInk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(LatexConverter.convert(bullet.text))
                    }
                }
            }
            if notes.sections.isEmpty {
                Text("No notes yet.").font(IQ.bodyBold).foregroundStyle(IQ.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Sheet body used by both the live-notes sheet and the finished-notes tab.
struct SheetShell<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.25)))
    private var pull: CGFloat = 0
    var onClose: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CrumbleEdgeView(sheetColor: IQ.surface)
            VStack(alignment: .leading, spacing: 0) {
                Capsule().fill(IQ.grabber).frame(width: 44, height: 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                        .updating($pull) { value, offset, transaction in
                            transaction.animation = nil
                            offset = max(0, value.translation.height)
                        }
                        .onEnded { value in
                            if value.translation.height > 90 ||
                                (value.translation.height > 16 && value.predictedEndTranslation.height > 150) {
                                onClose()
                            }
                        })
                    .onTapGesture(perform: onClose)
                    .accessibilityElement()
                    .accessibilityLabel("Close")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onClose() }
                content()
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 24)
            .background(IQ.surface)
        }
        .offset(y: pull)
        .transaction { if reduceMotion { $0.animation = nil } }
    }
}

/// A single settings/list row block with solid fill separation (no outlines).
struct IQRow<Content: View>: View {
    var selected: Bool = false
    @ViewBuilder var content: () -> Content
    var body: some View {
        HStack(spacing: 12) { content() }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? IQ.orangeSelected : IQ.raised, in: RoundedRectangle(cornerRadius: IQ.radiusCard, style: .continuous))
            .foregroundStyle(selected ? IQ.orangeDark : IQ.cream)
    }
}

struct IQRowText: View {
    var title: String
    var message: String? = nil
    var selected: Bool = false
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(IQ.rowTitle)
            if let message {
                Text(message).font(IQ.caption)
                    .foregroundStyle(selected ? IQ.orangeTextOnSelected : IQ.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct IQAvatar: View {
    var text: String
    var selected: Bool = false
    var body: some View {
        Text(text)
            .font(IQ.captionBold)
            .frame(width: 36, height: 36)
            .background(selected ? IQ.orangeDark : IQ.avatarFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(selected ? IQ.orange : IQ.cream)
    }
}

/// Thick-stroked SF Symbol icon (mockup uses 3.4pt rounded strokes at 22pt).
struct ThickIcon: View {
    var systemName: String
    var size: CGFloat = 20
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: .bold))
            .symbolRenderingMode(.monochrome)
            .accessibilityHidden(true)
    }
}
