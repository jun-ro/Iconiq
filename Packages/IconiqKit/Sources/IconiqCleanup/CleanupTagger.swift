import CoreML
import Foundation
import IconiqCore
#if canImport(UIKit)
import UIKit
#endif

// Adapted from Hex `ios/HEXMobile/CleanupV3/CleanupV3Engine.swift` and the
// action-decoding half of `CleanupV3Render.swift` (MIT), restricted to
// hiding: punctuation, case, span/ITN and clock rewriting are dropped.
// See THIRD_PARTY_NOTICES.md.

/// Per-segment deadline. Longer than Hex's, because Iconiq cleans settled text in the background while
/// speech recognition keeps the processor busy, so finishing matters more than a fast answer.
nonisolated enum CleanupBudget: Equatable, Sendable {
    case warm(TimeInterval)
    case loading

    static let warmFirstWindow: TimeInterval = 3
    static let perAdditionalWindow: TimeInterval = 2
    static let loadingCap: TimeInterval = 10
    static let wordsPerWindow = 300

    static func forText(_ text: String, loaded: Bool) -> CleanupBudget {
        guard loaded else { return .loading }
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        let windows = wordCount == 0 ? 0 : (wordCount + wordsPerWindow - 1) / wordsPerWindow
        let extra = Double(max(0, windows - 1)) * perAdditionalWindow
        return .warm(min(loadingCap, warmFirstWindow + extra))
    }

    var duration: TimeInterval {
        switch self {
        case .warm(let seconds): seconds
        case .loading: Self.loadingCap
        }
    }
}

/// On-device filler, stutter and self-correction tagger adapted from Hex's
/// Cleanup Tagger v3.1. It maps the model's action-CRF labels back to word
/// indices in `TranscriptSegment.words`; it only hides words and never
/// writes new ones. Loading is lazy, inference runs off the main thread on
/// a serial queue with `.cpuOnly`, and `unload()` (or a memory warning)
/// releases the model.
///
/// Failure policy: `hiddenWords` returns an empty set whenever it is
/// unsure — model missing or invalid, missing labels, non-finite outputs,
/// deadline expiry, cancellation, or a result that would hide more than
/// half the segment. `prepare()` throws `SpeechError.modelMissing` when
/// no valid bundle is installed.
public final class CleanupTagger: SpeechCleaning, @unchecked Sendable {
    enum TaggerError: Error, Equatable, LocalizedError {
        case emptyInput
        case deadlineExpired
        case badOutputShape(String)
        case missingAtomScores

        var errorDescription: String? {
            switch self {
            case .emptyInput:
                "the cleanup v3 model was given no words"
            case .deadlineExpired:
                "cleanup deadline expired"
            case .badOutputShape(let name):
                "the cleanup v3 model's \(name) has the wrong shape"
            case .missingAtomScores:
                "cleanup v3 missing atom scores"
            }
        }
    }

    typealias LineScorer = @Sendable (
        _ words: [String],
        _ asr: CleanupAsrKind,
        _ casual: Bool
    ) throws -> ([CleanupLogits], CleanupRuntimeConfig)

    private struct Loaded {
        let model: MLModel
        let tokenizer: ByteLevelBpeTokenizer
        let config: CleanupRuntimeConfig
    }

    private static let warmUpLine =
        "Um, so I was going to send the notes at two thirty, actually let's meet tomorrow."

    private let queue = DispatchQueue(label: "iconiq.cleanup-tagger", qos: .userInitiated)
    private let directory: URL
    private let injectedScorer: LineScorer?
    private var loaded: Loaded?
    private var memoryWarningObserver: NSObjectProtocol?

    /// Production tagger reading the bundle installed by `CleanupInstaller`.
    public init(modelDirectory: URL? = nil) {
        self.directory = modelDirectory ?? CleanupModelStore.defaultDirectory
        self.injectedScorer = nil
        observeMemoryWarnings()
    }

    /// Deterministic test seam: scores words without Core ML weights.
    init(scorer: @escaping LineScorer) {
        self.directory = CleanupModelStore.defaultDirectory
        self.injectedScorer = scorer
        observeMemoryWarnings()
    }

    private func observeMemoryWarnings() {
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.unload()
        }
        #endif
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// Whether a valid bundle is on disk (always true for a test scorer).
    public var isInstalled: Bool {
        if injectedScorer != nil { return true }
        return CleanupModelStore.isInstalled(in: directory, requirePin: true)
    }

    public var isLoaded: Bool {
        queue.sync { loaded != nil }
    }

    public func prepare() async throws {
        guard injectedScorer == nil else { return }
        guard CleanupModelStore.isInstalled(in: directory, requirePin: true) else {
            throw SpeechError.modelMissing
        }
        try await Task.detached(priority: .userInitiated) { [self] in
            try queue.sync {
                _ = try loadedOnQueue()
            }
        }.value
    }

    /// Releases the loaded model so memory can be reclaimed. Safe to call
    /// at any time; the next use reloads lazily.
    public func unload() {
        queue.async { [self] in
            loaded = nil
        }
    }

