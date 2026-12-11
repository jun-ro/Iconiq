import AVFoundation
import CoreGraphics
import Foundation
import UIKit
@testable import IconiqCore
@testable import IconiqMedia

enum MediaTestData {
    static func segment(_ id: Int, _ text: String) -> TranscriptSegment {
        TranscriptSegment(id: id, words: text.split(separator: " ").map {
            TranscriptWord(text: String($0), start: 0, end: 1)
        })
    }

    static var segments: [TranscriptSegment] {
        [
            segment(1, "Photosynthesis converts sunlight water and carbon dioxide into glucose and oxygen in chloroplasts"),
            segment(2, "Plants take in 6 water molecules and 6 carbon dioxide molecules during photosynthesis"),
            segment(3, "The balanced equation is 6 CO2 plus 6 H2O arrow C6H12O6 plus 6 O2"),
            segment(4, "Energy captured is 2870 kilojoules per mole of glucose in sunlight"),
            segment(5, "Light intensity 200 400 600 raises rate 2 5 8 in the graph experiment"),
            segment(6, "Stages are 1 light reaction then 2 Calvin cycle then 3 glucose release in order"),
            segment(7, "The light reaction splits 12 water releases 6 oxygen and makes ATP"),
            segment(8, "Comparison shows inputs 6 water outputs 6 oxygen and glucose 1"),
            segment(9, "Recall question asks how many water molecules are split in the light reaction 12"),
        ]
    }

    static var notes: LectureNotes {
        LectureNotes(title: "Photosynthesis", revision: 1, sections: [
            NoteSection(id: "sec1", title: "Overview", bullets: [
                NoteBullet(id: "b1", text: "Plants take in 6 water molecules", sources: [2]),
                NoteBullet(id: "b2", text: "The light reaction splits 12 water", sources: [7]),
            ]),
        ], coveredThrough: 9)
    }

