import Foundation

/// Every threshold and bound used by `SpeakerAttributor`, in one place.
public struct SpeakerAttributionConfig: Sendable, Equatable {
    /// A slot wins when its average probability over a word's frames is at
    /// least this. Two or more slots at or above it means overlap.
    public var threshold: Float
    /// Frames kept for joining words to speaker activity. At the 10 ms
    /// frame duration the default is 60 seconds of audio.
    public var maxBufferedFrames: Int
    /// A pending word becomes `.unknown` once session time has moved this
    /// far past it without its frames arriving. Bounds pending-segment
    /// memory when the diarizer is off or far behind.
    public var pendingTimeout: TimeInterval
    /// Slots beyond this are ignored. The contract uses 0...7; this leaves
    /// headroom while keeping rogue inputs bounded.
    public var maxSlots: Int

    public init(
        threshold: Float = 0.5,
        maxBufferedFrames: Int = 6_000,
        pendingTimeout: TimeInterval = 60,
        maxSlots: Int = 16
    ) {
        self.threshold = threshold.isFinite ? threshold : 0.5
        self.maxBufferedFrames = max(1, maxBufferedFrames)
        self.pendingTimeout = max(0, pendingTimeout)
        self.maxSlots = max(1, maxSlots)
    }

    public static let `default` = SpeakerAttributionConfig()
}

/// Joins settled words to speaker frames by absolute session time.
///
/// - Averaging: each slot's probability is averaged over the frames that
///   are present for the word (a slot missing from a frame counts as 0 for
///   that frame). Highest slot at or above `config.threshold` wins; two or
///   more at or above it is `.overlap`; none is `.unknown`.
/// - `.pending`: a word stays pending while any of its frames could still
///   arrive — frames after the latest buffered frame, or holes inside the
///   buffered range. Frames pruned from before the buffered window are
///   treated as permanently gone, so a word longer than the window is
///   labelled from the frames that remain. `finalize()` decides from
///   whatever frames exist; words with none become `.unknown`.
/// - Pending segments are remembered (bounded by `pendingTimeout`) so
///   `addFrames` can return exactly the segments that changed.
/// - `heardSeconds` accumulates over the whole session: every frame adds
///   10 ms to each slot at or above the threshold (overlapping slots are
///   both heard). Re-delivered frames correct, never double-count.
public struct SpeakerAttributor: Sendable {
    public var config: SpeakerAttributionConfig

    private var rows: [Int: [Float]] = [:]
    private var heard: [Int: TimeInterval] = [:]
    private var pendingSegments: [Int: TranscriptSegment] = [:]
    private var latestFrameIndex: Int?
    /// Frames with index < frameCutoff have been pruned.
    private var frameCutoff: Int = 0
    private var latestKnownTime: TimeInterval = 0

    public init(config: SpeakerAttributionConfig = .default) {
        self.config = config
    }

    // MARK: - State queries

    public var bufferedFrameCount: Int { rows.count }
    public var pendingSegmentCount: Int { pendingSegments.count }

    /// Cumulative heard time per slot, over the whole session so far.
    public var heardSecondsBySlot: [Int: TimeInterval] { heard }

    public func heardSeconds(forSlot slot: Int) -> TimeInterval { heard[slot] ?? 0 }

    /// Slot with the highest probability in the most recent frame, when it
    /// is at or above the threshold. Ties go to the lowest slot.
    public var activeSlot: Int? {
        guard let latestFrameIndex else { return nil }
        return activeSlot(at: Double(latestFrameIndex) * SpeakerFrames.frameDuration)
    }

    /// Slot active in the frame containing session time `time`, if any.
    public func activeSlot(at time: TimeInterval) -> Int? {
        let index = max(0, Int(floor(time / SpeakerFrames.frameDuration)))
        guard let row = rows[index], let best = Self.argmax(row) else { return nil }
        return row[best] >= config.threshold ? best : nil
    }

    // MARK: - Frames in

