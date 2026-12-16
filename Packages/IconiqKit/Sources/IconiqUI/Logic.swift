import Foundation
import IconiqCore

// MARK: - Small pure helpers (unit-tested)

enum IQFormat {
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// "48 min", "1 h 12 min", "2 min 40 s"
    static func durationWords(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return m == 0 ? "\(h) h" : "\(h) h \(m) min" }
        if m > 0 { return s == 0 ? "\(m) min" : "\(m) min \(s) s" }
        return "\(s) s"
    }

    static func bytes(_ value: Int64?) -> String {
        guard let value else { return "Download size unknown" }
        if value >= 1_000_000 { return "~\(value / 1_000_000) MB" }
        if value >= 1_000 { return "~\(value / 1_000) KB" }
        return "\(value) B"
    }
}

// MARK: - Word styling

enum WordRole: Equatable {
    case settled        // bright
    case current        // brightest, newest word
    case partial        // unsettled tail, dimmed
    case otherSpeaker   // dimmer + smaller when following one voice
    case hidden         // filler/stutter hidden by cleanup
}

struct StyledWord: Equatable {
    var text: String
    var role: WordRole
    var index: Int
}

enum WordStyler {
    static func styledWords(
        segment: TranscriptSegment,
        hidden: Set<Int>,
        focusedSlot: Int?,
        isCurrentSegment: Bool,
        currentWordIndex: Int? = nil
    ) -> [StyledWord] {
        let current = currentWordIndex ?? (isCurrentSegment ? segment.words.count - 1 : nil)
        return segment.words.enumerated().map { index, word in
            if hidden.contains(index) {
                return StyledWord(text: word.text, role: .hidden, index: index)
            }
            if let focusedSlot, case .slot(let slot) = word.speaker, slot != focusedSlot {
                return StyledWord(text: word.text, role: .otherSpeaker, index: index)
            }
            if isCurrentSegment, index == current {
                return StyledWord(text: word.text, role: .current, index: index)
            }
            return StyledWord(text: word.text, role: .settled, index: index)
        }
    }

    /// Opacity for a whole segment line in the lyric stack (mockup `.ly` rules).
    static func segmentOpacity(isCurrent: Bool, containsOtherSpeaker: Bool, focused: Bool) -> Double {
        if focused && containsOtherSpeaker { return isCurrent ? 0.55 : 0.32 }
        return isCurrent ? 1.0 : 0.38
    }

    static func wordOpacity(_ role: WordRole) -> Double {
        switch role {
        case .settled: 1.0
        case .current: 1.0
        case .partial: 0.45
        case .otherSpeaker: 0.85
        case .hidden: 0.0
        }
    }
}

// MARK: - Hold to finish

enum HoldOutcome: Equatable { case none, finished, quickTap, cancelled }

struct HoldController {
    var progress: Double = 0
    private(set) var isHolding = false
    private(set) var holdDuration: Double = 0
    private(set) var didFinish = false

    mutating func begin() {
        progress = 0
        isHolding = true
        holdDuration = 0
        didFinish = false
    }

    mutating func update(dt: Double) -> HoldOutcome {
        if didFinish { return .finished }
        if isHolding {
            holdDuration += dt
            progress = min(1, progress + dt / IQHold.duration)
            if progress >= 1 {
                isHolding = false
                didFinish = true
                return .finished
            }
        } else if progress > 0 {
            progress = max(0, progress - dt * 6)
        }
        return .none
    }

    mutating func end() -> HoldOutcome {
        let wasHolding = isHolding
        isHolding = false
        if didFinish { return .finished }
        if wasHolding && holdDuration < IQHold.quickTap && progress < 0.35 {
            progress = 0
            return .quickTap
        }
        return .cancelled // progress decays in update()
    }

    mutating func reset() { progress = 0; isHolding = false; holdDuration = 0; didFinish = false }
}

enum IQHold {
    static let duration: Double = 0.5
    static let quickTap: Double = 0.3
}

// MARK: - Auto-scroll follow state

struct ScrollFollowState: Equatable {
    var isFollowing = true
    mutating func userScrolled() { isFollowing = false }
    mutating func resume() { isFollowing = true }
    /// New content does not change the follow choice.
    func onNewContent() {}
}

// MARK: - Visualizer height (mirrors mockup `ascii()`)

enum VisualizerMath {
    static let columns = 46
    static let maxRows = 19.0

