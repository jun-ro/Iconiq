import AVFoundation
import Foundation
import IconiqCore
import IconiqSpeech
import SwiftUI
import UIKit

// MARK: - Configuration list

struct LabConfigState: Identifiable {
    let spec: LabModelSpec
    var id: String { spec.id }

    var downloadText: String = ""
    var downloadProgress: Double?
    var onDiskMB: Double?
    var firstLoadSeconds: Double?
    var secondLoadSeconds: Double?
    var memoryBeforeMB: Double?
    var memoryAfterFirstMB: Double?
    var memoryAfterSecondMB: Double?
    var loadErrorText: String?
    var loadElapsedText: String = ""
    var liveSummaryText: String = ""
    var speedText: String = ""
    var tenMinuteSamples: [String] = []

    var isDownloaded: Bool { onDiskMB != nil && (onDiskMB ?? 0) > 0 }
}

enum LabConfigs {
    static let all: [LabModelSpec] = [
        LabModelSpec(
            id: "A",
            title: "A · Nemotron 560 ms — CPU+ANE",
            subtitle: "Nemotron Streaming EN 0.6B, encoder_int8_v2, .cpuAndNeuralEngine",
            expectedSizeText: "≈600 MB download",
            family: .nemotron(milliseconds: 560),
            computeUnits: .cpuAndNeuralEngine),
        LabModelSpec(
            id: "B",
            title: "B · Nemotron 560 ms — CPU only",
            subtitle: "Same files as A, .cpuOnly",
            expectedSizeText: "≈600 MB download (shared with A)",
            family: .nemotron(milliseconds: 560),
            computeUnits: .cpuOnly),
        LabModelSpec(
            id: "C·ANE",
            title: "C · Nemotron 1120 ms — CPU+ANE",
            subtitle: "Optional download. encoder_int8_v2, .cpuAndNeuralEngine. Issue #1170: first compile can take minutes.",
            expectedSizeText: "≈600 MB download",
            family: .nemotron(milliseconds: 1120),
            computeUnits: .cpuAndNeuralEngine),
        LabModelSpec(
            id: "C·CPU",
            title: "C · Nemotron 1120 ms — CPU only",
            subtitle: "Same files as C·ANE, .cpuOnly",
            expectedSizeText: "≈600 MB download (shared with C·ANE)",
            family: .nemotron(milliseconds: 1120),
            computeUnits: .cpuOnly),
        LabModelSpec(
            id: "D",
            title: "D · Parakeet Unified fp16 — CPU+ANE",
            subtitle: "Streaming fp16 encoder, 70/7/7 context ≈1.12 s latency. Optional download. Issue #828: int8 does not load on A16, hence fp16. Issue #1194: streaming Unified can drop words after pauses.",
            expectedSizeText: "≈1.2 GB download",
            family: .parakeetUnifiedFp16_70_7_7,
            computeUnits: .cpuAndNeuralEngine),
    ]
}

// MARK: - View model

@MainActor
final class LabViewModel: ObservableObject {
    @Published private(set) var configs: [LabConfigState]
    @Published private(set) var loadedID: String?
    @Published private(set) var busyText: String?
    @Published private(set) var crashWarning: String?
    @Published private(set) var liveID: String?
    /// Live partial text. Shown on screen only — never written to the log
    /// file or the shareable report.
    @Published var liveText: String = ""
    /// Settled text from finished segments. Also screen-only.
    @Published private(set) var settledText: String = ""
    @Published private(set) var liveStatsText: String = ""
    @Published private(set) var shareURL: URL?

    let engine = LabSpeechEngine()

    private var recorder: LiveRecorder?
    private var pollTask: Task<Void, Never>?
    private var tenTask: Task<Void, Never>?
    private var loadTickerTask: Task<Void, Never>?
    private var liveStartedAt: Date?
    private var livePeakMB: Double = 0
    private var liveToken: String?
    private var tenToken: String?

    let deviceText: String
    let logURL: URL
    let reportURL: URL

