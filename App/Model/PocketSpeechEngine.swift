import CoreML
import Foundation
import FUMailKit
import os

/// On-device Kyutai Pocket TTS (`en-AU`) CoreML speech engine. Supports both step contracts while FU Memo and FU Mail
/// share one App Group download (FU-TTS-iOS README, "App contract"):
/// - `stepContract` 2 (bundle v2.0.0+): the KV cache is Core ML state, `pos` is int32.
/// - `stepContract` nil/1 (older bundles): `kv_cache` in, `new_k`/`new_v` out, float `pos`, `attn_mask`.
/// Both models load with `.cpuAndNeuralEngine` (Core ML puts what the Neural Engine can't run on the CPU).
/// From v2.1.0 (`prefillLen` > 0) the step model's `prefill` function takes a chunk's text in `prefillLen`-token calls.
/// The first chunk is decoded early, after `earlyFrames`: Mimi is causal, so those samples are final and can play
/// while the rest of the chunk is made.
final class PocketSpeechEngine: @unchecked Sendable {
    struct Config: Decodable, Sendable {
        let sampleRate: Int
        let frameRate: Double
        let samplesPerFrame: Int
        let maxSeqLen: Int
        let promptLen: Int
        let ldim: Int
        let numLayers: Int
        let numHeads: Int
        let headDim: Int
        let mimiChunkFrames: Int
        let temp: Double
        let eosThreshold: Double
        let stepContract: Int?
        /// Tokens per `prefill` call (v2.1.0+); 0 or missing: no `prefill` function.
        let prefillLen: Int?

        var usesStateCache: Bool { (stepContract ?? 1) >= 2 }
    }

    /// One text chunk's timings, for `PocketSpeechStats`.
    struct ChunkStats: Sendable {
        var textTokens = 0
        /// `prefill` function calls (0: one `main` call per token).
        var prefillCalls = 0
        var prefillMs = 0.0
        /// From the start of the chunk to its early-decoded samples being ready (first chunk only).
        var earlyDecodeMs: Double?
        var frames = 0
        var generateMs = 0.0
        var mimiMs = 0.0
        var audioSeconds = 0.0
        var totalMs = 0.0
    }

    /// Frames of the first chunk decoded and played before the rest of it is generated (1.28 s of audio).
    static let earlyFrames = 16

    static let log = Logger(subsystem: "com.h3rdus.fumail", category: "PocketTTS")

    let config: Config
    /// The bundle's `manifest.json` version when loaded, to notice FU Memo installing another one.
    let bundleVersion: String?
    /// How long `load()` took for each model; the first load after an update compiles for the Neural Engine.
    let flowLoadSeconds: Double
    let mimiLoadSeconds: Double
    /// The bundle has a `prefill` function but it didn't load, so text goes through `main` one token at a time.
    let prefillUnavailable: Bool
    var stepContract: Int { config.stepContract ?? 1 }
    private let flowLM: MLModel
    /// The step model's `prefill` function, when the bundle has one.
    private let prefillModel: MLModel?
    private let mimiDecoder: MLModel
    private let tokenizer: PocketTokenizer
    private let promptKV: [Float]
    private let bosEmb: [Float]

    private init(
        config: Config,
        bundleVersion: String?,
        flowLoadSeconds: Double,
        mimiLoadSeconds: Double,
        prefillUnavailable: Bool,
        flowLM: MLModel,
        prefillModel: MLModel?,
        mimiDecoder: MLModel,
        tokenizer: PocketTokenizer,
        promptKV: [Float],
        bosEmb: [Float]
    ) {
        self.config = config
        self.bundleVersion = bundleVersion
        self.flowLoadSeconds = flowLoadSeconds
        self.mimiLoadSeconds = mimiLoadSeconds
        self.prefillUnavailable = prefillUnavailable
        self.flowLM = flowLM
        self.prefillModel = prefillModel
        self.mimiDecoder = mimiDecoder
        self.tokenizer = tokenizer
        self.promptKV = promptKV
        self.bosEmb = bosEmb
    }

    static var isAvailable: Bool {
        PocketVoiceStore.isInstalled
    }

    private static func loadConfig(from dir: URL) throws -> Config {
        let data = try Data(contentsOf: dir.appendingPathComponent("pocket_config.json"))
        return try JSONDecoder().decode(Config.self, from: data)
    }

