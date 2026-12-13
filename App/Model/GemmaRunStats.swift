import Foundation

/// The timings of the offline model's last run, for Settings → Offline Summary (as FU Memo's): load time, time to the
/// first token, decode speed and total time. Kept in this app's defaults so it survives a
/// relaunch (handy when comparing a first load with a later one).
struct GemmaRunStats: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case summary
        case test
    }

    var kind: Kind
    /// nil when the model was already loaded.
    var loadSeconds: Double?
    var promptTokens: Int
    /// From the start of reading the prompt (after loading) to the first new token.
    var firstTokenSeconds: Double
    var outputTokens: Int
    /// Decode steps per second after the first token.
    var tokensPerSecond: Double
    /// From the call to the end, loading included.
    var totalSeconds: Double
    var date: Date

    /// e.g. "NPU · loaded in 0.9 s · 612-token prompt, first word 0.4 s · 52.8 tokens/s (164) · done in 4.6 s".
    var line: String {
        let load = loadSeconds.map { "loaded in \(Self.format($0)) s" } ?? "already loaded"
        return "NPU · \(load) · \(promptTokens)-token prompt, first word \(Self.format(firstTokenSeconds)) s · "
            + "\(Self.format(tokensPerSecond)) tokens/s (\(outputTokens)) · done in \(Self.format(totalSeconds)) s"
    }

    var heading: String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return kind == .test ? "Test run, \(time)" : "Last summary, \(time)"
    }

    static func format(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    // MARK: - Stored

    private static let lastRunKey = "gemma_last_run_stats"
    private static let lastWarmUpKey = "gemma_last_warmup_stats"

    static var last: GemmaRunStats? {
        guard let data = UserDefaults.standard.data(forKey: lastRunKey) else { return nil }
        return try? JSONDecoder().decode(GemmaRunStats.self, from: data)
    }

    /// e.g. "loaded in 41.2 s · first prefill 3.1 s · first decode 0.4 s", with the time it ran.
    static var lastWarmUp: String? {
        UserDefaults.standard.string(forKey: lastWarmUpKey)
    }

    static func record(_ stats: GemmaRunStats) {
        if let data = try? JSONEncoder().encode(stats) {
            UserDefaults.standard.set(data, forKey: lastRunKey)
        }
        notify()
    }

    static func recordWarmUp(_ summary: String) {
        let time = Date().formatted(date: .omitted, time: .shortened)
        UserDefaults.standard.set("\(summary) (\(time))", forKey: lastWarmUpKey)
        notify()
    }

    private static func notify() {
        Task { @MainActor in GemmaModelController.shared.reloadStats() }
    }
}