    static func height(column x: Int, columns: Int = columns, level: Double, time: Double) -> Double {
        let u = columns <= 1 ? 0.5 : Double(x) / Double(columns - 1)
        let v = abs(2 * u - 1)
        let env = 0.15 + 0.85 * pow(v, 1.45)          // valley: taller at edges
        let n = 0.5 + 0.24 * sin(u * 9 + time * 2.1) + 0.17 * sin(u * 21 - time * 3.4) + 0.13 * sin(u * 43 + time * 6.2)
        let h = 1.1 + env * (0.86 + 0.2 * u) * maxRows * (0.1 + level * (0.28 + 0.72 * n))
        return min(maxRows, max(0, h))
    }

    /// True when a cell falls inside the clear gap around the liquid buttons.
    static func inButtonGap(x: Double, yFromBottom: Double, width: Double, height: Double, split: Double) -> Bool {
        let scale = width / 318
        let cx = width / 2
        let cyBottom = height * (106.0 / 200.0) // button centre in bottom-up coords approx.
        let sideBottom = height * (108.0 / 200.0)
        let dx = abs(x - cx)
        let dy = yFromBottom - cyBottom
        let centerRadius = 62 * scale
        if dx * dx + dy * dy < centerRadius * centerRadius { return true }
        let sep = 92 * max(split, 0) * scale
        let sideX = dx - sep
        let sideY = yFromBottom - sideBottom
        let sideRadius = 45 * scale
        return sideX * sideX + sideY * sideY < sideRadius * sideRadius
    }
}

let asciiRamp: [Character] = Array(" .:-=+*%#@")
let asciiEdge: [Character] = Array("@#%&*+")

// MARK: - Session grouping

enum SessionGrouping {
    static func sections(sessions: [SessionMeta], now: Date = Date()) -> [(title: String, items: [SessionMeta])] {
        let cal = Calendar.current
        var today: [SessionMeta] = [], yesterday: [SessionMeta] = [], earlier: [SessionMeta] = []
        for s in sessions {
            if cal.isDateInToday(s.createdAt) { today.append(s) }
            else if cal.isDateInYesterday(s.createdAt) { yesterday.append(s) }
            else { earlier.append(s) }
        }
        var out: [(String, [SessionMeta])] = []
        if !today.isEmpty { out.append(("Today", today)) }
        if !yesterday.isEmpty { out.append(("Yesterday", yesterday)) }
        if !earlier.isEmpty { out.append(("Earlier", earlier)) }
        return out
    }
}

// MARK: - Plain error text (what happened + what to do next)

enum PlainError {
    static func text(_ error: Error) -> String {
        if let e = error as? SpeechError { return text(e) }
        if let e = error as? LLMError { return text(e) }
        if let e = error as? SyncError { return text(e) }
        if let e = error as? CoordinatorError {
            switch e {
            case .sessionAlreadyLive: return "A lecture is already recording."
            case .notEnoughCleanSpeech: return "Not enough clear speech from this person yet. Try again in a minute."
            }
        }
        if let message = (error as? LocalizedError)?.errorDescription { return message }
        return "Something went wrong. Try again."
    }
    static func text(_ e: SpeechError) -> String {
        switch e {
        case .microphoneDenied: return "Microphone access is off. Turn it on in Settings, then tap Start again."
        case .speechPermissionDenied: return "Speech recognition access is off. Turn it on in Settings, then tap Start again."
        case .engineUnavailable: return "Speech is not available right now. Tap Start again in a minute."
        case .languageUnsupported: return "This language is not supported yet. Change your phone language and try again."
        case .modelMissing: return "A speech model still needs downloading. Open Settings to download it."
        case .modelFailed(let m): return m.isEmpty ? "The speech model failed. Open Settings and download it again." : m
        }
    }
    static func text(_ e: LLMError) -> String {
        switch e {
        case .notConfigured: return "No notes provider is set up. Add one in Settings."
        case .unauthorized: return "That API key was refused. Paste a new key in Settings."
        case .refused(let m): return m.isEmpty ? "The provider refused this request. Try another provider or model in Settings." : m
        case .rateLimited: return "The provider is busy. Notes will retry by themselves."
        case .offline: return "No internet. Notes will send when you are back online."
        case .server(let s): return "The provider had a server error (\(s)). Notes will retry by themselves."
        case .truncated, .invalidResponse: return "The provider reply could not be read. Tap Retry notes."
        }
    }
    static func text(_ e: SyncError) -> String {
        switch e {
        case .notConfigured: return "Sync is not set up yet. Fill in the folder details, then tap Test."
        case .insecureAddress: return "The address must start with https. Fix it, then tap Test."
        case .unauthorized: return "The user name or password was refused. Check them, then tap Test."
        case .unreachable: return "That computer is not reachable. Wake it, check Tailscale, then tap Test."
        case .storageFull: return "The sync folder is full. Free space there, then tap Test."
        case .server(let s): return "The sync server had an error (\(s)). Tap Test again."
        case .signInFailed(let m): return m.isEmpty ? "Sign-in did not finish. Tap Test and try again." : m
        }
    }
    static func notesStatus(_ s: NotesStatus) -> String? {
        switch s {
        case .off: return "Notes are off. Add a provider in Settings — recording still works."
        case .idle: return nil
        case .updating: return "Making notes…"
        case .waitingForNetwork: return "Notes will send when you are back online."
        case .retrying: return "Notes will retry soon."
        case .failed(let e): return text(e)
        }
    }
}

