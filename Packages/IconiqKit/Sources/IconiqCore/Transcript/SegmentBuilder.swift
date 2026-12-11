import Foundation

/// Groups settled words into segments. Ids increase by one from `startID`.
///
/// A segment closes after a word that ends a sentence, when the next word
/// starts more than `pauseThreshold` after the previous word ended, or when
/// it reaches `maxWordsPerSegment` words. Pending words never exceed
/// `maxWordsPerSegment`, so memory stays bounded however long a lecture runs.
public struct SegmentBuilder: Sendable {
    public var maxWordsPerSegment: Int
    public var pauseThreshold: TimeInterval
    /// Age at which `flushOlderThan(_:)` releases pending words.
    public var maxAge: TimeInterval

    public private(set) var nextID: Int
    public private(set) var pendingWords: [TranscriptWord] = []

    public init(
        startID: Int = 0,
        maxWordsPerSegment: Int = 40,
        pauseThreshold: TimeInterval = 1.2,
        maxAge: TimeInterval = 5.0
    ) {
        self.nextID = startID
        self.maxWordsPerSegment = max(1, maxWordsPerSegment)
        self.pauseThreshold = max(0, pauseThreshold)
        self.maxAge = max(0, maxAge)
    }

    public var pendingWordCount: Int { pendingWords.count }

    /// Appends one settled word. Returns any segments this closed (0, 1 or,
    /// after a pause followed by a sentence end, 2).
    @discardableResult
    public mutating func append(_ word: TranscriptWord) -> [TranscriptSegment] {
        var closed: [TranscriptSegment] = []
        if let last = pendingWords.last, word.start - last.end > pauseThreshold {
            closed.append(closePending())
        }
        pendingWords.append(word)
        if pendingWords.count >= maxWordsPerSegment || Self.isSentenceEnd(word.text) {
            closed.append(closePending())
        }
        return closed
    }

    @discardableResult
    public mutating func append(contentsOf words: [TranscriptWord]) -> [TranscriptSegment] {
        var closed: [TranscriptSegment] = []
        for word in words { closed.append(contentsOf: append(word)) }
        return closed
    }

    /// Closes any pending words as one segment. Empty when nothing is pending.
    @discardableResult
    public mutating func flush() -> [TranscriptSegment] {
        pendingWords.isEmpty ? [] : [closePending()]
    }

    /// Flushes pending words once the oldest pending word is at least
    /// `maxAge` seconds old at session time `now`, so settled words reach
    /// disk at least every 5 seconds. Returns [] if nothing is that old.
    @discardableResult
    public mutating func flushOlderThan(_ now: TimeInterval) -> [TranscriptSegment] {
        guard let first = pendingWords.first, now - first.start >= maxAge else { return [] }
        return [closePending()]
    }

    private mutating func closePending() -> TranscriptSegment {
        let segment = TranscriptSegment(id: nextID, words: pendingWords)
        nextID += 1
        pendingWords.removeAll(keepingCapacity: true)
        return segment
    }

    /// Sentence end: `.`, `!`, `?` or `…`, allowing closing quotes/brackets
    /// after the punctuation (e.g. `."` or `!)`).
    static func isSentenceEnd(_ text: String) -> Bool {
        var scalars = text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars[...]
        while let last = scalars.last, "\"'”’)]})»".unicodeScalars.contains(last) {
            scalars = scalars.dropLast()
        }
        guard let last = scalars.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "…"
    }
}