    public func hiddenWords(in segment: TranscriptSegment, engine: SpeechEngineID) async throws -> Set<Int> {
        guard !Task.isCancelled else { return [] }
        guard !segment.words.isEmpty else { return [] }
        if injectedScorer == nil && !CleanupModelStore.isInstalled(in: directory, requirePin: true) {
            return []
        }

        // Atomize each transcript word separately so every atom knows its
        // word index; a word is hidden only when all of its atoms delete.
        var atoms: [CleanupAtom] = []
        var atomWordIndex: [Int] = []
        var modelWords: [String] = []
        for (wordIndex, word) in segment.words.enumerated() {
            let wordAtoms = CleanupAtoms(word.text)
            atoms.append(contentsOf: wordAtoms.items)
            atomWordIndex.append(contentsOf: Array(repeating: wordIndex, count: wordAtoms.items.count))
            modelWords.append(contentsOf: wordAtoms.modelWords())
        }
        guard !atoms.isEmpty else { return [] }

        let asr = CleanupAsrKind(engine: engine)
        let budget = CleanupBudget.forText(segment.text, loaded: isLoaded || injectedScorer != nil).duration
        let nanos = Int64(max(1, (budget * 1_000_000_000).rounded()))
        let deadline = ContinuousClock.now.advanced(by: .nanoseconds(nanos))
        let gate = CleanupOnceGate()

        let hidden: Set<Int>? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Set<Int>?, Never>) in
                let work = Task.detached(priority: .userInitiated) { [self] in
                    let result: Set<Int>? = queue.sync {
                        guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
                        return try? hiddenWordsOnQueue(
                            atoms: atoms,
                            atomWordIndex: atomWordIndex,
                            modelWords: modelWords,
                            wordCount: segment.words.count,
                            asr: asr,
                            deadline: deadline
                        )
                    }
                    if gate.claim() {
                        continuation.resume(returning: result)
                    }
                }
                let timeout = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(for: .nanoseconds(nanos))
                    if gate.claim() {
                        work.cancel()
                        continuation.resume(returning: nil)
                    }
                }
                gate.attach(work: work, timeout: timeout) {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            gate.cancel()
        }

        guard let hidden, !hidden.isEmpty else { return [] }
        // Never hide more than half a segment.
        guard hidden.count * 2 <= segment.words.count else { return [] }
        return hidden
    }

    /// Overlapping whole-word BPE window scoring with central-emission
    /// stitching: the score furthest from either window edge wins.
    static func scoreWords(
        _ words: [String],
        tokenizer: ByteLevelBpeTokenizer,
        config: CleanupRuntimeConfig,
        asr: CleanupAsrKind,
        casual: Bool,
        deadline: ContinuousClock.Instant? = nil,
        runWindow: ([Int32]) throws -> [[Float]]
    ) throws -> [CleanupLogits] {
        guard !words.isEmpty else { return [] }
        let prefix: [Int32]
        if config.prefixTokens {
            prefix = [
                try tokenizer.prefixID("<asr:\(asr.name)>"),
                try tokenizer.prefixID(casual ? "<style:casual>" : "<style:prose>"),
            ]
        } else {
            prefix = []
        }
        let maxTokens = min(512, config.maxSeqLen)
        var logits = [CleanupLogits](repeating: CleanupLogits(), count: words.count)
        var margins = [Int](repeating: 0, count: words.count)

        for window in tokenizer.overlapping(words: words, maxTokens: maxTokens, prefix: prefix, overlap: 16) {
            if let deadline, ContinuousClock.now >= deadline {
                throw TaggerError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if let deadline, ContinuousClock.now >= deadline {
                throw TaggerError.deadlineExpired
            }
            let tokenLogits = try CleanupLogits.fromHeads(heads, count: window.inputIDs.count)
            let windowCount = window.firstTokenPositions.count
            for (local, at) in window.firstTokenPositions.enumerated() {
                let wordIndex = window.wordRange.lowerBound + local
                let margin = min(local, windowCount - 1 - local) + 1
                if margin > margins[wordIndex] {
                    logits[wordIndex] = tokenLogits[at]
                    margins[wordIndex] = margin
                }
            }
        }

        if margins.contains(0) {
            throw TaggerError.missingAtomScores
        }
        return logits
    }

    private func hiddenWordsOnQueue(
        atoms: [CleanupAtom],
        atomWordIndex: [Int],
        modelWords: [String],
        wordCount: Int,
        asr: CleanupAsrKind,
        deadline: ContinuousClock.Instant
    ) throws -> Set<Int> {
        let (logits, config) = try scoreLineOnQueue(words: modelWords, asr: asr, casual: false, deadline: deadline)
        guard logits.count == atoms.count else {
            throw TaggerError.missingAtomScores
        }
        let settings = config.decode(for: asr)
        var emissions = logits.map(\.action)
        if !settings.deleteOpeners {
            for index in emissions.indices {
                emissions[index][1] = -.infinity
                emissions[index][2] = -.infinity
            }
        }
        let states = CleanupActionCRF.actionCRF(config.actionCRF, keepBias: settings.keepBias)
            .gated(emissions, floor: settings.minSpanProb)
        var actions = states.map(CleanupAction.fromState)
        let paired = states.map { $0 >= 11 }
        let cores = atoms.map(\.core)
        CleanupSafety.enforce(
            words: cores,
            actions: &actions,
            paired: paired,
            terms: CleanupProtectedTerms()
        )
        CleanupSafety.neverHide(words: cores, actions: &actions)

        var deletedAtomsByWord: [Int: Int] = [:]
        var totalAtomsByWord: [Int: Int] = [:]
        for (atomIndex, wordIndex) in atomWordIndex.enumerated() {
            totalAtomsByWord[wordIndex, default: 0] += 1
            if actions[atomIndex].isDelete {
                deletedAtomsByWord[wordIndex, default: 0] += 1
            }
        }
        var hidden = Set<Int>()
        for wordIndex in 0..<wordCount {
            guard let total = totalAtomsByWord[wordIndex], total > 0 else { continue }
            if deletedAtomsByWord[wordIndex, default: 0] == total {
                hidden.insert(wordIndex)
            }
        }
        return hidden
    }

    private func scoreLineOnQueue(
        words: [String],
        asr: CleanupAsrKind,
        casual: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> ([CleanupLogits], CleanupRuntimeConfig) {
        if let injectedScorer {
            return try injectedScorer(words, asr, casual)
        }
        let state = try loadedOnQueue()
        let logits = try Self.scoreWords(
            words,
            tokenizer: state.tokenizer,
            config: state.config,
            asr: asr,
            casual: casual,
            deadline: deadline
        ) { inputIDs in
            try Self.runCoreML(model: state.model, inputIDs: inputIDs)
        }
        return (logits, state.config)
    }

    private func loadedOnQueue() throws -> Loaded {
        if let loaded { return loaded }

        let runtimeData = try Data(contentsOf: directory.appendingPathComponent(CleanupModelStore.runtimeName))
        let config = try CleanupRuntimeConfig.parse(runtimeData)
        let tokenizerData = try Data(contentsOf: directory.appendingPathComponent(CleanupModelStore.tokenizerName))
        let tokenizer = try ByteLevelBpeTokenizer.fromJSON(tokenizerData)

        if config.prefixTokens {
            for token in CleanupRuntimeConfig.requiredPrefixTokens {
                _ = try tokenizer.prefixID(token)
            }
        }

        let compiledURL = try CleanupModelStore.resolveCompiledModelURL(in: directory)
        let configuration = MLModelConfiguration()
        // CPU only: Hex measured far lower agreement on GPU/ANE for this
        // INT8 model. Correctness lock, not a preference.
        configuration.computeUnits = .cpuOnly

        let model: MLModel
        do {
            model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        } catch {
            if compiledURL.lastPathComponent.hasPrefix("CleanupTaggerV3.") {
                try? FileManager.default.removeItem(at: compiledURL)
            }
            throw error
        }

        let warmWords = CleanupAtoms(Self.warmUpLine).modelWords()
        _ = try Self.scoreWords(
            warmWords,
            tokenizer: tokenizer,
            config: config,
            asr: .qwen3,
            casual: false
        ) { ids in
            try Self.runCoreML(model: model, inputIDs: ids)
        }

        let state = Loaded(model: model, tokenizer: tokenizer, config: config)
        loaded = state
        return state
    }

    private static func runCoreML(model: MLModel, inputIDs: [Int32]) throws -> [[Float]] {
        let count = inputIDs.count
        guard count > 0 else { throw TaggerError.emptyInput }

        let ids = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = inputIDs[position]
            }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = 1
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: ids),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        let output = try model.prediction(from: input)

        return try zip(CleanupRuntimeConfig.outputs, CleanupRuntimeConfig.widths).map { name, width in
            try readHeadFlat(output, name: name, length: count, classes: width)
        }
    }

    private static func readHeadFlat(
        _ output: MLFeatureProvider,
        name: String,
        length: Int,
        classes: Int
    ) throws -> [Float] {
        guard let scores = output.featureValue(for: name)?.multiArrayValue,
              scores.shape.count == 3,
              scores.shape[0].intValue == 1,
              scores.shape[1].intValue == length,
              scores.shape[2].intValue == classes else {
            throw TaggerError.badOutputShape(name)
        }
        let rowStride = scores.strides[1].intValue
        let classStride = scores.strides[2].intValue
        var flat = [Float](repeating: 0, count: length * classes)
        if scores.dataType == .float32 {
            scores.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                for row in 0..<length {
                    let dstBase = row * classes
                    let srcBase = row * rowStride
                    for col in 0..<classes {
                        flat[dstBase + col] = buffer[srcBase + col * classStride]
                    }
                }
            }
        } else {
            for row in 0..<length {
                let dstBase = row * classes
                for col in 0..<classes {
                    flat[dstBase + col] = scores[[0, NSNumber(value: row), NSNumber(value: col)]].floatValue
                }
            }
        }
        return flat
    }
}
