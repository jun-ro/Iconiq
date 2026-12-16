import XCTest
@testable import IconiqUI
import IconiqCore

final class IconiqUITests: XCTestCase {

    private func word(_ s: String, _ slot: Int?) -> TranscriptWord {
        TranscriptWord(text: s, start: 0, end: 1, speaker: slot.map(SpeakerLabel.slot) ?? .unknown)
    }

    func testWordStylingHidesFillerAndDimsOthers() {
        let segment = TranscriptSegment(id: 1, words: [word("um", 0), word("hello", 0), word("hi", 1)])
        let styled = WordStyler.styledWords(segment: segment, hidden: [0], focusedSlot: 0, isCurrentSegment: false)
        XCTAssertEqual(styled.map(\.role), [.hidden, .settled, .otherSpeaker])
        XCTAssertEqual(WordStyler.wordOpacity(.hidden), 0)
        XCTAssertEqual(WordStyler.wordOpacity(.partial), 0.45)
    }

    func testWordStylingCurrentWord() {
        let segment = TranscriptSegment(id: 2, words: [word("a", 0), word("b", 0)])
        let styled = WordStyler.styledWords(segment: segment, hidden: [], focusedSlot: nil, isCurrentSegment: true)
        XCTAssertEqual(styled.last?.role, .current)
        XCTAssertEqual(styled.first?.role, .settled)
    }

    func testSegmentOpacityRules() {
        XCTAssertEqual(WordStyler.segmentOpacity(isCurrent: true, containsOtherSpeaker: false, focused: true), 1.0)
        XCTAssertEqual(WordStyler.segmentOpacity(isCurrent: false, containsOtherSpeaker: false, focused: false), 0.38)
        XCTAssertEqual(WordStyler.segmentOpacity(isCurrent: true, containsOtherSpeaker: true, focused: true), 0.55)
        XCTAssertEqual(WordStyler.segmentOpacity(isCurrent: false, containsOtherSpeaker: true, focused: true), 0.32)
    }

    func testFinishNeedsOneContinuousHalfSecond() {
        var hold = HoldController()
        hold.begin()
        XCTAssertEqual(hold.update(dt: 0.45), .none)
        XCTAssertEqual(hold.end(), .cancelled)
        hold.begin()
        XCTAssertEqual(hold.update(dt: 0.1), .none)
        XCTAssertEqual(hold.update(dt: 0.4), .finished)
    }

    func testHoldReachesFinishAfterDuration() {
        var hold = HoldController()
        hold.begin()
        var outcome: HoldOutcome = .none
        for _ in 0..<10 { outcome = hold.update(dt: 0.1) }
        XCTAssertEqual(outcome, .finished)
        XCTAssertEqual(hold.progress, 1, accuracy: 0.001)
    }

    func testHoldReleaseEarlyCancelsAndDecays() {
        var hold = HoldController()
        hold.begin()
        _ = hold.update(dt: 0.4) // past the quick-tap window, well short of finishing
        XCTAssertEqual(hold.end(), .cancelled)
        _ = hold.update(dt: 0.1)
        XCTAssertLessThan(hold.progress, 0.5)
        _ = hold.update(dt: 0.1)
        XCTAssertEqual(hold.progress, 0, accuracy: 0.001)
    }

    func testQuickTapIsHintNotFinish() {
        var hold = HoldController()
        hold.begin()
        _ = hold.update(dt: 0.05)
        XCTAssertEqual(hold.end(), .quickTap)
        XCTAssertFalse(hold.didFinish)
    }

    func testScrollFollowState() {
        var state = ScrollFollowState()
        XCTAssertTrue(state.isFollowing)
        state.onNewContent()
        XCTAssertTrue(state.isFollowing)
        state.userScrolled()
        XCTAssertFalse(state.isFollowing)
        state.onNewContent()
        XCTAssertFalse(state.isFollowing)
        state.resume()
        XCTAssertTrue(state.isFollowing)
    }

    func testVisualizerValleyShape() {
        let centre = VisualizerMath.height(column: 23, level: 0.8, time: 2)
        let edge = VisualizerMath.height(column: 0, level: 0.8, time: 2)
        XCTAssertLessThan(centre, edge)
        let quiet = VisualizerMath.height(column: 45, level: 0, time: 2)
        XCTAssertLessThan(quiet, 5)
        XCTAssertLessThanOrEqual(edge, VisualizerMath.maxRows)
    }

    func testVisualizerButtonGap() {
        XCTAssertTrue(VisualizerMath.inButtonGap(x: 159, yFromBottom: 94, width: 318, height: 200, split: 1))
        XCTAssertFalse(VisualizerMath.inButtonGap(x: 10, yFromBottom: 190, width: 318, height: 200, split: 1))
    }

