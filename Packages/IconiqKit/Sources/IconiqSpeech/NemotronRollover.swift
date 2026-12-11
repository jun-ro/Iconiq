import Foundation
import IconiqCore

/// One word recognised inside a single backend segment, times relative to the
/// segment start. The FluidAudio adapter builds these with the public
/// `buildWordTimings(from:)` over `TokenTiming`s.
public struct SegmentWord: Equatable, Sendable {
    public var text: String
    public var start: TimeInterval
    public var end: TimeInterval

    public init(text: String, start: TimeInterval, end: TimeInterval) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// The streaming backend the rollover controller drives. Kept deliberately
/// small and internal so the controller can be unit-tested with a fake and
/// so a future Parakeet Unified fp16 streaming backend (which would adapt
/// `StreamingUnifiedAsrManager.consumeWordTimings()`) can be added behind
/// the same protocol later. The real conformer wraps FluidAudio's
/// `StreamingNemotronAsrManager`. That future backend is intentionally not
/// built now.
protocol NemotronSegmentBackend: Sendable {
    /// Feed 16 kHz mono samples. The backend may buffer internally.
    func process(samples: [Float]) async throws
    /// Live words for the current segment, relative to the segment start.
    func liveWords() async throws -> [SegmentWord]
    /// Flush and return every word of the current segment, relative times.
    func finishSegment() async throws -> [SegmentWord]
    /// Clear decoder state so the next segment starts at relative time zero.
    func resetSegment() async throws
    /// Release the loaded model. Called on finish so no large model is
    /// retained between sessions.
    func release() async
}

extension NemotronSegmentBackend {
    func release() async {}
}

public struct RolloverConfig: Equatable, Sendable {
    /// Roll over at the first pause at or after this many seconds of audio
    /// in the current segment.
    public var pauseRolloverSeconds: TimeInterval = 180
    /// Roll over unconditionally at this many seconds.
    public var maximumSeconds: TimeInterval = 300
    /// Words in this tail of the live list are never settled early; they may
    /// still change while the decoder is working on them.
    public var settlingTailCount: Int = 2
    /// RMS below this counts as a pause for rollover purposes.
    public var quietThreshold: Float = 0.005

    public init(pauseRolloverSeconds: TimeInterval = 180, maximumSeconds: TimeInterval = 300, settlingTailCount: Int = 2, quietThreshold: Float = 0.005) {
        self.pauseRolloverSeconds = pauseRolloverSeconds
        self.maximumSeconds = maximumSeconds
        self.maximumSeconds = max(self.maximumSeconds, self.pauseRolloverSeconds)
        self.settlingTailCount = max(0, settlingTailCount)
        self.quietThreshold = quietThreshold
    }
}

public struct RolloverUpdate: Equatable, Sendable {
    /// Newly settled words with absolute session times. Never repeats a word
    /// the controller has already settled in this segment.
    public var settledWords: [TranscriptWord] = []
    /// Unsettled tail text. Replaces the previous partial.
    public var partialText: String = ""
    /// The engine should finish the segment now, emit the rest, reset the
    /// backend and begin a new segment.
    public var shouldRollover: Bool = false
}

/// Pure rollover and settling logic for the Nemotron streaming engine.
///
/// Why rollover exists: FluidAudio re-decodes its whole accumulated token
/// list on every partial, so keeping one segment for a whole lecture gets
/// slower and slower. At a pause after 3 minutes (5 minutes at the latest)
/// the engine finishes the segment with timings, emits every remaining word,
/// resets, and carries elapsed audio time over as an offset.
///
/// Guarantees, given a backend whose live words are a prefix-stable view of
/// the finished segment words:
/// - a settled word is emitted exactly once;
/// - at rollover or finish, every remaining word of the segment is emitted
///   exactly once, in order;
/// - word times are absolute: relative segment time + offset.
public struct NemotronRolloverController: Sendable {
    public let config: RolloverConfig