    /// One scene per content kind, all numbers grounded in `segments`.
    static var plan: ScenePlan {
        ScenePlan(title: "Photosynthesis", scenes: [
            TeachingScene(id: "s1", purpose: .keyTerms, heading: "The goal",
                narration: ["Today we see how plants turn sunlight into glucose.", "Chlorophyll sits in chloroplasts."],
                sources: [1, 2],
                content: SceneContent(bullets: [
                    SceneItem(id: "e1", text: "Chlorophyll sits in chloroplasts"),
                    SceneItem(id: "e2", text: "Water and carbon dioxide enter"),
                    SceneItem(id: "e3", text: "Glucose and oxygen come out"),
                ]),
                reveals: [Reveal(element: "e1", sentence: 0), Reveal(element: "e2", sentence: 1)],
                altText: "Goal of photosynthesis with three key terms."),
            TeachingScene(id: "s2", purpose: .example, heading: "Balanced equation",
                narration: ["Six carbon dioxide plus six water make glucose and oxygen."],
                sources: [3, 4],
                content: SceneContent(equation: WorkedEquation(
                    problem: "Balance the inputs and outputs.",
                    steps: [
                        WorkedEquation.Step(id: "e1", latex: "6CO_2 + 6H_2O"),
                        WorkedEquation.Step(id: "e2", latex: "\\rightarrow C_6H_{12}O_6 + 6O_2"),
                    ],
                    answer: "Glucose plus oxygen, energy 2870.")),
                reveals: [Reveal(element: "e1", sentence: 0), Reveal(element: "e2", sentence: 0)],
                altText: "Balanced equation with 6 carbon dioxide and 6 water giving glucose and 6 oxygen."),
            TeachingScene(id: "s3", purpose: .claim, heading: "More light, faster rate",
                narration: ["As light rises the rate climbs too."],
                sources: [5],
                content: SceneContent(graph: SceneGraph(
                    xLabel: "Light intensity", yLabel: "Rate",
                    xRange: [0, 600], yRange: [0, 10],
                    series: [SceneGraph.Series(id: "g1", label: "Rate vs light", kind: .points,
                                                points: [[200, 2], [400, 5], [600, 8]])])),
                reveals: [Reveal(element: "g1", sentence: 0)],
                altText: "Graph of rate rising with light intensity 200 to 600."),
            TeachingScene(id: "s4", purpose: .claim, heading: "How it flows",
                narration: ["Sunlight drives water splitting, then carbon becomes glucose."],
                sources: [2, 7],
                content: SceneContent(flow: SceneFlow(
                    nodes: [SceneItem(id: "n1", text: "Sunlight"), SceneItem(id: "n2", text: "Water split"),
                            SceneItem(id: "n3", text: "Glucose made")],
                    edges: [SceneFlow.Edge(from: "n1", to: "n2", label: "drives"),
                            SceneFlow.Edge(from: "n2", to: "n3", label: "then")])),
                reveals: [Reveal(element: "n1", sentence: 0), Reveal(element: "n2", sentence: 0)],
                altText: "Flow from sunlight to water splitting to glucose."),
            TeachingScene(id: "s5", purpose: .claim, heading: "Three stages",
                narration: ["There are three stages in order."],
                sources: [6],
                content: SceneContent(timeline: [
                    SceneItem(id: "e1", text: "Light reaction", label: "Stage 1"),
                    SceneItem(id: "e2", text: "Calvin cycle", label: "Stage 2"),
                    SceneItem(id: "e3", text: "Glucose release", label: "Stage 3"),
                ]),
                reveals: [Reveal(element: "e1", sentence: 0)],
                altText: "Timeline of stage 1 light reaction, stage 2 Calvin cycle, stage 3 glucose release."),
            TeachingScene(id: "s6", purpose: .example, heading: "Inputs and outputs",
                narration: ["Compare what goes in with what comes out."],
                sources: [7, 8],
                content: SceneContent(comparison: SceneTable(
                    columns: ["Stage", "Input", "Output"],
                    rows: [SceneTable.Row(id: "r1", cells: ["Light", "12 water", "6 oxygen"]),
                           SceneTable.Row(id: "r2", cells: ["Cycle", "6 carbon dioxide", "1 glucose"])])),
                reveals: [Reveal(element: "r1", sentence: 0)],
                altText: "Table comparing 12 water in and 6 oxygen out with 6 carbon dioxide in and 1 glucose out."),
            TeachingScene(id: "s7", purpose: .check, heading: "Check yourself",
                narration: ["How many waters does the light reaction split?"],
                sources: [7, 9],
                content: SceneContent(check: RecallCheck(
                    question: "How many water molecules are split?",
                    answer: "12 water molecules are split.")),
                altText: "Recall question about 12 water molecules."),
        ])
    }

    static var planJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try! encoder.encode(plan)
        return String(data: data, encoding: .utf8)!
    }
}

final class FakeLLM: LLMCompleting, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private(set) var requests: [LLMRequest] = []

    init(replies: [String]) { self.replies = replies }

    var callCount: Int { lock.lock(); defer { lock.unlock() }; return requests.count }

    func complete(_ request: LLMRequest) async throws -> String {
        lock.lock()
        requests.append(request)
        let reply = replies.count > 1 ? replies.removeFirst() : (replies.first ?? "{}")
        lock.unlock()
        return reply
    }

    func models() async throws -> [LLMModel] { [] }
}

/// Writes real (silent) CAF files at the speech-narrator format, with measured durations,
/// so pipeline/video tests exercise real audio muxing without depending on simulator voices.
final class SilentNarrator: SentenceNarrating, @unchecked Sendable {
    var delayPerSentence: TimeInterval
    private let lock = NSLock()
    private(set) var completedKeys: [String] = []
    private(set) var callCount = 0

    init(delayPerSentence: TimeInterval = 0) { self.delayPerSentence = delayPerSentence }

    func count(for key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return completedKeys.filter { $0 == key }.count
    }

    func narrate(sentences: [String], into directory: URL, prefix: String, language: String?) async throws -> [SentenceAudio] {
        lock.lock(); callCount += 1; lock.unlock()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var out: [SentenceAudio] = []
        for (index, sentence) in sentences.enumerated() {
            if Task.isCancelled { throw NarratorError.cancelled }
            if delayPerSentence > 0 {
                try await Task.sleep(nanoseconds: UInt64(delayPerSentence * 1_000_000_000))
            }
            let words = max(1, sentence.split(separator: " ").count)
            let duration = max(0.5, Double(words) * 0.28)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
            let fileURL = directory.appendingPathComponent("\(prefix)_\(index).caf")
            let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
            let frames = AVAudioFrameCount(duration * 44_100)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames // zero-filled silence
            try file.write(from: buffer)
            lock.lock(); completedKeys.append("\(prefix)_\(index)"); lock.unlock()
            out.append(SentenceAudio(index: index, text: sentence, spokenText: sentence, fileURL: fileURL, duration: duration))
        }
        return out
    }
}