// MARK: - Provider presets

enum ProviderDefaults {
    private static func url(_ s: String) -> URL { URL(string: s) ?? URL(fileURLWithPath: "/") }

    static func baseURL(for preset: ProviderSettings.Preset) -> URL {
        switch preset {
        case .openCodeGo: return url("https://opencode.ai/inference/go/openai/v1")
        case .openCodeZen: return url("https://opencode.ai/inference/openai/v1")
        case .openRouter: return url("https://openrouter.ai/api/v1")
        case .custom: return url("https://your-server.example/v1")
        }
    }
    static func model(for preset: ProviderSettings.Preset) -> String {
        switch preset {
        case .openCodeGo, .openCodeZen: return "deepseek-v4.1-flash"
        case .openRouter: return "openai/gpt-4o-mini"
        case .custom: return ""
        }
    }
    static func displayName(for preset: ProviderSettings.Preset) -> String {
        switch preset {
        case .openCodeGo: return "OpenCode Go"
        case .openCodeZen: return "OpenCode Zen"
        case .openRouter: return "OpenRouter"
        case .custom: return "Custom"
        }
    }
    static let order: [ProviderSettings.Preset] = [.openCodeGo, .openCodeZen, .openRouter, .custom]
}

// MARK: - LaTeX → readable Unicode (small converter, no dependencies)

