#if targetEnvironment(simulator)
import Foundation
import IconiqCore
import IconiqMedia
import SwiftUI

/// `--media-check` makes one lesson video inside the real app, for the build server. Package tests
/// have no app window, so equations (WebKit) and the spoken voice can only be proven here.
/// Only the lesson plan is fixed; everything after it is the code that ships.
/// The files land in `Documents/media-check`, with `result.txt` written last.
struct MediaCheckView: View {
    @State private var status = "Making a test video…"

    var body: some View {
        Text(status).padding().task { status = await MediaCheck.run() }
    }
}

private enum MediaCheck {
    static func run() async -> String {
        let folder = URL.documentsDirectory.appending(path: "media-check")
        var report: String
        do {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            report = try await makeVideo(in: folder)
        } catch {
            report = "failed: \(error)"
        }
        do {
            try report.write(to: folder.appending(path: "result.txt"), atomically: true, encoding: .utf8)
        } catch {
            report += "\nThe report could not be saved: \(error)"
        }
        return report
    }

    private static func makeVideo(in folder: URL) async throws -> String {
        let store = FileSessionStore(root: folder.appending(path: "sessions"))
        let session = SessionMeta(title: "Free fall", duration: 60, phase: .needsMedia, engine: .nemotron)
        try await store.save(session)
        try await store.append(transcript, to: session.id)
        let pipeline = MediaPipeline(store: store, llm: FixedPlan(), config: MediaPipelineConfig(fps: 15))

        var last = "no stage"
        var finished: MediaResult?
        for await stage in await pipeline.produce(session: session.id) {
            last = "\(stage)"
            if case .finished(let result) = stage { finished = result }
        }
        let media = try await store.mediaDirectory(session.id)
        for name in ["video.mp4", "stills", "manifest.json"] {
            let source = media.appending(path: name)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
            }
        }
        guard let finished else { return "failed: \(last)" }
        guard finished.droppedScenes == 0 else { return "failed: \(finished.droppedScenes) scene(s) were dropped" }
        return "ok: \(finished.stills.count) scenes, \(Int(finished.videoDuration)) seconds"
    }

    private static let transcript: [TranscriptSegment] = [
        "A falling object speeds up by 9.8 metres per second every second.",
        "Distance fallen is one half times g times t squared, so after 2 seconds it has fallen 19.6 metres.",
        "Without air, a heavy ball and a light ball land together.",
    ].enumerated().map { index, text in
        TranscriptSegment(id: index + 1, words: text.split(separator: " ").enumerated().map { position, word in
            TranscriptWord(text: String(word), start: Double(index * 10 + position) * 0.4, end: Double(index * 10 + position) * 0.4 + 0.3)
        })
    }

    private struct FixedPlan: LLMCompleting {
        func models() async throws -> [LLMModel] { [] }

        func complete(_ request: LLMRequest) async throws -> String {
            #"""
            {"version":1,"title":"Free fall","scenes":[
            {"id":"s1","purpose":"keyTerms","heading":"Why things speed up as they fall",
             "narration":["Today we find out how far something falls.","Gravity makes it faster by 9.8 metres per second, every second."],
             "sources":[1],"content":{"bullets":[{"id":"e1","text":"Goal: predict how far an object falls"},{"id":"e2","text":"Gravity adds 9.8 m/s every second"}]},
             "reveals":[{"element":"e1","sentence":0},{"element":"e2","sentence":1}],"altText":"The goal and the meaning of gravity."},
            {"id":"s2","purpose":"example","heading":"How far in 2 seconds?",
             "narration":["Start with the distance formula.","Put in the numbers.","The object has fallen 19.6 metres."],
             "sources":[1,2],"content":{"equation":{"problem":"An object falls from rest for 2 seconds.",
              "steps":[{"id":"e1","latex":"d = \\frac{1}{2} g t^2"},{"id":"e2","latex":"d = \\frac{1}{2} \\times 9.8 \\times 2^2"}],"answer":"d = 19.6 metres"}},
             "reveals":[{"element":"e1","sentence":0},{"element":"e2","sentence":1},{"element":"answer","sentence":2}],
             "altText":"The distance formula worked out for 2 seconds, giving 19.6 metres."},
            {"id":"s3","purpose":"claim","heading":"What happens on the way down",
             "narration":["The object is let go, gravity pulls, and the speed grows."],
             "sources":[1],"content":{"flow":{"nodes":[{"id":"n1","text":"Let go"},{"id":"n2","text":"Gravity pulls"},{"id":"n3","text":"Speed grows"}],
              "edges":[{"from":"n1","to":"n2"},{"from":"n2","to":"n3","label":"each second"}]}},
             "reveals":[],"altText":"Let go, gravity pulls, speed grows."},
            {"id":"s4","purpose":"check","heading":"Check yourself",
             "narration":["Without air, which lands first, a heavy ball or a light one?","Neither. They land together."],
             "sources":[3],"content":{"check":{"question":"Without air, which ball lands first: heavy or light?","answer":"Neither. They land together."}},
             "reveals":[{"element":"answer","sentence":1}],"altText":"A question about two falling balls. They land together."}
            ]}
            """#
        }
    }
}
#endif