    init() {
        deviceText = Self.makeDeviceText()
        let labDir = Self.labDirectory()
        logURL = labDir.appendingPathComponent("step-log.txt")
        reportURL = labDir.appendingPathComponent("report.txt")
        configs = LabConfigs.all.map { LabConfigState(spec: $0) }
        // A sleeping screen would suspend downloads and loads. The user can still lock it by hand.
        UIApplication.shared.isIdleTimerDisabled = true
        refreshOnDiskSizes()
        crashWarning = Self.findCrashWarning(in: logURL)
    }

    // MARK: Paths & device

    static func labDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("Lab", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeDeviceText() -> String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "\(UIDevice.current.model) (\(machine)) · iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · FluidAudio 0.18.6"
    }

    static func findCrashWarning(in logURL: URL) -> String? {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        var open: [String: (line: Int, text: String)] = [:]
        for (index, line) in text.split(separator: "\n").enumerated() {
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { continue }
            if parts[0] == "START" {
                open[String(parts[1])] = (index, String(line))
            } else if parts[0] == "END" {
                open.removeValue(forKey: String(parts[1]))
            }
        }
        guard let last = open.values.max(by: { $0.line < $1.line })?.text else { return nil }
        return "Last run stopped during: \(last)\nIf the app crashed or was killed, that step is the prime suspect (often out-of-memory). Results so far are in the step log."
    }

    func refreshOnDiskSizes() {
        for index in configs.indices {
            let size = LabSpeechEngine.onDiskSize(at: LabSpeechEngine.cacheDirectory(for: configs[index].spec))
            configs[index].onDiskMB = size > 0 ? Double(size) / 1_048_576.0 : nil
            if configs[index].downloadText.isEmpty, let mb = configs[index].onDiskMB {
                configs[index].downloadText = String(format: "On disk: %.0f MB", mb)
            }
        }
    }

    // MARK: Step log (written BEFORE each step starts, so a crash names it)