/// Deterministic text-tile equation stand-in for pipeline tests (the real KaTeX path has its own test).
struct FakeEquationRenderer: EquationRendering {
    func render(latex: String) async throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 140), format: format)
        let image = renderer.image { _ in
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 44, weight: .bold),
                .foregroundColor: UIColor(red: 1, green: 0.953, blue: 0.878, alpha: 1),
            ]
            (latex as NSString).draw(at: CGPoint(x: 16, y: 44), withAttributes: attrs)
        }
        guard let cg = image.cgImage else { throw EquationRendererError.snapshotFailed("fake tile") }
        return cg
    }
}

final class FakeSessionStore: SessionStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var metas: [UUID: SessionMeta] = [:]
    private var transcripts: [UUID: [TranscriptSegment]] = [:]
    private var notesByID: [UUID: LectureNotes] = [:]
    private var plans: [UUID: ScenePlan] = [:]
    let root: URL

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("iconiq-media-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func seed(_ meta: SessionMeta, transcript: [TranscriptSegment], notes: LectureNotes) {
        lock.lock(); defer { lock.unlock() }
        metas[meta.id] = meta; transcripts[meta.id] = transcript; notesByID[meta.id] = notes
    }

    func list() async throws -> [SessionMeta] { lock.lock(); defer { lock.unlock() }; return Array(metas.values) }
    func load(_ id: UUID) async throws -> SessionMeta {
        lock.lock(); defer { lock.unlock() }
        guard let meta = metas[id] else { throw FakeStoreError.missing }
        return meta
    }
    func save(_ meta: SessionMeta) async throws { lock.lock(); metas[meta.id] = meta; lock.unlock() }
    func delete(_ id: UUID) async throws { lock.lock(); metas[id] = nil; lock.unlock() }
    func append(_ segments: [TranscriptSegment], to id: UUID) async throws {
        lock.lock(); transcripts[id, default: []].append(contentsOf: segments); lock.unlock()
    }
    func transcript(_ id: UUID) async throws -> [TranscriptSegment] {
        lock.lock(); defer { lock.unlock() }; return transcripts[id] ?? []
    }
    func notes(_ id: UUID) async throws -> LectureNotes? {
        lock.lock(); defer { lock.unlock() }; return notesByID[id]
    }
    func save(_ notes: LectureNotes, for id: UUID) async throws {
        lock.lock(); notesByID[id] = notes; lock.unlock()
    }
    func plan(_ id: UUID) async throws -> ScenePlan? {
        lock.lock(); defer { lock.unlock() }; return plans[id]
    }
    func save(_ plan: ScenePlan, for id: UUID) async throws {
        lock.lock(); plans[id] = plan; lock.unlock()
    }
    func mediaDirectory(_ id: UUID) async throws -> URL {
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("media")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func voices() async throws -> [VoiceProfile] { [] }
    func save(_ voices: [VoiceProfile]) async throws {}

    enum FakeStoreError: Error { case missing }
}

func makeMeta(id: UUID = UUID()) -> SessionMeta {
    SessionMeta(id: id, title: "Photosynthesis", duration: 600, phase: .needsMedia, engine: .apple)
}

/// Distinct-color count of a CGImage, to prove a frame actually drew something.
func distinctColors(_ image: CGImage) -> Int {
    let w = image.width, h = image.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var seen = Set<UInt32>()
    var i = 0
    while i < pixels.count {
        seen.insert(UInt32(pixels[i]) << 24 | UInt32(pixels[i + 1]) << 16 | UInt32(pixels[i + 2]) << 8 | UInt32(pixels[i + 3]))
        i += 4 * 37 // sample
    }
    return seen.count
}