    /// Buffers frames (any arrival order) and relabels remembered pending
    /// segments. Returns the segments that changed, sorted by id.
    @discardableResult
    public mutating func addFrames(_ frames: SpeakerFrames) -> [TranscriptSegment] {
        let usableSlots = min(frames.slotCount, config.maxSlots)
        guard frames.slotCount > 0, usableSlots > 0, frames.frameCount > 0 else { return [] }

        for offset in 0..<frames.frameCount {
            let index = frames.firstFrame + offset
            guard index >= 0 else { continue }
            var row: [Float] = []
            row.reserveCapacity(usableSlots)
            for slot in 0..<usableSlots {
                row.append(Self.sanitized(frames.probabilities[offset * frames.slotCount + slot]))
            }
            insertRow(row, at: index)
        }
        if let highest = rows.keys.max() {
            latestFrameIndex = max(latestFrameIndex ?? highest, highest)
        }
        if let latestFrameIndex {
            latestKnownTime = max(latestKnownTime, Double(latestFrameIndex + 1) * SpeakerFrames.frameDuration)
        }
        pruneFrames()

        var changed: [Int: TranscriptSegment] = [:]
        for id in pendingSegments.keys.sorted() {
            guard let segment = pendingSegments[id] else { continue }
            let relabelled = relabel(segment, finalized: false)
            if relabelled != segment {
                changed[id] = relabelled
            }
            storePending(relabelled)
        }
        expirePending(into: &changed, excluding: [])
        return changed.values.sorted { $0.id < $1.id }
    }

    @discardableResult
    public mutating func addFrames(_ frames: [SpeakerFrames]) -> [TranscriptSegment] {
        var changed: [Int: TranscriptSegment] = [:]
        for batch in frames {
            for segment in addFrames(batch) { changed[segment.id] = segment }
        }
        return changed.values.sorted { $0.id < $1.id }
    }

    // MARK: - Words in

    /// Labels pending words in `segments` from buffered frames and returns
    /// the labelled copies (same order). Segments still containing pending
    /// words are remembered for later relabelling. Previously remembered
    /// segments that expire during this call are appended after the input
    /// (sorted by id) so the caller can save them too. Non-pending words
    /// are never overwritten.
    @discardableResult
    public mutating func label(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        for segment in segments {
            latestKnownTime = max(latestKnownTime, segment.end)
        }
        var output: [TranscriptSegment] = []
        output.reserveCapacity(segments.count)
        let inputIDs = Set(segments.map(\.id))
        for segment in segments {
            var labelled = relabel(segment, finalized: false)
            labelled = expireWords(in: labelled)
            storePending(labelled)
            output.append(labelled)
        }
        var expired: [Int: TranscriptSegment] = [:]
        expirePending(into: &expired, excluding: inputIDs)
        output.append(contentsOf: expired.values.sorted { $0.id < $1.id })
        return output
    }

    @discardableResult
    public mutating func label(_ segment: TranscriptSegment) -> TranscriptSegment {
        label([segment]).first ?? segment
    }

    // MARK: - Final

    /// Turns every remembered pending word over to a decision from whatever
    /// frames were buffered; words with no frames become `.unknown`.
    /// Returns the segments that changed and clears pending state.
    @discardableResult
    public mutating func finalize() -> [TranscriptSegment] {
        let segments = pendingSegments.values.sorted { $0.id < $1.id }
        pendingSegments.removeAll()
        var changed: [TranscriptSegment] = []
        for segment in segments {
            let decided = relabel(segment, finalized: true)
            if decided != segment { changed.append(decided) }
        }
        return changed
    }

    /// Finalizes the given segments (also dropping them from pending state).
    @discardableResult
    public mutating func finalize(segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.map { segment in
            pendingSegments[segment.id] = nil
            return relabel(segment, finalized: true)
        }
    }

    // MARK: - Labelling

    private func relabel(_ segment: TranscriptSegment, finalized: Bool) -> TranscriptSegment {
        var copy = segment
        for index in copy.words.indices where copy.words[index].speaker == .pending {
            copy.words[index].speaker = evaluate(copy.words[index], finalized: finalized)
        }
        return copy
    }