    private func appendLog(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? handle.close() }
        let data = (line + "\n").data(using: .utf8) ?? Data()
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        try? handle.synchronize()
    }

    private func logStart(configID: String, action: String) -> String {
        let token = String(UUID().uuidString.prefix(8))
        appendLog("START \(token) \(configID) \(action) \(Self.timestamp())")
        return token
    }

    private func logEnd(token: String, ok: Bool, detail: String) {
        appendLog("END \(token) \(ok ? "OK" : "FAIL") \(detail)")
    }

    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: Date())
    }

    static func footprintMB() -> Double? {
        LabSpeechEngine.physicalFootprintBytes().map { Double($0) / 1_048_576.0 }
    }

    static func peakFootprintMB() -> Double? {
        LabSpeechEngine.peakPhysicalFootprintBytes().map { Double($0) / 1_048_576.0 }
    }

    static func thermalText() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func configIndex(_ id: String) -> Int? {
        configs.firstIndex { $0.id == id }
    }

    private func update(_ id: String, _ change: (inout LabConfigState) -> Void) {
        guard let index = configIndex(id) else { return }
        change(&configs[index])
    }

    // MARK: Release (shared)

    private func releaseCurrentIfNeeded() async {
        guard loadedID != nil else { return }
        if liveID != nil { await stopLive(logResult: false) }
        loadedID = nil
        await engine.releaseLoaded()
    }

    // MARK: Download

    func download(id: String) async {
        guard busyText == nil, let index = configIndex(id) else { return }
        let spec = configs[index].spec
        let token = logStart(configID: id, action: "download")
        await releaseCurrentIfNeeded()
        busyText = "Downloading \(id)…"
        update(id) {
            $0.downloadProgress = 0
            $0.downloadText = "Downloading… (\(spec.expectedSizeText))"
        }
        let started = Date()

        let progress: @Sendable (Double, String) -> Void = { [weak self] fraction, phase in
            Task { @MainActor in
                self?.update(id) {
                    $0.downloadProgress = fraction
                    $0.downloadText = "\(phase) \(Int(fraction * 100))%"
                }
            }
        }

        do {
            try await engine.download(spec: spec, progress: progress)
            let size = LabSpeechEngine.onDiskSize(at: LabSpeechEngine.cacheDirectory(for: spec))
            let seconds = Date().timeIntervalSince(started)
            let mb = Double(size) / 1_048_576.0
            update(id) {
                $0.downloadProgress = 1
                $0.onDiskMB = mb
                $0.downloadText = String(format: "Downloaded: %.0f MB on disk in %.1f s (cache validated)", mb, seconds)
            }
            logEnd(token: token, ok: true, detail: "\(id) download sizeMB=\(String(format: "%.1f", mb)) seconds=\(String(format: "%.1f", seconds))")
        } catch {
            update(id) {
                $0.downloadProgress = nil
                $0.downloadText = "FAILED: \(error.localizedDescription)"
            }
            logEnd(token: token, ok: false, detail: "\(id) download error=\(error)")
        }
        busyText = nil
    }

    // MARK: Load (first + second)

    func load(id: String) async {
        guard busyText == nil, let index = configIndex(id) else { return }
        let spec = configs[index].spec
        let token = logStart(configID: id, action: "load1+load2")
        await releaseCurrentIfNeeded()
        busyText = "Loading \(id)…"
        update(id) {
            $0.loadErrorText = nil
            $0.firstLoadSeconds = nil
            $0.secondLoadSeconds = nil
            $0.loadElapsedText = "Loading (1st)… 0 s"
        }

        let memoryBefore = Self.footprintMB()
        update(id) { $0.memoryBeforeMB = memoryBefore }

        let first = await timedLoad(spec: spec, configID: id, label: "1st")
        var secondSeconds: Double?
        var secondError: String?
        var memoryAfterSecond: Double?
        if first.error == nil {
            loadedID = id
            // Release and load a second time to measure a warm load.
            await engine.releaseLoaded()
            loadedID = nil
            let second = await timedLoad(spec: spec, configID: id, label: "2nd")
            secondSeconds = second.seconds
            secondError = second.error
            memoryAfterSecond = Self.footprintMB()
            if second.error == nil {
                loadedID = id
            } else {
                update(id) { $0.loadErrorText = "2nd load failed: \(second.error!)" }
            }
            update(id) { $0.secondLoadSeconds = secondSeconds }
        } else {
            update(id) { $0.loadErrorText = "1st load failed: \(first.error!)" }
        }
        loadTickerTask?.cancel()
        loadTickerTask = nil

        let afterFirst = first.memoryAfter
        update(id) {
            $0.firstLoadSeconds = first.seconds
            $0.memoryAfterFirstMB = afterFirst
            $0.memoryAfterSecondMB = memoryAfterSecond
            $0.loadElapsedText = ""
        }

        let ok = first.error == nil && secondSeconds != nil
        let detail = "\(id) load firstSeconds=\(Self.fmt(first.seconds)) secondSeconds=\(Self.fmt(secondSeconds)) memBeforeMB=\(Self.fmt(memoryBefore)) memAfter1MB=\(Self.fmt(afterFirst)) memAfter2MB=\(Self.fmt(memoryAfterSecond)) error=\(first.error ?? secondError ?? "none") units=\(spec.computeUnits.rawValue)"
        logEnd(token: token, ok: ok, detail: detail)
        busyText = nil
    }

    private func timedLoad(spec: LabModelSpec, configID: String, label: String) async -> (seconds: Double?, memoryAfter: Double?, error: String?) {
        // Elapsed ticker: the load itself runs on the FluidAudio actor (not
        // the main actor), so the UI stays responsive. Past 3 minutes we
        // say so plainly — CoreML compilation cannot be cancelled, but the
        // user can leave this screen, scroll, or Share what exists so far.
        let started = Date()
        loadTickerTask = Task { [weak self] in
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(started)
                await self?.update(configID) {
                    if elapsed > 180 {
                        $0.loadElapsedText = "Still running (\(label) load, \(Int(elapsed)) s, over 3 min) — leave this here and check back. Do not start another load."
                    } else {
                        $0.loadElapsedText = "Loading (\(label))… \(Int(elapsed)) s"
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        do {
            try await engine.load(spec: spec)
            loadTickerTask?.cancel()
            return (Date().timeIntervalSince(started), Self.footprintMB(), nil)
        } catch {
            loadTickerTask?.cancel()
            let text = "\(type(of: error)): \(error.localizedDescription) — \(error)"
            return (nil, Self.footprintMB(), text)
        }
    }

    static func fmt<T>(_ value: T?) -> String where T: BinaryFloatingPoint {
        guard let value else { return "n/a" }
        return String(format: "%.1f", Double(value))
    }

    // MARK: Release button

    func release(id: String) async {
        guard loadedID == id, busyText == nil else { return }
        let token = logStart(configID: id, action: "release")
        await releaseCurrentIfNeeded()
        update(id) { $0.loadElapsedText = "Released." }
        logEnd(token: token, ok: true, detail: "\(id) released memAfterMB=\(Self.fmt(Self.footprintMB()))")
    }

    // MARK: Live

    func toggleLive(id: String) async {
        if liveID == id {
            await stopLive(logResult: true)
        } else {
            await startLive(id: id, tenMinute: false)
        }
    }

    private func startLive(id: String, tenMinute: Bool) async {
        guard loadedID == id, busyText == nil, liveID == nil else { return }

        // Minimum deployment target is iOS 17, where the async
        // AVAudioApplication API is always available.
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            update(id) { $0.liveSummaryText = "Microphone permission denied." }
            return
        }

        let token = logStart(configID: id, action: tenMinute ? "live10min" : "live")
        if tenMinute { tenToken = token } else { liveToken = token }

        let recorder = LiveRecorder(engine: engine)
        self.recorder = recorder
        await engine.setPartialHandler { [weak recorder] text in
            recorder?.stats.registerPartial()
            Task { @MainActor [weak self] in
                self?.liveText = text
            }
        }
        await engine.attachPartialHandlerToLoaded()
        try? await engine.reset()
        do {
            try recorder.start()
        } catch {
            update(id) { $0.liveSummaryText = "Recorder failed: \(error.localizedDescription)" }
            logEnd(token: token, ok: false, detail: "\(id) live start error=\(error)")
            liveToken = nil
            tenToken = nil
            return
        }

        liveID = id
        liveText = ""
        settledText = ""
        liveStartedAt = Date()
        livePeakMB = Self.footprintMB() ?? 0
        busyText = nil

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let snap = recorder.stats.snapshot()
                if let mb = Self.footprintMB() {
                    self.livePeakMB = max(self.livePeakMB, mb)
                }
                let delayText = snap.lastDelay.map { String(format: "%.2f s", $0) } ?? "—"
                let xrt = recorder.stats.timesRealTime
                self.liveStatsText = "fed \(String(format: "%.1f", snap.fed)) s · delay after chunk last \(delayText) max \(String(format: "%.2f", snap.maxDelay)) s · \(String(format: "%.2f", xrt))× real time · peak \(String(format: "%.0f", self.livePeakMB)) MB · thermal \(Self.thermalText()) · backlog \(String(format: "%.1f", snap.pending)) s" + (snap.error.map { " · error: \($0)" } ?? "")
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func tenMinuteRunning(id: String) -> Bool {
        liveID == id && tenToken != nil
    }

    private func stopLive(logResult: Bool) async {
        tenTask?.cancel()
        tenTask = nil
        guard let id = liveID, let recorder else { return }
        recorder.stop()
        await recorder.waitForChain()
        var finalText = ""
        var finishError: String?
        do {
            finalText = try await engine.finish()
        } catch {
            finishError = "\(error)"
        }
        if !finalText.isEmpty {
            settledText = settledText.isEmpty ? finalText : settledText + " " + finalText
        }
        let snap = recorder.stats.snapshot()
        let seconds = liveStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let xrt = recorder.stats.timesRealTime
        let summary = "Ran \(String(format: "%.1f", seconds)) s · delay last \(snap.lastDelay.map { String(format: "%.2f", $0) } ?? "n/a") s max \(String(format: "%.2f", snap.maxDelay)) s · \(String(format: "%.2f", xrt))× real time · peak \(String(format: "%.0f", livePeakMB)) MB · thermal \(Self.thermalText())\(finishError.map { " · finish error: \($0)" } ?? "")"
        update(id) { $0.liveSummaryText = summary }

        if let token = liveToken ?? tenToken {
            // Metrics only: the transcript itself is never logged. Always
            // close the token so a deliberate stop is not later mistaken
            // for a crash.
            logEnd(token: token, ok: finishError == nil, detail: "\(id) live seconds=\(String(format: "%.1f", seconds)) delayLast=\(Self.fmt(snap.lastDelay)) delayMax=\(String(format: "%.2f", snap.maxDelay)) xRT=\(String(format: "%.2f", xrt)) peakMB=\(String(format: "%.0f", livePeakMB)) thermal=\(Self.thermalText()) error=\(finishError ?? "none")\(logResult ? "" : " (stopped by release/download)")")
        }
        liveToken = nil
        tenToken = nil
        pollTask?.cancel()
        pollTask = nil
        self.recorder = nil
        liveID = nil
        liveStartedAt = nil
    }

    // MARK: Speed test

    func speedTest(id: String) async {
        guard loadedID == id, busyText == nil, liveID == nil, let index = configIndex(id) else { return }
        let token = logStart(configID: id, action: "speedtest")
        busyText = "Speed test \(id)…"
        update(id) { $0.speedText = "Preparing synthetic lecture audio…" }
        let memoryBefore = Self.footprintMB()

        do {
            let (url, duration) = try await LectureSynth.makeAudioIfNeeded()
            update(id) {
                $0.speedText = "Synthetic audio ready: \(String(format: "%.1f", duration)) s, \(LectureSynth.referenceWordCount) words. Synthetic speech is easier than a real lecture."
            }
            let samples = try LectureSynth.loadSamples(from: url)
            try await engine.reset()

            let started = Date()
            let chunk = 8_000 // 0.5 s at 16 kHz
            var offset = 0
            while offset < samples.count {
                let slice = samples[offset..<min(offset + chunk, samples.count)]
                if let buffer = LectureSynth.makeBuffer(from: slice) {
                    try await engine.appendAudio(buffer)
                }
                offset += chunk
            }
            try await engine.processBufferedAudio()
            let hypothesis = try await engine.finish()
            let wall = Date().timeIntervalSince(started)
            let xrt = wall > 0 ? duration / wall : 0
            let wer = WordErrorRate.compute(reference: LectureSynth.referenceText, hypothesis: hypothesis)
            let memoryAfter = Self.footprintMB()

            update(id) {
                $0.speedText = """
                Audio \(String(format: "%.1f", duration)) s transcribed in \(String(format: "%.2f", wall)) s = \(String(format: "%.2f", xrt))× real time.
                WER \(String(format: "%.1f%%", wer.rate * 100)) (substitutions \(wer.substitutions), deletions \(wer.deletions), insertions \(wer.insertions); \(wer.referenceWordCount) reference words).
                Memory \(Self.fmt(memoryBefore)) → \(Self.fmt(memoryAfter)) MB.
                Synthetic speech is easier than a real lecture — treat WER as a floor, not a promise.
                """
            }
            logEnd(token: token, ok: true, detail: "\(id) speedtest audioSeconds=\(String(format: "%.2f", duration)) wallSeconds=\(String(format: "%.2f", wall)) xRT=\(String(format: "%.2f", xrt)) wer=\(String(format: "%.4f", wer.rate)) sub=\(wer.substitutions) del=\(wer.deletions) ins=\(wer.insertions) refWords=\(wer.referenceWordCount) memBeforeMB=\(Self.fmt(memoryBefore)) memAfterMB=\(Self.fmt(memoryAfter))")
        } catch {
            update(id) { $0.speedText = "Speed test FAILED: \(error.localizedDescription)" }
            logEnd(token: token, ok: false, detail: "\(id) speedtest error=\(error)")
        }
        busyText = nil
    }

    // MARK: 10-minute run

    func toggleTenMinute(id: String) async {
        if tenTask != nil {
            // stopLive cancels the sampler and closes the log token.
            await stopLive(logResult: true)
            return
        }
        guard loadedID == id, liveID == nil else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        await startLive(id: id, tenMinute: true)
        guard liveID == id, let recorder else { return }
        let token = tenToken ?? logStart(configID: id, action: "live10min-samples")
        tenToken = token
        update(id) { $0.tenMinuteSamples = [] }

        tenTask = Task { [weak self] in
            var elapsed = 0
            while elapsed < 600 {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                elapsed += 10
                guard let self, !Task.isCancelled else { return }
                let snap = recorder.stats.snapshot()
                if let mb = Self.footprintMB() {
                    self.livePeakMB = max(self.livePeakMB, mb)
                }
                let battery = UIDevice.current.batteryLevel
                let batteryText = battery >= 0 ? String(format: "%.0f%%", battery * 100) : "unknown"
                let line = "t=\(elapsed)s thermal=\(Self.thermalText()) mem=\(String(format: "%.0f", Self.footprintMB() ?? 0))MB peak=\(String(format: "%.0f", self.livePeakMB))MB battery=\(batteryText) backlog=\(String(format: "%.1f", snap.pending))s fed=\(String(format: "%.1f", snap.fed))s xRT=\(String(format: "%.2f", recorder.stats.timesRealTime))"
                self.update(id) { $0.tenMinuteSamples.append(line) }
                self.appendLog("SAMPLE \(id) \(line)")
            }
            guard let self else { return }
            // stopLive closes the token (metrics only, no transcript). Clear tenTask first, because stopLive
            // would otherwise cancel this very task and make the model's finish() throw.
            self.tenTask = nil
            await self.stopLive(logResult: true)
        }
    }

    // MARK: Report (metrics only — never a live transcript)

    func makeReport() {
        var text = ""
        text += "Iconiq Lab report\n"
        text += "Device: \(deviceText)\n"
        text += "Date: \(Self.timestamp())\n"
        text += "Note: this report contains timings, sizes, memory and errors only. It deliberately contains no transcript of live microphone audio and nothing personal.\n\n"
        if let log = try? String(contentsOf: logURL, encoding: .utf8), !log.isEmpty {
            text += log
        } else {
            text += "No steps recorded yet.\n"
        }
        try? text.write(to: reportURL, atomically: true, encoding: .utf8)
        shareURL = reportURL
    }
}

// MARK: - UI (one screen)

struct LabView: View {
    @StateObject private var vm = LabViewModel()
    @State private var showShare = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let warning = vm.crashWarning {
                    Text(warning)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(14)
                        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                }
                if vm.liveID != nil {
                    livePanel
                }
                ForEach(vm.configs) { config in
                    configCard(config)
                }
                footer
            }
            .padding(20)
        }
        .background(Color(red: 0.02, green: 0.02, blue: 0.025).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showShare) {
            if let url = vm.shareURL {
                ShareSheet(url: url)
                    .presentationDetents([.medium, .large])
            }
        }
        .task {
            vm.refreshOnDiskSizes()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Iconiq Lab")
                .font(.system(size: 38, weight: .heavy))
                .foregroundStyle(.white)
            Text(vm.deviceText)
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
            Text("One question: which speech model runs on this phone, and how well? Only one model is loaded at a time. Live transcripts stay on this screen and are never put in the report.")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            if let busy = vm.busyText {
                Text(busy)
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
            }
            Button {
                vm.makeReport()
                showShare = true
            } label: {
                Label("Share report", systemImage: "square.and.arrow.up")
                    .font(.system(size: 18, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
        }
    }

    private var livePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("● LIVE — \(vm.liveID ?? "")")
                .font(.system(size: 20, weight: .heavy))
                .foregroundStyle(.red)
            Text(vm.liveText.isEmpty ? "Listening…" : vm.liveText)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
            if !vm.settledText.isEmpty {
                Text("Settled: " + vm.settledText)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
            Text(vm.liveStatsText)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.8))
            Text("No rollover in Lab: long runs deliberately show growing cost. Lock the screen — recording continues in the background.")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
        }
        .padding(16)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private func configCard(_ config: LabConfigState) -> some View {
        let loaded = vm.loadedID == config.id
        let isLive = vm.liveID == config.id
        let working = vm.busyText != nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(config.spec.title)
                    .font(.system(size: 21, weight: .heavy))
                    .foregroundStyle(.white)
                Spacer()
                if loaded {
                    Text("LOADED")
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green, in: Capsule())
                }
            }
            Text(config.spec.subtitle)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
            Text("Size: \(config.spec.expectedSizeText)" + (config.onDiskMB.map { String(format: " · on disk %.0f MB", $0) } ?? ""))
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))

            if let progress = config.downloadProgress {
                ProgressView(value: progress)
                    .tint(.white)
            }
            if !config.downloadText.isEmpty {
                Text(config.downloadText)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .textSelection(.enabled)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                labButton("Download", icon: "arrow.down.circle") {
                    Task { await vm.download(id: config.id) }
                }
                .disabled(working)

                labButton("Load (twice)", icon: "bolt.circle") {
                    Task { await vm.load(id: config.id) }
                }
                .disabled(working || loaded)

                labButton("Release", icon: "eject.circle") {
                    Task { await vm.release(id: config.id) }
                }
                .disabled(working || !loaded)

                labButton(isLive ? "Stop live" : "Live mic", icon: "mic.circle") {
                    Task { await vm.toggleLive(id: config.id) }
                }
                .disabled(!loaded || working || (vm.liveID != nil && !isLive))

                labButton("Speed test", icon: "gauge.circle") {
                    Task { await vm.speedTest(id: config.id) }
                }
                .disabled(!loaded || working || vm.liveID != nil)

                labButton(vm.tenMinuteRunning(id: config.id) ? "Stop 10-min" : "10-min run", icon: "timer.circle") {
                    Task { await vm.toggleTenMinute(id: config.id) }
                }
                .disabled(!loaded || working || (vm.liveID != nil && !isLive))
            }

            if !config.loadElapsedText.isEmpty {
                Text(config.loadElapsedText)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(.yellow)
            }
            if config.firstLoadSeconds != nil || config.secondLoadSeconds != nil {
                Text(loadSummary(config))
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .textSelection(.enabled)
            }
            if let error = config.loadErrorText {
                Text(error)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if !config.liveSummaryText.isEmpty {
                Text(config.liveSummaryText)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .textSelection(.enabled)
            }
            if !config.speedText.isEmpty {
                Text(config.speedText)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .textSelection(.enabled)
            }
            if !config.tenMinuteSamples.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(config.tenMinuteSamples.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
        }
        .padding(16)
        .background(Color.white.opacity(loaded ? 0.10 : 0.06), in: RoundedRectangle(cornerRadius: 16))
    }

    private func loadSummary(_ config: LabConfigState) -> String {
        func sec(_ value: Double?) -> String {
            value.map { String(format: "%.2f s", $0) } ?? "—"
        }
        func mb(_ value: Double?) -> String {
            value.map { String(format: "%.0f MB", $0) } ?? "—"
        }
        return "1st load \(sec(config.firstLoadSeconds)) · 2nd load \(sec(config.secondLoadSeconds))\nmemory \(mb(config.memoryBeforeMB)) → \(mb(config.memoryAfterFirstMB)) → \(mb(config.memoryAfterSecondMB)) (phys_footprint)"
    }

    @ViewBuilder
    private func labButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 16, weight: .bold))
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .tint(.white)
        .foregroundStyle(.white)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speed test uses speech synthesized on this phone from a \(LectureSynth.referenceWordCount)-word lecture paragraph. Synthetic speech is easier than a real lecture, so its word error rate is a floor, not a promise.")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
            Text("Every step is written to the step log before it starts. If the app is killed (for example out of memory), the next launch names the step that was running. The Share report button contains timings, sizes, memory, thermal and errors only — never live transcripts.")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
        }
        .padding(.bottom, 24)
    }
}

// MARK: - Share sheet

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
