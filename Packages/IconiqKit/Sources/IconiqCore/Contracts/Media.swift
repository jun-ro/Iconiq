import Foundation

public struct ScenePlan: Codable, Hashable, Sendable {
    public static let currentVersion = 1
    public var version: Int
    public var title: String
    public var scenes: [TeachingScene]

    public init(version: Int = ScenePlan.currentVersion, title: String, scenes: [TeachingScene]) {
        self.version = version
        self.title = title
        self.scenes = scenes
    }
}

public struct TeachingScene: Codable, Hashable, Identifiable, Sendable {
    public enum Purpose: String, Codable, Sendable {
        case keyTerms, claim, example, check
    }

    public var id: String
    public var purpose: Purpose
    public var heading: String
    /// One sentence per entry. Durations come from the recorded narration.
    public var narration: [String]
    /// Transcript segments that support the scene. Never empty.
    public var sources: [Int]
    public var content: SceneContent
    /// Order in which elements appear.
    public var reveals: [Reveal]
    public var altText: String

    public init(
        id: String, purpose: Purpose, heading: String, narration: [String], sources: [Int],
        content: SceneContent, reveals: [Reveal] = [], altText: String
    ) {
        self.id = id
        self.purpose = purpose
        self.heading = heading
        self.narration = narration
        self.sources = sources
        self.content = content
        self.reveals = reveals
        self.altText = altText
    }
}

public struct Reveal: Codable, Hashable, Sendable {
    public var element: String
    /// Index into `narration`.
    public var sentence: Int

    public init(element: String, sentence: Int) {
        self.element = element
        self.sentence = sentence
    }
}

/// Exactly one field is set. Optional fields keep the JSON simple for language models:
/// `"content":{"bullets":[{"id":"e1","text":"..."}]}`.
public struct SceneContent: Codable, Hashable, Sendable {
    public var bullets: [SceneItem]?
    public var equation: WorkedEquation?
    public var graph: SceneGraph?
    public var flow: SceneFlow?
    public var timeline: [SceneItem]?
    public var comparison: SceneTable?
    public var check: RecallCheck?

    public init(
        bullets: [SceneItem]? = nil, equation: WorkedEquation? = nil, graph: SceneGraph? = nil,
        flow: SceneFlow? = nil, timeline: [SceneItem]? = nil, comparison: SceneTable? = nil,
        check: RecallCheck? = nil
    ) {
        self.bullets = bullets
        self.equation = equation
        self.graph = graph
        self.flow = flow
        self.timeline = timeline
        self.comparison = comparison
        self.check = check
    }
}

public struct SceneItem: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var text: String
    /// Short label such as a date. Used by timelines.
    public var label: String?

    public init(id: String, text: String, label: String? = nil) {
        self.id = id
        self.text = text
        self.label = label
    }
}

public struct WorkedEquation: Codable, Hashable, Sendable {
    public struct Step: Codable, Hashable, Identifiable, Sendable {
        public var id: String
        public var latex: String

        public init(id: String, latex: String) {
            self.id = id
            self.latex = latex
        }
    }

    public var problem: String
    public var steps: [Step]
    public var answer: String

    public init(problem: String, steps: [Step], answer: String) {
        self.problem = problem
        self.steps = steps
        self.answer = answer
    }
}

public struct SceneGraph: Codable, Hashable, Sendable {
    public struct Series: Codable, Hashable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// `[a, b]`: a*x + b
            case linear
            /// `[a, b, c]`: a*x^2 + b*x + c
            case quadratic
            /// `[a, b]`: a * e^(b*x)
            case exponential
            /// `[a, b, c]`: a * sin(b*x + c)
            case sine
            /// Uses `points`.
            case points
        }

        public var id: String
        public var label: String
        public var kind: Kind
        public var coefficients: [Double]?
        /// `[x, y]` pairs.
        public var points: [[Double]]?

        public init(id: String, label: String, kind: Kind, coefficients: [Double]? = nil, points: [[Double]]? = nil) {
            self.id = id
            self.label = label
            self.kind = kind
            self.coefficients = coefficients
            self.points = points
        }
    }

    public var xLabel: String
    public var yLabel: String
    /// `[min, max]`
    public var xRange: [Double]
    public var yRange: [Double]
    public var series: [Series]

    public init(xLabel: String, yLabel: String, xRange: [Double], yRange: [Double], series: [Series]) {
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.xRange = xRange
        self.yRange = yRange
        self.series = series
    }
}

public struct SceneFlow: Codable, Hashable, Sendable {
    public struct Edge: Codable, Hashable, Sendable {
        public var from: String
        public var to: String
        public var label: String?

        public init(from: String, to: String, label: String? = nil) {
            self.from = from
            self.to = to
            self.label = label
        }
    }

    public var nodes: [SceneItem]
    public var edges: [Edge]

    public init(nodes: [SceneItem], edges: [Edge]) {
        self.nodes = nodes
        self.edges = edges
    }
}

public struct SceneTable: Codable, Hashable, Sendable {
    public struct Row: Codable, Hashable, Identifiable, Sendable {
        public var id: String
        public var cells: [String]

        public init(id: String, cells: [String]) {
            self.id = id
            self.cells = cells
        }
    }

    public var columns: [String]
    public var rows: [Row]

    public init(columns: [String], rows: [Row]) {
        self.columns = columns
        self.rows = rows
    }
}

public struct RecallCheck: Codable, Hashable, Sendable {
    public var question: String
    public var answer: String

    public init(question: String, answer: String) {
        self.question = question
        self.answer = answer
    }
}

public enum MediaStage: Equatable, Sendable {
    case planning
    case narrating(done: Int, total: Int)
    case rendering(done: Int, total: Int)
    /// Work is saved and continues when the app is active.
    case paused
    case finished(MediaResult)
    case failed(String)
}

public struct MediaResult: Codable, Equatable, Sendable {
    public struct Still: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var fileName: String
        public var altText: String

        public init(id: String, fileName: String, altText: String) {
            self.id = id
            self.fileName = fileName
            self.altText = altText
        }
    }

    /// File names inside the session's media folder.
    public var videoFileName: String?
    public var videoDuration: TimeInterval
    public var stills: [Still]
    /// Scenes left out because they failed a check.
    public var droppedScenes: Int

    public init(videoFileName: String?, videoDuration: TimeInterval = 0, stills: [Still], droppedScenes: Int = 0) {
        self.videoFileName = videoFileName
        self.videoDuration = videoDuration
        self.stills = stills
        self.droppedScenes = droppedScenes
    }
}

public protocol MediaProducing: Sendable {
    /// Starts or resumes. Safe to call again for the same session. If media is already finished, emits
    /// `.finished` and ends without new work.
    func produce(session: UUID) async -> AsyncStream<MediaStage>
    func cancel(session: UUID) async
}
