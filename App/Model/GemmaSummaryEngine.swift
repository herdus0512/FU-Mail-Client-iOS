import CoreML
import Foundation
import FUMailKit
import UIKit

/// Runs the offline LFM model (LFM3 1.7B, or an installed LFM2.5 1.2B until it's updated; CoreML, `prefill` + `decode` on the Neural Engine) for summaries, following
/// FU-LLM-iOS's recommended lifecycle, since it stays large while loaded and the cloud/on-device preference applies:
/// - not loaded at launch; loaded only when a summary falls back to it,
/// - released 60 s after the last use, on memory warnings and when the app goes to the background,
/// - warmed up once after download or update (`prepare()`: load both functions, run one prefill and one decode step,
///   then release), which compiles it for the Neural Engine (LFM3 about 2 minutes, LFM2.5 about 1; iOS caches it for
///   the signed app, so later loads take well under a second, but may do it again after an app or iOS update),
/// - released, and kept from loading, while its files are replaced (`beginReplacement()` / `endReplacement()`),
///   and dropped when FU Memo has installed another version in the shared folder.
/// Each run's and warm-up's timings go to `GemmaRunStats` for Settings.
actor GemmaSummaryEngine {
    static let shared = GemmaSummaryEngine()

    /// Plenty for a 2–5 sentence summary.
    static let maxNewTokens = 320
    private static let idleRelease: Duration = .seconds(60)

    private struct Loaded: @unchecked Sendable {
        let prefill: MLModel
        let decode: MLModel
        let tokenizer: GemmaTokenizer
        let manifest: GemmaModelStore.Manifest
    }

    private var loaded: Loaded? {
        didSet { Self.status.setLoaded(loaded != nil) }
    }
    /// Whether the model is loaded or loading, readable from any thread (for the Pocket voice's load-failure notes).
    nonisolated static let status = ModelStatus()
    private var loading: Task<Loaded, Error>?
    private var releaseTask: Task<Void, Never>?
    private var activeRuns = 0
    private var isReplacing = false

    enum EngineError: Error, LocalizedError {
        case notInstalled
        case updating
        case missingOutput(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "the offline model isn't downloaded"
            case .updating: return "the offline model is being updated"
            case .missingOutput(let name): return "the model gave no \(name)"
            }
        }
    }

    /// A summary of `content`, with `instruction` after it (a 1B model follows an instruction at the end better than one
    /// above the text). Content too long for the context is cut from its end; the instruction stays whole.
    /// `onPreparing` is called first when the model will likely need its slow first load. `kind` labels the timings.
    func summarize(
        content: String,
        instruction: String,
        kind: GemmaRunStats.Kind = .summary,
        onPreparing: @Sendable () async -> Void
    ) async throws -> String {
        releaseTask?.cancel()
        activeRuns += 1
        defer {
            activeRuns -= 1
            scheduleRelease()
        }
        dropIfVersionChanged()
        if loaded == nil, !GemmaModelStore.isPrepared {
            await onPreparing()
        }
        let clock = ContinuousClock()
        let start = clock.now
        let wasLoaded = loaded != nil
        let engine = try await loadIfNeeded()
        let loadDuration = start.duration(to: clock.now)
        let manifest = engine.manifest
        let config = GemmaGenerationConfig(
            contextLength: manifest.contextLength,
            prefillChunk: manifest.prefillChunk,
            bosTokenId: manifest.bosTokenId,
            stopTokenIds: Set(manifest.stopTokenIds),
            maxNewTokens: Self.maxNewTokens,
            chatFormat: manifest.chatFormat ?? "chatml",
            promptSuffix: manifest.promptSuffix
        )
        let promptTokens = try GemmaGenerator.chatPromptTokens(
            userText: content,
            instruction: instruction,
            tokenizer: engine.tokenizer,
            config: config
        )
        let step = try GemmaCoreMLStep(
            prefill: engine.prefill,
            decode: engine.decode,
            prefillChunk: manifest.prefillChunk,
            lmHeadChunks: manifest.lmHeadChunks
        )
        let promptStart = clock.now
        let firstToken = FirstTokenMark()
        let output = try await GemmaGenerator.generate(promptTokens: promptTokens, model: step, config: config) {
            firstToken.mark()
        }
        let end = clock.now
        let firstTokenTime = firstToken.value ?? end
        let decodeSeconds = firstTokenTime.duration(to: end).seconds
        GemmaRunStats.record(GemmaRunStats(
            kind: kind,
            loadSeconds: wasLoaded ? nil : loadDuration.seconds,
            promptTokens: promptTokens.count,
            firstTokenSeconds: promptStart.duration(to: firstTokenTime).seconds,
            outputTokens: output.count,
            tokensPerSecond: output.count > 0 && decodeSeconds > 0 ? Double(output.count) / decodeSeconds : 0,
            totalSeconds: start.duration(to: end).seconds,
            date: Date()
        ))
        return GemmaGenerator.cleanSummary(engine.tokenizer.decode(output))
    }

    /// The warm-up after a download or update: loads both functions (the Neural Engine compile, LFM3 about 2 minutes the
    /// first time), runs one `prefill` chunk and one `decode` step on a throwaway KV-cache state so iOS finishes
    /// compiling both, measures the compute plan, then releases the model. Returns the compute plan summary.
    func prepare() async throws -> String {
        release()
        guard !isReplacing else { throw EngineError.updating }
        let clock = ContinuousClock()
        let start = clock.now
        let engine = try await Self.load()
        let loadDuration = start.duration(to: clock.now)
        let manifest = engine.manifest
        let step = try GemmaCoreMLStep(
            prefill: engine.prefill,
            decode: engine.decode,
            prefillChunk: manifest.prefillChunk,
            lmHeadChunks: manifest.lmHeadChunks
        )
        let prefillStart = clock.now
        try await step.prefill(Array(repeating: manifest.bosTokenId, count: manifest.prefillChunk), at: 0)
        let decodeStart = clock.now
        _ = try await step.decode(manifest.bosTokenId, at: manifest.prefillChunk)
        let end = clock.now

        guard let dir = GemmaModelStore.directory else { throw EngineError.notInstalled }
        let plan = await Self.computePlanSummary(modelURL: dir.appendingPathComponent(manifest.model))
        GemmaModelStore.markPrepared(computePlan: plan)
        GemmaRunStats.recordWarmUp(
            "loaded in \(GemmaRunStats.format(loadDuration.seconds)) s · first prefill "
                + "\(GemmaRunStats.format(prefillStart.duration(to: decodeStart).seconds)) s · first decode "
                + "\(GemmaRunStats.format(decodeStart.duration(to: end).seconds)) s"
        )
        return plan
    }

    /// Drops the loaded model (a summary in progress keeps its own references and finishes).
    func release() {
        releaseTask?.cancel()
        releaseTask = nil
        loaded = nil
    }

    /// Before the model's files are replaced: releases the model, waits for running summaries to finish and keeps new
    /// ones from loading it until `endReplacement()`.
    func beginReplacement() async {
        isReplacing = true
        release()
        loading?.cancel()
        while activeRuns > 0 {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    func endReplacement() {
        isReplacing = false
    }

    /// Releases the model when the app goes to the background or memory runs low. Call once at launch.
    @MainActor
    static func installLifecycleObservers() {
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didReceiveMemoryWarningNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { await GemmaSummaryEngine.shared.release() }
            }
        }
    }

    // MARK: - Internals

    private func scheduleRelease() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleRelease)
            guard !Task.isCancelled else { return }
            await self?.releaseIfIdle()
        }
    }

    private func releaseIfIdle() {
        guard activeRuns == 0 else { return }
        loaded = nil
    }

    /// FU Memo may have installed another bundle version in the shared folder since this app loaded the model.
    private func dropIfVersionChanged() {
        guard let loaded else { return }
        let current = try? GemmaModelStore.loadManifest().version
        if current != loaded.manifest.version {
            self.loaded = nil
        }
    }

    private func loadIfNeeded() async throws -> Loaded {
        if isReplacing { throw EngineError.updating }
        if let loaded { return loaded }
        if let loading { return try await loading.value }
        let task = Task { try await Self.load() }
        loading = task
        defer { loading = nil }
        let result = try await task.value
        if isReplacing { throw EngineError.updating }
        loaded = result
        GemmaModelStore.markPrepared()
        return result
    }

    private static func load() async throws -> Loaded {
        status.beginLoading()
        defer { status.endLoading() }
        guard GemmaModelStore.isInstalled, let dir = GemmaModelStore.directory else { throw EngineError.notInstalled }
        let manifest = try GemmaModelStore.loadManifest()
        let modelURL = dir.appendingPathComponent(manifest.model)
        let tokenizerURL = dir.appendingPathComponent("tokenizer.json")
        let tokenizerTask = Task.detached(priority: .userInitiated) { try GemmaTokenizer(contentsOf: tokenizerURL) }
        let prefill = try await MLModel.load(contentsOf: modelURL, configuration: configuration(function: "prefill"))
        let decode = try await MLModel.load(contentsOf: modelURL, configuration: configuration(function: "decode"))
        let tokenizer = try await tokenizerTask.value
        return Loaded(prefill: prefill, decode: decode, tokenizer: tokenizer, manifest: manifest)
    }

    private static func configuration(function: String) -> MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        config.functionName = function
        return config
    }

    /// e.g. "decode: 2128/2171 NPU, 43 CPU", as FU-LLM-iOS's manifest and the Kokoro line in Settings.
    private static func computePlanSummary(modelURL: URL) async -> String {
        do {
            let plan = try await MLComputePlan.load(contentsOf: modelURL, configuration: configuration(function: "decode"))
            guard case .program(let program) = plan.modelStructure,
                  let function = program.functions["decode"] ?? program.functions["main"]
            else { return "decode: compute plan unavailable" }
            var npu = 0
            var cpu = 0
            var gpu = 0
            for operation in function.block.operations {
                switch plan.deviceUsage(for: operation)?.preferred {
                case .neuralEngine: npu += 1
                case .cpu: cpu += 1
                case .gpu: gpu += 1
                default: break
                }
            }
            let total = npu + cpu + gpu
            var parts = ["\(npu)/\(total) NPU"]
            if cpu > 0 { parts.append("\(cpu) CPU") }
            if gpu > 0 { parts.append("\(gpu) GPU") }
            return "decode: " + parts.joined(separator: ", ")
        } catch {
            return "decode: compute plan unavailable (\(error.localizedDescription))"
        }
    }
}