enum LatexConverter {
    private static let symbols: [String: String] = [
        "\\alpha": "α", "\\beta": "β", "\\gamma": "γ", "\\delta": "δ", "\\epsilon": "ε",
        "\\theta": "θ", "\\lambda": "λ", "\\mu": "μ", "\\pi": "π", "\\rho": "ρ", "\\sigma": "σ",
        "\\tau": "τ", "\\phi": "φ", "\\omega": "ω", "\\Delta": "Δ", "\\Sigma": "Σ", "\\Omega": "Ω",
        "\\times": "×", "\\cdot": "·", "\\div": "÷", "\\leq": "≤", "\\geq": "≥", "\\neq": "≠",
        "\\infty": "∞", "\\approx": "≈", "\\pm": "±", "\\rightarrow": "→", "\\leftarrow": "←",
        "\\Rightarrow": "⇒", "\\Leftrightarrow": "⇔", "\\sum": "∑", "\\prod": "∏", "\\int": "∫",
        "\\le": "≤", "\\ge": "≥", "\\ne": "≠", "\\to": "→", "\\in": "∈", "\\mid": "|", "\\partial": "∂",
        "\\nabla": "∇", "\\cup": "∪", "\\cap": "∩", "\\subset": "⊂", "\\forall": "∀", "\\exists": "∃",
        "\\neg": "¬", "\\ldots": "…", "\\cdots": "⋯", "\\dots": "…", "\\left": "", "\\right": "", "\\quad": " ", "\\qquad": "  ",
        "\\sqrt": "√", "\\degree": "°", "\\percent": "%", "\\euro": "€", "\\pound": "£",
    ]
    private static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "n": "ⁿ", "x": "ˣ", "i": "ⁱ",
    ]
    private static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ",
        "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
    ]

    /// Longest first, so `\\leftarrow` is not read as `\\left` or `\\le`.
    private static let orderedSymbols = symbols.sorted { $0.key.count > $1.key.count }

    /// Converts only the parts marked as maths, so "$5 and $10" stays money.
    static func convert(_ input: String) -> String {
        let pattern = #"\$\$(.+?)\$\$|\$(?!\s)([^$]+?)(?<!\s)\$(?!\d)|\\\((.+?)\\\)|\\\[(.+?)\\\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let whole = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: whole.length))
        if matches.isEmpty {
            // Some models forget the dollar signs.
            let looksLikeMaths = input.contains("\\") || input.range(of: #"[\^_]\{|\^\w"#, options: .regularExpression) != nil
            return looksLikeMaths ? math(input) : input
        }
        var out = ""
        var position = 0
        for match in matches {
            out += whole.substring(with: NSRange(location: position, length: match.range.location - position))
            for group in 1...4 where match.range(at: group).location != NSNotFound {
                out += math(whole.substring(with: match.range(at: group)))
            }
            position = match.range.location + match.range.length
        }
        return out + whole.substring(from: position)
    }

    private static func math(_ input: String) -> String {
        var s = input
        s = processFractions(s)
        s = processDelimited(s, command: "\\sqrt") { "√(" + $0 + ")" }
        s = processDelimited(s, command: "\\text") { $0 }
        s = processDelimited(s, command: "\\operatorname") { $0 }
        s = processScripts(s)
        for (cmd, sym) in orderedSymbols where cmd != "\\sqrt" {
            s = s.replacingOccurrences(of: cmd, with: sym)
        }
        s = s.replacingOccurrences(of: "\\,", with: " ")
        s = s.replacingOccurrences(of: "\\;", with: " ")
        s = s.replacingOccurrences(of: "\\:", with: " ")
        s = s.replacingOccurrences(of: "\\!", with: "")
        s = s.replacingOccurrences(of: "~", with: " ")
        s = s.replacingOccurrences(of: "{", with: "")
        s = s.replacingOccurrences(of: "}", with: "")
        s = s.replacingOccurrences(of: "\\", with: "")
        return collapseSpaces(s)
    }

    private static func collapseSpaces(_ s: String) -> String {
        var out = ""
        var lastSpace = false
        for ch in s {
            if ch == " " { if !lastSpace { out.append(ch) }; lastSpace = true }
            else { out.append(ch); lastSpace = false }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Rewrites \frac{a}{b} (innermost first) to a⁄b.
    private static func processFractions(_ s: String) -> String {
        var result = s
        while let range = result.range(of: "\\frac") ?? result.range(of: "\\dfrac") {
            let after = result.index(range.upperBound, offsetBy: 0)
            guard let (num, afterNum) = readGroup(result, from: after),
                  let (den, afterDen) = readGroup(result, from: afterNum) else { break }
            let needsParens: (String) -> Bool = { t in t.contains(where: { "+-*/= ".contains($0) }) }
            let n = needsParens(num) ? "(\(math(num)))" : math(num)
            let d = needsParens(den) ? "(\(math(den)))" : math(den)
            result.replaceSubrange(range.lowerBound..<afterDen, with: "\(n)⁄\(d)")
        }
        return result
    }

    private static func processDelimited(_ s: String, command: String, _ wrap: (String) -> String) -> String {
        var result = s
        while let range = result.range(of: command) {
            guard let (inner, after) = readGroup(result, from: range.upperBound) else { break }
            result.replaceSubrange(range.lowerBound..<after, with: wrap(math(inner)))
        }
        return result
    }

    private static func readGroup(_ s: String, from start: String.Index) -> (String, String.Index)? {
        var i = start
        while i < s.endIndex, s[i] == " " { i = s.index(after: i) }
        guard i < s.endIndex, s[i] == "{" else { return nil }
        var depth = 0
        var j = i
        while j < s.endIndex {
            if s[j] == "{" { depth += 1 }
            else if s[j] == "}" {
                depth -= 1
                if depth == 0 {
                    let inner = String(s[s.index(after: i)..<j])
                    return (inner, s.index(after: j))
                }
            }
            j = s.index(after: j)
        }
        return nil
    }

    private static func processScripts(_ s: String) -> String {
        var out = ""
        var chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if (ch == "^" || ch == "_"), i + 1 < chars.count {
                let table = ch == "^" ? superscripts : subscripts
                var j = i + 1
                if chars[j] == "{" {
                    var depth = 0
                    var inner = ""
                    while j < chars.count {
                        if chars[j] == "{" { depth += 1; if depth > 1 { inner.append(chars[j]) } }
                        else if chars[j] == "}" {
                            depth -= 1
                            if depth == 0 { j += 1; break }
                            inner.append(chars[j])
                        } else if depth >= 1 { inner.append(chars[j]) }
                        j += 1
                    }
                    let mapped = inner.map { table[$0].map(String.init) ?? String($0) }.joined()
                    out += mapped
                    i = j
                    continue
                } else {
                    let single = chars[j]
                    if let m = table[single] { out.append(m) }
                    else { out.append(ch == "^" ? "^" : "_"); out.append(single) }
                    i = j + 1
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        chars = Array(out)
        return out
    }
}