    func testLatexFractionsAndScripts() {
        XCTAssertEqual(LatexConverter.convert("$\\frac{1}{2}$"), "1⁄2")
        XCTAssertEqual(LatexConverter.convert("x^2"), "x²")
        XCTAssertEqual(LatexConverter.convert("a_{1}"), "a₁")
        XCTAssertEqual(LatexConverter.convert("\\frac{a+b}{c}"), "(a+b)⁄c")
    }

    func testMoneyAndPlainTextStayAsWritten() {
        XCTAssertEqual(LatexConverter.convert("It costs $5 and $10."), "It costs $5 and $10.")
        XCTAssertEqual(LatexConverter.convert("Use snake_case and {braces} ~ here"), "Use snake_case and {braces} ~ here")
        XCTAssertEqual(LatexConverter.convert("So $x^2$ costs $5"), "So x² costs $5")
    }

    func testLongCommandsAreNotCutShort() {
        XCTAssertEqual(LatexConverter.convert("$a \\leftarrow b \\le c$"), "a ← b ≤ c")
        XCTAssertEqual(LatexConverter.convert("$\\left(x\\right)$"), "(x)")
    }

    @MainActor
    func testSmootherGlidesToTheLevel() {
        let smoother = LevelSmoother()
        _ = smoother.value(toward: 0, at: 0)
        let first = smoother.value(toward: 1, at: 0.03)
        XCTAssertGreaterThan(first, 0.1)
        XCTAssertLessThan(first, 0.9)
        XCTAssertEqual(smoother.value(toward: 1, at: 2), 1, accuracy: 0.01)
    }

    @MainActor
    func testChangingProviderClearsWhatBelongsToTheOldOne() {
        let model = SettingsModel()
        model.hasKey = true
        model.model = "old"
        model.selectPreset(.openRouter)
        XCTAssertFalse(model.hasKey)
        XCTAssertEqual(model.model, ProviderDefaults.model(for: .openRouter))
        XCTAssertTrue(model.baseURLText.contains("openrouter"))
    }

    func testLatexSymbolsAndRoots() {
        XCTAssertEqual(LatexConverter.convert("\\alpha \\times 2 \\leq 3"), "α × 2 ≤ 3")
        XCTAssertEqual(LatexConverter.convert("\\sqrt{4}"), "√(4)")
        XCTAssertEqual(LatexConverter.convert("$10^{-1}$"), "10⁻¹")
    }

    func testDurationFormatting() {
        XCTAssertEqual(IQFormat.durationWords(48 * 60), "48 min")
        XCTAssertEqual(IQFormat.durationWords(72 * 60), "1 h 12 min")
        XCTAssertEqual(IQFormat.durationWords(160), "2 min 40 s")
        XCTAssertEqual(IQFormat.clock(1458), "24:18")
    }

    func testSessionGrouping() {
        let now = Date()
        let today = SessionMeta(title: "Today", createdAt: now, engine: .apple)
        let yesterday = SessionMeta(title: "Yesterday", createdAt: now.addingTimeInterval(-86_400), engine: .apple)
        let sections = SessionGrouping.sections(sessions: [yesterday, today], now: now)
        XCTAssertEqual(sections.map(\.title), ["Today", "Yesterday"])
    }

    func testPlainErrorTextSaysWhatToDo() {
        XCTAssertTrue(PlainError.text(SpeechError.microphoneDenied).contains("Settings"))
        XCTAssertTrue(PlainError.text(LLMError.offline).contains("online"))
        XCTAssertTrue(PlainError.text(SyncError.unreachable).contains("Tailscale"))
    }

    func testProviderDefaultsOrder() {
        XCTAssertEqual(ProviderDefaults.order.first, .openCodeGo)
        XCTAssertTrue(ProviderDefaults.baseURL(for: .openCodeGo).absoluteString.contains("opencode.ai"))
    }

    @MainActor
    func testDemoAppHasLiveContent() async {
        let app = DemoApp(screen: .live)
        XCTAssertNotNil(app.live)
        XCTAssertEqual(app.live?.segments.count, 3)
        XCTAssertEqual(app.live?.meta.focusedSlot, 0)
        XCTAssertEqual(app.sessions.count, 4)
        let empty = DemoApp(screen: .empty)
        XCTAssertEqual(empty.sessions.count, 0)
        XCTAssertNil(empty.live)
    }

    @MainActor
    func testDemoLivePauseResumeAndFinish() async {
        let app = DemoApp(screen: .live)
        let live = app.live
        live?.pause()
        XCTAssertEqual(live?.status, .paused)
        live?.resume()
        XCTAssertEqual(live?.status, .recording)
        await live?.finish()
        XCTAssertNil(app.live)
    }
}