    /// Absolute session time at the start of the current segment.
    public private(set) var offsetSeconds: TimeInterval = 0
    /// Seconds of audio fed into the current segment.
    public private(set) var segmentSeconds: TimeInterval = 0
    /// Words already emitted from the current segment.
    public private(set) var settledCount: Int = 0

    private var previousLiveWords: [SegmentWord] = []

    public init(config: RolloverConfig = RolloverConfig()) {
        self.config = config
    }

    public var absoluteElapsedSeconds: TimeInterval { offsetSeconds + segmentSeconds }

    public static func shouldRollover(segmentSeconds: TimeInterval, isPause: Bool, config: RolloverConfig) -> Bool {
        if segmentSeconds >= config.maximumSeconds { return true }
        return isPause && segmentSeconds >= config.pauseRolloverSeconds
    }

    /// Record a fed chunk. Returns nothing; use `update` for events.
    public mutating func feed(samples: [Float]) {
        segmentSeconds += Double(samples.count) / Double(AudioChunk.sampleRate)
    }

    /// Fold a live word list into settled words plus a partial.
    /// `isPause` should be true when the most recent chunk was quiet.
    public mutating func update(liveWords: [SegmentWord], isPause: Bool) -> RolloverUpdate {
        var result = RolloverUpdate()
        result.shouldRollover = Self.shouldRollover(segmentSeconds: segmentSeconds, isPause: isPause, config: config)

        // A word may settle only if it is outside the volatile tail and it
        // was already present, unchanged, in the previous live list. That
        // second condition is what makes a changing tail safe.
        let stableLimit = max(settledCount, liveWords.count - config.settlingTailCount)
        var newSettled: [TranscriptWord] = []
        var index = settledCount
        while index < stableLimit, index < liveWords.count, index < previousLiveWords.count {
            let live = liveWords[index]
            let previous = previousLiveWords[index]
            guard Self.isSameWord(live, previous) else { break }
            newSettled.append(absolute(live))
            index += 1
        }
        settledCount = index
        result.settledWords = newSettled

        let tail = liveWords.dropFirst(settledCount)
        result.partialText = tail.map(\.text).joined(separator: " ")
        previousLiveWords = liveWords
        return result
    }

    /// All not-yet-settled words of a finished segment, absolute times.
    /// Call after the backend's `finishSegment()`; then call
    /// `beginNextSegment()` if recording continues.
    public mutating func finishSegment(words: [SegmentWord]) -> [TranscriptWord] {
        let remaining = words.dropFirst(settledCount).map { absolute($0) }
        settledCount = words.count
        previousLiveWords = words
        return Array(remaining)
    }

    /// Start a new segment at the current absolute position. The offset
    /// advances by the audio fed into the finished segment, so the next
    /// segment's relative zero lines up with the session clock.
    public mutating func beginNextSegment() {
        offsetSeconds += segmentSeconds
        segmentSeconds = 0
        settledCount = 0
        previousLiveWords = []
    }

    /// Lines an empty segment up with the session clock. Audio does not
    /// always follow on: an engine started again mid-lecture begins late, and
    /// chunks can be dropped.
    public mutating func alignSegmentStart(to seconds: TimeInterval) {
        guard segmentSeconds == 0 else { return }
        offsetSeconds = seconds
    }

    /// Reset for a brand-new session.
    public mutating func resetSession() {
        offsetSeconds = 0
        segmentSeconds = 0
        settledCount = 0
        previousLiveWords = []
    }

    private func absolute(_ word: SegmentWord) -> TranscriptWord {
        TranscriptWord(
            text: word.text,
            start: offsetSeconds + max(0, word.start),
            end: offsetSeconds + max(word.end, word.start))
    }

    private static func isSameWord(_ a: SegmentWord, _ b: SegmentWord) -> Bool {
        a.text == b.text
            && abs(a.start - b.start) < 0.001
            && abs(a.end - b.end) < 0.001
    }
}