/// One generation's `prefill` / `decode` calls against a shared KV-cache state (made from `decode`, as the bundle
/// contract asks), with greedy argmax over the chunked logits.
private final class GemmaCoreMLStep: GemmaStepModel, @unchecked Sendable {
    private let prefillModel: MLModel
    private let decodeModel: MLModel
    private let state: MLState
    private let lmHeadChunks: Int
    private let prefillIds: MLMultiArray
    private let decodeIds: MLMultiArray
    private let position: MLMultiArray

    init(prefill: MLModel, decode: MLModel, prefillChunk: Int, lmHeadChunks: Int) throws {
        prefillModel = prefill
        decodeModel = decode
        state = decode.makeState()
        self.lmHeadChunks = max(1, lmHeadChunks)
        prefillIds = try MLMultiArray(shape: [1, NSNumber(value: prefillChunk)], dataType: .int32)
        decodeIds = try MLMultiArray(shape: [1, 1], dataType: .int32)
        position = try MLMultiArray(shape: [1], dataType: .int32)
    }

    func prefill(_ tokens: [Int32], at start: Int) async throws {
        let ids = prefillIds.dataPointer.bindMemory(to: Int32.self, capacity: tokens.count)
        for (index, token) in tokens.enumerated() { ids[index] = token }
        position.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = Int32(start)
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: prefillIds),
            "current_pos": MLFeatureValue(multiArray: position),
        ])
        _ = try await prefillModel.prediction(from: input, using: state)
    }

    func decode(_ token: Int32, at index: Int) async throws -> Int32 {
        decodeIds.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = token
        position.dataPointer.bindMemory(to: Int32.self, capacity: 1)[0] = Int32(index)
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: decodeIds),
            "current_pos": MLFeatureValue(multiArray: position),
        ])
        let output = try await decodeModel.prediction(from: input, using: state)
        return try argmax(output)
    }

    private func argmax(_ output: MLFeatureProvider) throws -> Int32 {
        let names = lmHeadChunks == 1 && output.featureValue(for: "logits") != nil
            ? ["logits"]
            : (0..<lmHeadChunks).map { "logits_\($0)" }
        var best = -Float.infinity
        var bestIndex = 0
        var offset = 0
        for name in names {
            guard let logits = output.featureValue(for: name)?.multiArrayValue else {
                throw GemmaSummaryEngine.EngineError.missingOutput(name)
            }
            let count = logits.shape.last?.intValue ?? logits.count
            let stride = logits.strides.last?.intValue ?? 1
            switch logits.dataType {
            case .float16:
                logits.withUnsafeBufferPointer(ofType: Float16.self) { values in
                    for i in 0..<count {
                        let value = Float(values[i * stride])
                        if value > best { best = value; bestIndex = offset + i }
                    }
                }
            case .float32:
                logits.withUnsafeBufferPointer(ofType: Float.self) { values in
                    for i in 0..<count where values[i * stride] > best {
                        best = values[i * stride]
                        bestIndex = offset + i
                    }
                }
            default:
                for i in 0..<count {
                    let value = logits[i].floatValue
                    if value > best { best = value; bestIndex = offset + i }
                }
            }
            offset += count
        }
        return Int32(bestIndex)
    }
}

/// The offline model's state for other threads: "loading" (also during the warm-up's load), "loaded" or "not loaded".
final class ModelStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var isLoaded = false
    private var loads = 0

    var description: String {
        lock.withLock { loads > 0 ? "loading" : isLoaded ? "loaded" : "not loaded" }
    }

    func setLoaded(_ value: Bool) { lock.withLock { isLoaded = value } }
    func beginLoading() { lock.withLock { loads += 1 } }
    func endLoading() { lock.withLock { loads = max(0, loads - 1) } }
}

/// When the first new token was known.
private final class FirstTokenMark: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ContinuousClock.Instant?

    var value: ContinuousClock.Instant? { lock.withLock { stored } }

    func mark() {
        let now = ContinuousClock.now
        lock.withLock { stored = now }
    }
}

extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
