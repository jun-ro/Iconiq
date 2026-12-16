import SwiftUI
import IconiqCore

/// Spotify-lyric style live text. Lazy: only visible segment rows are built, so a
/// 27,000-word lecture stays smooth. Auto-scroll follows until the user scrolls away.
struct LiveTranscriptView: View {
    var segments: [TranscriptSegment]
    var hiddenWords: [Int: Set<Int>]
    var partialText: String
    var focusedSlot: Int?
    @Binding var follow: ScrollFollowState
    var live: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewportHeight: CGFloat = 0
    @State private var distanceFromBottom: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                            segmentRow(segment, isCurrent: index == segments.count - 1, showPartial: index == segments.count - 1)
                                .id(segment.id)
                        }
                        // The first words arrive before any segment is settled.
                        if segments.isEmpty, live, !partialText.isEmpty {
                            Text(partialText).font(IQ.liveText).foregroundStyle(IQ.cream.opacity(0.38))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 4)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .named("transcript")).maxY
                    } action: { bottom in
                        distanceFromBottom = bottom - viewportHeight
                        if distanceFromBottom <= 4 && !follow.isFollowing { follow.resume() }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .coordinateSpace(name: "transcript")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
                .mask(
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.16),
                        .init(color: .black, location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if live, !segments.isEmpty, viewportHeight > 0, distanceFromBottom > 24,
                               value.translation.height > max(12, abs(value.translation.width)), follow.isFollowing {
                                follow.userScrolled()
                            }
                        }
                )
                .onAppear { scrollToLatest(proxy, animated: false) }
                .onChange(of: segments.count) { _, _ in
                    if follow.isFollowing { scrollToLatest(proxy, animated: !reduceMotion) }
                }
                .onChange(of: follow.isFollowing) { _, following in
                    if following { scrollToLatest(proxy, animated: !reduceMotion) }
                }
                .onChange(of: partialText) { _, _ in
                    if follow.isFollowing { scrollToLatest(proxy, animated: !reduceMotion) }
                }
            }

            if live && !follow.isFollowing {
                Button { follow.resume() } label: {
                    Label("Back to live", systemImage: "arrow.down.circle.fill")
                        .font(IQ.captionBold)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(IQ.raised, in: Capsule())
                        .foregroundStyle(IQ.cream)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to live")
                .padding(.trailing, 16).padding(.bottom, 6)
            }
        }
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = segments.last else { return }
        if animated { withAnimation(IQ.fade) { proxy.scrollTo(last.id, anchor: .bottom) } }
        else { proxy.scrollTo(last.id, anchor: .bottom) }
    }

    @ViewBuilder
    private func segmentRow(_ segment: TranscriptSegment, isCurrent: Bool, showPartial: Bool) -> some View {
        let hidden = hiddenWords[segment.id] ?? []
        let styled = WordStyler.styledWords(segment: segment, hidden: hidden, focusedSlot: focusedSlot, isCurrentSegment: isCurrent)
        let containsOther = styled.contains { $0.role == .otherSpeaker }
        let focused = focusedSlot != nil
        let font = (focused && containsOther) ? IQ.liveTextOther : IQ.liveText
        Text(attributed(styled, includePartial: showPartial && live && !partialText.isEmpty))
            .font(font)
            .lineSpacing(2)
            .opacity(WordStyler.segmentOpacity(isCurrent: isCurrent, containsOtherSpeaker: containsOther, focused: focused))
            .animation(reduceMotion ? nil : IQ.fade, value: segment.words.count)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(segment.text)
    }

    private func attributed(_ styled: [StyledWord], includePartial: Bool) -> AttributedString {
        var result = AttributedString()
        for word in styled where word.role != .hidden {
            var run = AttributedString(word.text)
            let color: Color = word.role == .otherSpeaker ? IQ.cream.opacity(0.85) : IQ.cream
            run.foregroundColor = color
            if word.role == .current { run.font = IQ.liveText.weight(.heavy) }
            result.append(run)
            result.append(AttributedString(" "))
        }
        if includePartial {
            var run = AttributedString(partialText)
            run.foregroundColor = IQ.cream.opacity(0.38)
            result.append(run)
        }
        return result
    }
}

/// Simple transcript paragraph (finished sessions / exports).
struct TranscriptParagraph: View {
    var segment: TranscriptSegment
    var hidden: Set<Int> = []
    var speakerName: String? = nil
    var dimmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let speakerName {
                Text(speakerName).font(IQ.captionBold).foregroundStyle(IQ.muted)
            }
            Text(text).font(IQ.bodyBold).foregroundStyle(IQ.cream).lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(dimmed ? 0.4 : 1)
        .accessibilityElement(children: .combine)
    }

    private var text: String {
        segment.words.enumerated().compactMap { index, word in hidden.contains(index) ? nil : word.text }
            .joined(separator: " ")
    }
}