    private static func configuration(function: String? = nil) -> MLModelConfiguration {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        if let function { config.functionName = function }
        return config
    }

    static func load() throws -> PocketSpeechEngine {
        guard let dir = PocketVoiceStore.pocketDirectory, PocketVoiceStore.isInstalled else {
            throw NSError(domain: "PocketSpeechEngine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Pocket TTS assets are not installed."
            ])
        }

        let cfg = try loadConfig(from: dir)

        let tokData = try Data(contentsOf: dir.appendingPathComponent("pocket_tokenizer.json"))
        let tokenizer = try PocketTokenizer(data: tokData)

        let promptKV = try loadFloatArray(from: dir.appendingPathComponent("pocket_au_prompt_kv.bin"))
        let bosEmb = try loadFloatArray(from: dir.appendingPathComponent("pocket_bos_emb.bin"))

        let flowURL = dir.appendingPathComponent("PocketFlowLMStep.mlmodelc")
        let mimiURL = dir.appendingPathComponent("PocketMimiDecoder.mlmodelc")
        // Each model on its own (Core ML can fail a load for a moment, e.g. right after an app update while iOS
        // re-prepares LFM3): FlowLM main and Mimi are retried once; without `prefill` the text goes through main.
        let clock = ContinuousClock()
        let flowStart = clock.now
        let flowLM = try loadModel("FlowLM main", retry: true) {
            try MLModel(contentsOf: flowURL, configuration: configuration())
        }
        var prefillModel: MLModel?
        var prefillUnavailable = false
        if cfg.usesStateCache && (cfg.prefillLen ?? 0) > 0 {
            do {
                prefillModel = try loadModel("prefill", retry: false) {
                    try MLModel(contentsOf: flowURL, configuration: configuration(function: "prefill"))
                }
            } catch {
                prefillUnavailable = true
            }
        }
        let mimiStart = clock.now
        let mimiDecoder = try loadModel("Mimi", retry: true) {
            try MLModel(contentsOf: mimiURL, configuration: configuration())
        }
        let end = clock.now

        let version = PocketVoiceStore.installedVersionNumber
        log.notice("""
            load v\(version ?? "?", privacy: .public) stepContract \(cfg.stepContract ?? 1, privacy: .public) \
            prefillLen \(prefillModel == nil ? 0 : cfg.prefillLen ?? 0, privacy: .public): FlowLM \(ms(flowStart.duration(to: mimiStart)), privacy: .public) ms, \
            Mimi \(ms(mimiStart.duration(to: end)), privacy: .public) ms
            """)

