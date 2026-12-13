import Foundation

/// The timings of the last offline Pocket TTS run, for Settings → Test Offline Voice and the FU-TTS-iOS comparison: model load times,
/// time to first audio, ms per text token and per audio frame, Mimi ms and seconds of audio per second of compute,
/// then one line per chunk. Each chunk is also logged (`PocketSpeechEngine.log`, subsystem com.h3rdus.fumail, category PocketTTS).
/// Kept in this app's defaults so it survives a relaunch.
struct PocketSpeechStats: Sendable {
    var bundleVersion: String?
    var stepContract: Int
    /// nil when the voice was already loaded.
    var flowLoadSeconds: Double?
    var mimiLoadSeconds: Double?
    /// From the start of synthesis (after loading) to the first chunk being scheduled for playback.
    var firstAudioSeconds: Double?
    var chunks: [PocketSpeechEngine.ChunkStats] = []
    /// The bundle's `prefill` function didn't load, so the text went through `main` one token at a time.
    var prefillUnavailable = false

    var report: String {
        let time = Date().formatted(date: .omitted, time: .shortened)
        let version = bundleVersion.map { "v\($0)" } ?? "unknown version"
        let prefillNote = prefillUnavailable ? ", prefill unavailable (load failed)" : ""
        var lines = ["\(time) · \(version), step contract \(stepContract)\(prefillNote)"]
        if let flowLoadSeconds, let mimiLoadSeconds {
            lines.append("loaded in \(Self.seconds(flowLoadSeconds + mimiLoadSeconds)) s (FlowLM "
                         + "\(Self.seconds(flowLoadSeconds)) s, Mimi \(Self.seconds(mimiLoadSeconds)) s)")
        } else {
            lines.append("already loaded")
        }
        let audio = chunks.reduce(0) { $0 + $1.audioSeconds }
        let compute = chunks.reduce(0) { $0 + $1.totalMs } / 1000
        let first = firstAudioSeconds.map { "first audio \(Self.seconds($0)) s · " } ?? ""
        let speed = compute > 0 ? String(format: "%.1f", audio / compute) : "–"
        lines.append("\(first)\(Self.seconds(audio)) s of audio in \(Self.seconds(compute)) s → \(speed)× real time")
        let tokens = chunks.reduce(0) { $0 + $1.textTokens }
        let frames = chunks.reduce(0) { $0 + $1.frames }
        let prefill = chunks.reduce(0) { $0 + $1.prefillMs }
        let generate = chunks.reduce(0) { $0 + $1.generateMs }
        let mimi = chunks.reduce(0) { $0 + $1.mimiMs }
        let calls = chunks.reduce(0) { $0 + $1.prefillCalls }
        let perCall = calls > 0 ? " (\(calls) prefill calls, \(Self.ms(prefill / Double(calls))) ms/call)" : ""
        if let early = chunks.first?.earlyDecodeMs {
            lines.append("first \(PocketSpeechEngine.earlyFrames) frames decoded early at \(Self.ms(early)) ms")
        }
        lines.append("text \(Self.ms(tokens > 0 ? prefill / Double(tokens) : 0)) ms/token\(perCall) · audio "
                     + "\(Self.ms(frames > 0 ? generate / Double(frames) : 0)) ms/frame · Mimi "
                     + "\(Int(chunks.isEmpty ? 0 : mimi / Double(chunks.count))) ms/chunk (averages)")
        for (index, chunk) in chunks.enumerated() {
            lines.append(Self.line(for: chunk, index: index))
        }
        return lines.joined(separator: "\n")
    }

    static func line(for chunk: PocketSpeechEngine.ChunkStats, index: Int) -> String {
        let perToken = chunk.textTokens > 0 ? chunk.prefillMs / Double(chunk.textTokens) : 0
        let perFrame = chunk.frames > 0 ? chunk.generateMs / Double(chunk.frames) : 0
        let prefill = chunk.prefillCalls > 0
            ? " (\(chunk.prefillCalls) prefill × \(ms(chunk.prefillMs / Double(chunk.prefillCalls))) ms)"
            : ""
        let early = chunk.earlyDecodeMs.map { " · early decode at \(Int($0)) ms" } ?? ""
        return "chunk \(index + 1): \(chunk.textTokens) tokens \(ms(perToken)) ms\(prefill) · \(chunk.frames) frames "
            + "\(ms(perFrame)) ms · Mimi \(Int(chunk.mimiMs)) ms · \(seconds(chunk.audioSeconds)) s audio in "
            + "\(seconds(chunk.totalMs / 1000)) s\(early)"
    }

    private static func seconds(_ value: Double) -> String { String(format: "%.2f", value) }
    private static func ms(_ value: Double) -> String { String(format: "%.2f", value) }

    // MARK: - Stored

    private static let lastReportKey = "pocket_last_run_stats"
    /// Posted on the main thread after a new report is stored.
    static let didChange = Notification.Name("PocketSpeechStatsDidChange")

    static var lastReport: String? {
        UserDefaults.standard.string(forKey: lastReportKey)
    }

    private static let loadProblemsKey = "pocket_load_problems"
    private static let maxLoadProblems = 5

    /// The last few voice load failures, newest first, each with its time: which model, the error and whether the
    /// retry worked. nil when there have been none.
    static var loadProblems: String? {
        let lines = UserDefaults.standard.stringArray(forKey: loadProblemsKey) ?? []
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    static func recordLoadProblem(_ line: String) {
        let time = Date().formatted(date: .abbreviated, time: .shortened)
        var lines = UserDefaults.standard.stringArray(forKey: loadProblemsKey) ?? []
        lines.insert("\(time): \(line)", at: 0)
        UserDefaults.standard.set(Array(lines.prefix(maxLoadProblems)), forKey: loadProblemsKey)
        Task { @MainActor in NotificationCenter.default.post(name: didChange, object: nil) }
    }

    func record() {
        UserDefaults.standard.set(report, forKey: Self.lastReportKey)
        Task { @MainActor in NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
}