    private func evaluate(_ word: TranscriptWord, finalized: Bool) -> SpeakerLabel {
        let duration = SpeakerFrames.frameDuration
        let first = max(0, Int(floor(word.start / duration)))
        var last = first
        if word.end > word.start {
            last = max(first, Int(ceil(word.end / duration)) - 1)
        }
        guard let latest = latestFrameIndex else { return finalized ? .unknown : .pending }

        let lower = max(first, frameCutoff)
        let upper = min(last, latest)
        guard lower <= upper else { return finalized ? .unknown : .pending }

        var sums: [Float] = []
        var present = 0
        for index in lower...upper {
            guard let row = rows[index] else { continue }
            present += 1
            if sums.count < row.count {
                sums.append(contentsOf: repeatElement(0, count: row.count - sums.count))
            }
            for slot in row.indices { sums[slot] += row[slot] }
        }
        guard present > 0 else { return finalized ? .unknown : .pending }

        let hasHoles = present < (upper - lower + 1)
        let missingFuture = last > latest
        if !finalized, hasHoles || missingFuture { return .pending }

        var qualifying: [Int] = []
        for slot in sums.indices where sums[slot] / Float(present) >= config.threshold {
            qualifying.append(slot)
        }
        if qualifying.count >= 2 { return .overlap }
        if let winner = qualifying.first { return .slot(winner) }
        return .unknown
    }

    // MARK: - Pending bookkeeping

    private mutating func storePending(_ segment: TranscriptSegment) {
        if segment.words.contains(where: { $0.speaker == .pending }) {
            pendingSegments[segment.id] = segment
        } else {
            pendingSegments[segment.id] = nil
        }
    }

    private func isExpired(_ word: TranscriptWord) -> Bool {
        word.speaker == .pending && word.end < latestKnownTime - config.pendingTimeout
    }

    private func expireWords(in segment: TranscriptSegment) -> TranscriptSegment {
        guard segment.words.contains(where: isExpired) else { return segment }
        var copy = segment
        for index in copy.words.indices where isExpired(copy.words[index]) {
            copy.words[index].speaker = .unknown
        }
        return copy
    }

    private mutating func expirePending(into changed: inout [Int: TranscriptSegment], excluding: Set<Int>) {
        for id in pendingSegments.keys.sorted() where !excluding.contains(id) {
            guard let segment = pendingSegments[id] else { continue }
            let expired = expireWords(in: segment)
            guard expired != segment else { continue }
            changed[id] = expired
            storePending(expired)
        }
    }

    // MARK: - Frame bookkeeping

    private mutating func insertRow(_ row: [Float], at index: Int) {
        if let old = rows[index] {
            addHeard(row: old, delta: -1)
        }
        rows[index] = row
        addHeard(row: row, delta: 1)
    }

    private mutating func addHeard(row: [Float], delta: Int) {
        let step = SpeakerFrames.frameDuration * Double(delta)
        for slot in row.indices where row[slot] >= config.threshold {
            let value = (heard[slot] ?? 0) + step
            if abs(value) < 1e-9 {
                heard[slot] = nil
            } else {
                heard[slot] = value
            }
        }
    }

    private mutating func pruneFrames() {
        guard let latest = latestFrameIndex else { return }
        let newCutoff = max(frameCutoff, latest - config.maxBufferedFrames + 1)
        guard newCutoff > frameCutoff else { return }
        if newCutoff - frameCutoff > config.maxBufferedFrames * 2 {
            // Huge jump (sparse gap): filter once instead of stepping index by index.
            rows = rows.filter { $0.key >= newCutoff }
        } else {
            for index in frameCutoff..<newCutoff {
                rows[index] = nil
            }
        }
        frameCutoff = newCutoff
    }

    private static func argmax(_ row: [Float]) -> Int? {
        guard !row.isEmpty else { return nil }
        var best = 0
        for index in row.indices where row[index] > row[best] { best = index }
        return best
    }

    private static func sanitized(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
}