        return PocketSpeechEngine(
            config: cfg,
            bundleVersion: version,
            flowLoadSeconds: seconds(flowStart.duration(to: mimiStart)),
            mimiLoadSeconds: seconds(mimiStart.duration(to: end)),
            prefillUnavailable: prefillUnavailable,
            flowLM: flowLM,
            prefillModel: prefillModel,
            mimiDecoder: mimiDecoder,
            tokenizer: tokenizer,
            promptKV: promptKV,
            bosEmb: bosEmb
        )
    }

    /// Loads one model. A failure is logged with the full error, the time since launch and the offline summary model's
    /// state, and kept for Settings (`PocketSpeechStats.recordLoadProblem`); with `retry`, the load is tried once more
    /// after 0.5 s.
    private static func loadModel(_ label: String, retry: Bool, _ load: () throws -> MLModel) throws -> MLModel {
        do {
            return try load()
        } catch {
            let detail = describe(error)
            let context = "\(String(format: "%.1f", secondsSinceLaunch())) s after launch, offline summary model "
                + GemmaSummaryEngine.status.description
            log.error("\(label, privacy: .public) load failed (\(context, privacy: .public)): \(detail, privacy: .public)")
            guard retry else {
                PocketSpeechStats.recordLoadProblem("\(label) failed (\(context)): \(detail); not retried, continuing without it")
                throw error
            }
            Thread.sleep(forTimeInterval: 0.5)
            do {
                let model = try load()
                log.notice("\(label, privacy: .public) loaded on the retry")
                PocketSpeechStats.recordLoadProblem("\(label) failed (\(context)): \(detail); the retry worked")
                return model
            } catch let retryError {
                let retryDetail = describe(retryError)
                log.error("\(label, privacy: .public) retry failed: \(retryDetail, privacy: .public)")
                PocketSpeechStats.recordLoadProblem(
                    "\(label) failed (\(context)): \(detail); the retry failed too: \(retryDetail)"
                )
                throw retryError
            }
        }
    }

    /// The whole NSError: domain, code and userInfo (the underlying error included).
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        let info = ns.userInfo.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)" + (info.isEmpty ? "" : " [\(info)]")
    }

    /// Seconds since this process started.
    private static func secondsSinceLaunch() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return Date().timeIntervalSince1970 - started
    }

    /// The text split into the chunks `synthesizeChunk(text:)` takes, so each can play as soon as it's ready.
    func textChunks(for text: String) -> [String] {
        let normalized = PocketTextNormalizer.normalize(text, phonetics: PocketVoiceStore.customPhonetics)
        return PocketTokenizer.chunkText(normalized).map(PocketTextNormalizer.cleanChunk).filter { !$0.isEmpty }
    }

    /// One text chunk to 24 kHz PCM, with its timings. With `early`, the chunk's first `earlyFrames` frames are
    /// decoded as soon as they're generated and passed to `early` (with the 5 ms fade-in); the returned PCM is then
    /// the rest of the chunk, from sample `earlyFrames * samplesPerFrame`. Mimi is causal, so the two join without a
    /// seam. A chunk that ends before `earlyFrames` is returned whole and `early` isn't called.
    func synthesizeChunk(
        text: String,
        early: (([Float]) -> Void)? = nil
    ) throws -> (pcm: [Float], stats: ChunkStats) {
        var stats = ChunkStats()
        let tokenIDs = tokenizer.encode(text)
        guard !tokenIDs.isEmpty else { return ([], stats) }

        let clock = ContinuousClock()
        let start = clock.now
        var earlyMimi = Duration.zero
        var earlySamples = 0
        let earlyHandler: (([Float]) throws -> Void)? = early.map { early in
            { latents in
                let decodeStart = clock.now
                let pcm = try self.decodeMimi(latents, fadeIn: true)
                let decodeEnd = clock.now
                earlyMimi = decodeStart.duration(to: decodeEnd)
                stats.earlyDecodeMs = Self.ms(start.duration(to: decodeEnd))
                earlySamples = pcm.count
                early(pcm)
            }
        }
        let step = config.usesStateCache ? try makeStatefulStep() : try makeLegacyStep()
        let generated = try generateLatents(tokenIDs: tokenIDs, step: step, early: earlyHandler)
        let mimiStart = clock.now
        let frames = generated.latents.count / config.ldim
        var pcm: [Float]
        if earlySamples > 0 {
            pcm = frames > Self.earlyFrames
                ? Array(try decodeMimi(generated.latents, fadeIn: false).dropFirst(earlySamples))
                : []
        } else {
            pcm = try decodeMimi(generated.latents, fadeIn: true)
        }
        let end = clock.now

        stats.textTokens = generated.textTokens
        stats.prefillCalls = generated.prefillCalls
        stats.prefillMs = Self.ms(generated.prefill)
        stats.frames = frames
        stats.generateMs = Self.ms(generated.frames - earlyMimi)
        stats.mimiMs = Self.ms(mimiStart.duration(to: end) + earlyMimi)
        stats.audioSeconds = Double(earlySamples + pcm.count) / Double(config.sampleRate)
        stats.totalMs = Self.ms(start.duration(to: end))
        return (pcm, stats)
    }

    // MARK: - FlowLM steps

    /// One chunk's FlowLM inputs and how to run a call at a cache position.
    private struct Step {
        let latent: UnsafeMutablePointer<Float>
        let textID: UnsafeMutablePointer<Int32>
        let useText: UnsafeMutablePointer<Float>
        let noise: UnsafeMutablePointer<Float>
        /// Sets `pos` (and, for the old contract, the mask), runs the model and keeps the new KV.
        let run: (Int) throws -> MLFeatureProvider
        /// Up to `prefillLen` text tokens from a cache slot in one `prefill` call, on the same state (v2.1.0+).
        var prefill: ((ArraySlice<Int32>, Int) throws -> Void)?
        var prefillLen = 0
        /// Keeps the input arrays alive for the pointers above.
        let arrays: [MLMultiArray]
    }

    private func makeInputs() throws -> (latent: MLMultiArray, textID: MLMultiArray, useText: MLMultiArray, noise: MLMultiArray) {
        let ldim = NSNumber(value: config.ldim)
        return (
            try MLMultiArray(shape: [1, 1, ldim], dataType: .float32),
            try MLMultiArray(shape: [1, 1], dataType: .int32),
            try MLMultiArray(shape: [1], dataType: .float32),
            try MLMultiArray(shape: [1, ldim], dataType: .float32)
        )
    }

    private func step(
        inputs: (latent: MLMultiArray, textID: MLMultiArray, useText: MLMultiArray, noise: MLMultiArray),
        extra: [MLMultiArray],
        run: @escaping (Int) throws -> MLFeatureProvider
    ) -> Step {
        Step(
            latent: inputs.latent.dataPointer.bindMemory(to: Float.self, capacity: config.ldim),
            textID: inputs.textID.dataPointer.bindMemory(to: Int32.self, capacity: 1),
            useText: inputs.useText.dataPointer.bindMemory(to: Float.self, capacity: 1),
            noise: inputs.noise.dataPointer.bindMemory(to: Float.self, capacity: config.ldim),
            run: run,
            arrays: [inputs.latent, inputs.textID, inputs.useText, inputs.noise] + extra
        )
    }

    /// `stepContract` 2: a fresh Core ML state per chunk holding the voice prompt's KV; int32 `pos`.
    private func makeStatefulStep() throws -> Step {
        let promptLen = config.promptLen
        let heads = config.numHeads
        let headDim = config.headDim
        let headElems = heads * headDim

        let state = flowLM.makeState()
        for l in 0..<config.numLayers {
            for (kv, kind) in ["k", "v"].enumerated() {
                state.withMultiArray(for: "\(kind)_cache_\(l)") { arr in
                    let p = arr.dataPointer.bindMemory(to: Float16.self, capacity: arr.count)
                    p.initialize(repeating: 0, count: arr.count)
                    let sh = arr.strides[1].intValue
                    let st = arr.strides[2].intValue
                    let sd = arr.strides[3].intValue
                    let src = (l * 2 + kv) * promptLen * headElems
                    for t in 0..<promptLen {
                        for h in 0..<heads {
                            let from = src + t * headElems + h * headDim
                            let to = h * sh + t * st
                            for d in 0..<headDim {
                                p[to + d * sd] = Float16(promptKV[from + d])
                            }
                        }
                    }
                }
            }
        }

        let inputs = try makeInputs()
        let posArr = try MLMultiArray(shape: [1], dataType: .int32)
        let posPtr = posArr.dataPointer.bindMemory(to: Int32.self, capacity: 1)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "latent": MLFeatureValue(multiArray: inputs.latent),
            "text_id": MLFeatureValue(multiArray: inputs.textID),
            "use_text": MLFeatureValue(multiArray: inputs.useText),
            "noise": MLFeatureValue(multiArray: inputs.noise),
            "pos": MLFeatureValue(multiArray: posArr),
        ])
        let model = flowLM
        var result = step(inputs: inputs, extra: [posArr]) { pos in
            posPtr[0] = Int32(pos)
            return try model.prediction(from: provider, using: state)
        }
        if let prefillModel, let prefillLen = config.prefillLen, prefillLen > 0 {
            let idsArr = try MLMultiArray(shape: [1, NSNumber(value: prefillLen)], dataType: .int32)
            let idsPtr = idsArr.dataPointer.bindMemory(to: Int32.self, capacity: prefillLen)
            let prefillPos = try MLMultiArray(shape: [1], dataType: .int32)
            let prefillPosPtr = prefillPos.dataPointer.bindMemory(to: Int32.self, capacity: 1)
            let prefillProvider = try MLDictionaryFeatureProvider(dictionary: [
                "text_ids": MLFeatureValue(multiArray: idsArr),
                "pos": MLFeatureValue(multiArray: prefillPos),
            ])
            result.prefillLen = prefillLen
            result.prefill = { tokens, pos in
                idsPtr.initialize(repeating: 0, count: prefillLen)
                for (index, token) in tokens.enumerated() { idsPtr[index] = token }
                prefillPosPtr[0] = Int32(pos)
                _ = try prefillModel.prediction(from: prefillProvider, using: state)
                withExtendedLifetime(idsArr) {}
            }
        }
        return result
    }

    /// `stepContract` nil/1: the whole KV cache in, `new_k`/`new_v` copied back after each call; float `pos` and mask.
    private func makeLegacyStep() throws -> Step {
        let maxSeq = config.maxSeqLen
        let promptLen = config.promptLen
        let layers = config.numLayers
        let headElems = config.numHeads * config.headDim

        // KV cache [layers, 2, maxSeq, heads, headDim] with the pre-computed AU prompt KV at 0..<promptLen.
        let kvCache = try MLMultiArray(
            shape: [layers, 2, maxSeq, config.numHeads, config.headDim].map(NSNumber.init),
            dataType: .float32
        )
        let kvPtr = kvCache.dataPointer.bindMemory(to: Float.self, capacity: kvCache.count)
        kvPtr.initialize(repeating: 0, count: kvCache.count)
        let s0 = kvCache.strides[0].intValue
        let s1 = kvCache.strides[1].intValue
        let s2 = kvCache.strides[2].intValue
        for l in 0..<layers {
            for kv in 0..<2 {
                let srcOffset = (l * 2 + kv) * promptLen * headElems
                let dstBase = l * s0 + kv * s1
                for t in 0..<promptLen {
                    for h in 0..<headElems {
                        kvPtr[dstBase + t * s2 + h] = promptKV[srcOffset + t * headElems + h]
                    }
                }
            }
        }

        let inputs = try makeInputs()
        let posArr = try MLMultiArray(shape: [1], dataType: .float32)
        let posPtr = posArr.dataPointer.bindMemory(to: Float.self, capacity: 1)
        let maskLen = maxSeq + 1
        let maskArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: maskLen)], dataType: .float32)
        let maskPtr = maskArr.dataPointer.bindMemory(to: Float.self, capacity: maskLen)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "latent": MLFeatureValue(multiArray: inputs.latent),
            "text_id": MLFeatureValue(multiArray: inputs.textID),
            "use_text": MLFeatureValue(multiArray: inputs.useText),
            "noise": MLFeatureValue(multiArray: inputs.noise),
            "pos": MLFeatureValue(multiArray: posArr),
            "attn_mask": MLFeatureValue(multiArray: maskArr),
            "kv_cache": MLFeatureValue(multiArray: kvCache),
        ])
        let model = flowLM
        return step(inputs: inputs, extra: [kvCache, posArr, maskArr]) { pos in
            posPtr[0] = Float(pos)
            for i in 0..<maxSeq {
                maskPtr[i] = i < pos ? 0.0 : -1e9
            }
            maskPtr[maxSeq] = 0.0
            let out = try model.prediction(from: provider)
            if pos < maxSeq,
               let newK = out.featureValue(for: "new_k")?.multiArrayValue,
               let newV = out.featureValue(for: "new_v")?.multiArrayValue {
                let kPtr = newK.dataPointer.bindMemory(to: Float.self, capacity: newK.count)
                let vPtr = newV.dataPointer.bindMemory(to: Float.self, capacity: newV.count)
                let ks0 = newK.strides[0].intValue
                let vs0 = newV.strides[0].intValue
                for l in 0..<layers {
                    let kDst = l * s0 + pos * s2
                    let vDst = l * s0 + s1 + pos * s2
                    for h in 0..<headElems {
                        kvPtr[kDst + h] = kPtr[l * ks0 + h]
                        kvPtr[vDst + h] = vPtr[l * vs0 + h]
                    }
                }
            }
            return out
        }
    }

    /// Text prefill, then audio frames until end of speech (+2 frames) or `mimiChunkFrames`; stops before
    /// `pos == maxSeqLen`.
    private func generateLatents(
        tokenIDs: [Int32],
        step: Step,
        early: (([Float]) throws -> Void)?
    ) throws -> (latents: [Float], textTokens: Int, prefillCalls: Int, prefill: Duration, frames: Duration) {
        let ldim = config.ldim
        let maxSeq = config.maxSeqLen
        var pos = config.promptLen
        let clock = ContinuousClock()
        let start = clock.now

        // Text prefill
        step.latent.initialize(repeating: 0, count: ldim)
        step.useText[0] = 1.0
        step.noise.initialize(repeating: 0, count: ldim)
        var textTokens = 0
        var prefillCalls = 0
        // With `prefill`, `prefillLen` tokens per call while a whole (padded) call fits before maxSeq; tokens left
        // over, or all of them without the function, go through `main` one at a time.
        var next = 0
        if let prefill = step.prefill {
            while next < tokenIDs.count, pos + step.prefillLen <= maxSeq, !Task.isCancelled {
                let n = min(step.prefillLen, tokenIDs.count - next)
                try prefill(tokenIDs[next..<(next + n)], pos)
                pos += n
                next += n
                textTokens += n
                prefillCalls += 1
            }
        }
        for tid in tokenIDs[next...] {
            if Task.isCancelled || pos >= maxSeq { break }
            step.textID[0] = tid
            _ = try step.run(pos)
            pos += 1
            textTokens += 1
        }
        let framesStart = clock.now

        // Latent generation
        step.useText[0] = 0.0
        step.textID[0] = 0
        for i in 0..<ldim {
            step.latent[i] = i < bosEmb.count ? bosEmb[i] : 0
        }

        let std = Float(sqrt(max(0.0, config.temp)))
        var generatedLatents: [Float] = []
        generatedLatents.reserveCapacity(config.mimiChunkFrames * ldim)
        var eosStep: Int?

        for frame in 0..<config.mimiChunkFrames {
            if Task.isCancelled || pos >= maxSeq { break }
            fillGaussianNoise(step.noise, count: ldim, std: std)
            let out = try step.run(pos)
            pos += 1

            guard let nextLatent = out.featureValue(for: "next_latent")?.multiArrayValue else { break }
            let nextPtr = nextLatent.dataPointer.bindMemory(to: Float.self, capacity: ldim)
            for i in 0..<ldim {
                let v = nextPtr[i]
                generatedLatents.append(v)
                step.latent[i] = v
            }

            if eosStep == nil, frame >= 5,
               let eosVal = out.featureValue(for: "eos_logit")?.multiArrayValue {
                let eosLogit = eosVal.dataPointer.bindMemory(to: Float.self, capacity: 1)[0]
                if Double(eosLogit) > config.eosThreshold {
                    eosStep = frame
                }
            }
            if let eosStep, frame >= eosStep + 2 {
                break
            }
            if let early, frame + 1 == Self.earlyFrames {
                try early(generatedLatents)
            }
        }
        withExtendedLifetime(step.arrays) {}
        return (
            generatedLatents, textTokens, prefillCalls, start.duration(to: framesStart), framesStart.duration(to: clock.now)
        )
    }

    // MARK: - Mimi

    /// Mimi decode `[1, mimiChunkFrames, ldim]` (zero-padded) -> `[1, 1, 245760]`, cut to the generated frames, with an
    /// optional 5 ms fade-in.
    private func decodeMimi(_ generatedLatents: [Float], fadeIn: Bool) throws -> [Float] {
        let ldim = config.ldim
        let nFrames = generatedLatents.count / ldim
        guard nFrames > 0 else { return [] }

        let mimiIn = try MLMultiArray(
            shape: [1, NSNumber(value: config.mimiChunkFrames), NSNumber(value: ldim)],
            dataType: .float32
        )
        let mimiInPtr = mimiIn.dataPointer.bindMemory(to: Float.self, capacity: mimiIn.count)
        mimiInPtr.initialize(repeating: 0, count: mimiIn.count)
        generatedLatents.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                mimiInPtr.update(from: base, count: min(generatedLatents.count, mimiIn.count))
            }
        }

        let mimiProvider = try MLDictionaryFeatureProvider(dictionary: [
            "latents": MLFeatureValue(multiArray: mimiIn)
        ])
        let mimiOut = try mimiDecoder.prediction(from: mimiProvider)
        guard let audioArr = mimiOut.featureValue(for: "audio")?.multiArrayValue else { return [] }

        let sampleCount = min(nFrames * config.samplesPerFrame, audioArr.count)
        guard sampleCount > 0 else { return [] }

        var pcm = [Float](repeating: 0, count: sampleCount)
        if audioArr.dataType == .float16 {
            let audioPtr = audioArr.dataPointer.bindMemory(to: Float16.self, capacity: sampleCount)
            for i in 0..<sampleCount { pcm[i] = Float(audioPtr[i]) }
        } else {
            let audioPtr = audioArr.dataPointer.bindMemory(to: Float.self, capacity: sampleCount)
            for i in 0..<sampleCount { pcm[i] = audioPtr[i] }
        }

        // Apply 5 ms (120-sample at 24 kHz) linear fade-in to avoid any initial step click.
        let fadeSamples = fadeIn ? min(120, pcm.count) : 0
        if fadeSamples > 0 {
            for i in 0..<fadeSamples {
                pcm[i] *= Float(i) / Float(fadeSamples)
            }
        }
        return pcm
    }

    static func seconds(_ duration: Duration) -> Double {
        let (s, atto) = duration.components
        return Double(s) + Double(atto) / 1e18
    }

    static func ms(_ duration: Duration) -> Double { seconds(duration) * 1000 }

    static func computePlanSummary() async -> String {
        guard let dir = PocketVoiceStore.pocketDirectory, PocketVoiceStore.isInstalled else {
            return "Pocket TTS not downloaded (downloads on first offline Speak)"
        }
        guard #available(iOS 17.4, *) else {
            return "Compute plan requires iOS 17.4+"
        }
        do {
            let flowConfig = configuration()
            let mimiConfig = configuration()

            let flowURL = dir.appendingPathComponent("PocketFlowLMStep.mlmodelc")
            var flowSummary = try await summarizeComputePlan(
                for: flowURL,
                label: "FlowLM",
                configuration: flowConfig
            )
            if let cfg = try? loadConfig(from: dir), cfg.usesStateCache, (cfg.prefillLen ?? 0) > 0 {
                flowSummary += " • " + (try await summarizeComputePlan(
                    for: flowURL,
                    label: "prefill",
                    configuration: configuration(function: "prefill"),
                    function: "prefill"
                ))
            }
            let mimiSummary = try await summarizeComputePlan(
                for: dir.appendingPathComponent("PocketMimiDecoder.mlmodelc"),
                label: "Mimi",
                configuration: mimiConfig
            )
            let prefix = PocketVoiceStore.installedManifestSummary.map { "\($0) • " } ?? ""
            let update = PocketVoiceStore.isUpdateAvailable
                ? " • Update available (v\(PocketVoiceStore.bundleVersion))"
                : ""
            return "\(prefix)\(flowSummary) • \(mimiSummary)\(update)"
        } catch {
            return "Compute plan unavailable: \(error.localizedDescription)"
        }
    }

    @available(iOS 17.4, *)
    private static func summarizeComputePlan(
        for compiledURL: URL,
        label: String,
        configuration: MLModelConfiguration,
        function: String = "main"
    ) async throws -> String {
        let plan = try await MLComputePlan.load(contentsOf: compiledURL, configuration: configuration)
        var npu = 0
        var cpu = 0
        var gpu = 0

        func tally(_ device: MLComputeDevice?) {
            switch device {
            case .neuralEngine: npu += 1
            case .cpu: cpu += 1
            case .gpu: gpu += 1
            case .none: break
            @unknown default: break
            }
        }

        if case .program(let program) = plan.modelStructure {
            if let main = program.functions[function] {
                for op in main.block.operations {
                    tally(plan.deviceUsage(for: op)?.preferred)
                }
            }
        } else if case .neuralNetwork(let network) = plan.modelStructure {
            for layer in network.layers {
                tally(plan.deviceUsage(for: layer)?.preferred)
            }
        }

        let total = npu + cpu + gpu
        guard total > 0 else { return "\(label): 0 ops" }
        var parts = ["\(npu)/\(total) NPU"]
        if cpu > 0 { parts.append("\(cpu) CPU") }
        if gpu > 0 { parts.append("\(gpu) GPU") }
        return "\(label): " + parts.joined(separator: ", ")
    }

    private func fillGaussianNoise(_ ptr: UnsafeMutablePointer<Float>, count: Int, std: Float) {
        var i = 0
        while i < count {
            let u1 = max(Float.leastNormalMagnitude, Float.random(in: 0..<1))
            let u2 = Float.random(in: 0..<1)
            let mag = std * sqrtf(-2.0 * logf(u1))
            let angle = 2.0 * Float.pi * u2
            ptr[i] = mag * cosf(angle)
            if i + 1 < count {
                ptr[i + 1] = mag * sinf(angle)
            }
            i += 2
        }
    }

    private static func loadFloatArray(from url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        let count = data.count / MemoryLayout<Float>.size
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(count))
        }
    }
}
