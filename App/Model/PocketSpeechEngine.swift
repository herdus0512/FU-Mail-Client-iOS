import CoreML
import Foundation
import FUMailKit

/// On-device Kyutai Pocket TTS (`en-AU`) CoreML speech engine.
/// Uses `PocketFlowLMStep.mlmodelc` on `.cpuAndNeuralEngine` and `PocketMimiDecoder.mlmodelc` on `.cpuOnly`.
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
    }

    let config: Config
    private let flowLM: MLModel
    private let mimiDecoder: MLModel
    private let tokenizer: PocketTokenizer
    private let promptKV: [Float]
    private let bosEmb: [Float]

    private init(
        config: Config,
        flowLM: MLModel,
        mimiDecoder: MLModel,
        tokenizer: PocketTokenizer,
        promptKV: [Float],
        bosEmb: [Float]
    ) {
        self.config = config
        self.flowLM = flowLM
        self.mimiDecoder = mimiDecoder
        self.tokenizer = tokenizer
        self.promptKV = promptKV
        self.bosEmb = bosEmb
    }

    static var isAvailable: Bool {
        PocketVoiceStore.isInstalled
    }

    static func load() throws -> PocketSpeechEngine {
        guard let dir = PocketVoiceStore.pocketDirectory, PocketVoiceStore.isInstalled else {
            throw NSError(domain: "PocketSpeechEngine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Pocket TTS assets are not installed."
            ])
        }

        let configData = try Data(contentsOf: dir.appendingPathComponent("pocket_config.json"))
        let cfg = try JSONDecoder().decode(Config.self, from: configData)

        let tokData = try Data(contentsOf: dir.appendingPathComponent("pocket_tokenizer.json"))
        let tokenizer = try PocketTokenizer(data: tokData)

        let promptKV = try loadFloatArray(from: dir.appendingPathComponent("pocket_au_prompt_kv.bin"))
        let bosEmb = try loadFloatArray(from: dir.appendingPathComponent("pocket_bos_emb.bin"))

        let flowConfig = MLModelConfiguration()
        flowConfig.computeUnits = .cpuAndNeuralEngine
        let mimiConfig = MLModelConfiguration()
        mimiConfig.computeUnits = .cpuOnly

        let flowURL = dir.appendingPathComponent("PocketFlowLMStep.mlmodelc")
        let mimiURL = dir.appendingPathComponent("PocketMimiDecoder.mlmodelc")
        let flowLM = try MLModel(contentsOf: flowURL, configuration: flowConfig)
        let mimiDecoder = try MLModel(contentsOf: mimiURL, configuration: mimiConfig)

        return PocketSpeechEngine(
            config: cfg,
            flowLM: flowLM,
            mimiDecoder: mimiDecoder,
            tokenizer: tokenizer,
            promptKV: promptKV,
            bosEmb: bosEmb
        )
    }

    func synthesizeChunks(for text: String) throws -> [[Float]] {
        let normalized = PocketTextNormalizer.normalize(text, phonetics: PocketVoiceStore.customPhonetics)
        let chunks = PocketTokenizer.chunkText(normalized).map(PocketTextNormalizer.cleanChunk).filter { !$0.isEmpty }
        var results: [[Float]] = []
        results.reserveCapacity(chunks.count)
        for chunk in chunks {
            if Task.isCancelled { break }
            let pcm = try synthesizeChunk(text: chunk)
            if !pcm.isEmpty {
                results.append(pcm)
            }
        }
        return results
    }

    func synthesizeChunk(text: String) throws -> [Float] {
        let tokenIDs = tokenizer.encode(text)
        guard !tokenIDs.isEmpty else { return [] }

        let maxSeq = config.maxSeqLen
        let promptLen = config.promptLen
        let ldim = config.ldim
        let layers = config.numLayers
        let heads = config.numHeads
        let headDim = config.headDim
        let headElems = heads * headDim

        // 1. Initialize KV cache [layers, 2, maxSeq, heads, headDim] with pre-computed AU prompt KV at 0..<promptLen.
        let kvCache = try MLMultiArray(
            shape: [layers, 2, maxSeq, heads, headDim].map(NSNumber.init),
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

        var pos = promptLen

        let latentArr = try MLMultiArray(shape: [1, 1, NSNumber(value: ldim)], dataType: .float32)
        let latentPtr = latentArr.dataPointer.bindMemory(to: Float.self, capacity: ldim)
        let textIDArr = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let textIDPtr = textIDArr.dataPointer.bindMemory(to: Int32.self, capacity: 1)
        let useTextArr = try MLMultiArray(shape: [1], dataType: .float32)
        let useTextPtr = useTextArr.dataPointer.bindMemory(to: Float.self, capacity: 1)
        let noiseArr = try MLMultiArray(shape: [1, NSNumber(value: ldim)], dataType: .float32)
        let noisePtr = noiseArr.dataPointer.bindMemory(to: Float.self, capacity: ldim)
        let posArr = try MLMultiArray(shape: [1], dataType: .float32)
        let posPtr = posArr.dataPointer.bindMemory(to: Float.self, capacity: 1)
        let maskLen = maxSeq + 1
        let maskArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: maskLen)], dataType: .float32)
        let maskPtr = maskArr.dataPointer.bindMemory(to: Float.self, capacity: maskLen)

        func updateMask(for currentPos: Int) {
            for i in 0..<maxSeq {
                maskPtr[i] = i < currentPos ? 0.0 : -1e9
            }
            maskPtr[maxSeq] = 0.0
        }

        func copyNewKV(from out: MLFeatureProvider, at currentPos: Int) {
            guard currentPos < maxSeq,
                  let newK = out.featureValue(for: "new_k")?.multiArrayValue,
                  let newV = out.featureValue(for: "new_v")?.multiArrayValue
            else { return }
            let kPtr = newK.dataPointer.bindMemory(to: Float.self, capacity: newK.count)
            let vPtr = newV.dataPointer.bindMemory(to: Float.self, capacity: newV.count)
            let ks0 = newK.strides[0].intValue
            let vs0 = newV.strides[0].intValue
            for l in 0..<layers {
                let kDst = l * s0 + currentPos * s2
                let vDst = l * s0 + s1 + currentPos * s2
                let kSrc = l * ks0
                let vSrc = l * vs0
                for h in 0..<headElems {
                    kvPtr[kDst + h] = kPtr[kSrc + h]
                    kvPtr[vDst + h] = vPtr[vSrc + h]
                }
            }
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "latent": MLFeatureValue(multiArray: latentArr),
            "text_id": MLFeatureValue(multiArray: textIDArr),
            "use_text": MLFeatureValue(multiArray: useTextArr),
            "noise": MLFeatureValue(multiArray: noiseArr),
            "pos": MLFeatureValue(multiArray: posArr),
            "attn_mask": MLFeatureValue(multiArray: maskArr),
            "kv_cache": MLFeatureValue(multiArray: kvCache),
        ])

        // 2. Text prefill
        latentPtr.initialize(repeating: 0, count: ldim)
        useTextPtr[0] = 1.0
        noisePtr.initialize(repeating: 0, count: ldim)

        for tid in tokenIDs {
            if Task.isCancelled || pos >= maxSeq { break }
            textIDPtr[0] = tid
            posPtr[0] = Float(pos)
            updateMask(for: pos)
            let out = try flowLM.prediction(from: provider)
            copyNewKV(from: out, at: pos)
            pos += 1
        }

        // 3. Latent generation
        useTextPtr[0] = 0.0
        textIDPtr[0] = 0
        for i in 0..<ldim {
            latentPtr[i] = i < bosEmb.count ? bosEmb[i] : 0
        }

        let std = Float(sqrt(max(0.0, config.temp)))
        var generatedLatents: [Float] = []
        generatedLatents.reserveCapacity(config.mimiChunkFrames * ldim)
        var eosStep: Int?

        for step in 0..<config.mimiChunkFrames {
            if Task.isCancelled || pos >= maxSeq { break }
            fillGaussianNoise(noisePtr, count: ldim, std: std)
            posPtr[0] = Float(pos)
            updateMask(for: pos)

            let out = try flowLM.prediction(from: provider)
            copyNewKV(from: out, at: pos)
            pos += 1

            guard let nextLatent = out.featureValue(for: "next_latent")?.multiArrayValue else { break }
            let nextPtr = nextLatent.dataPointer.bindMemory(to: Float.self, capacity: ldim)
            for i in 0..<ldim {
                let v = nextPtr[i]
                generatedLatents.append(v)
                latentPtr[i] = v
            }

            if eosStep == nil, step >= 5,
               let eosVal = out.featureValue(for: "eos_logit")?.multiArrayValue {
                let eosLogit = eosVal.dataPointer.bindMemory(to: Float.self, capacity: 1)[0]
                if Double(eosLogit) > config.eosThreshold {
                    eosStep = step
                }
            }
            if let eosStep, step >= eosStep + 2 {
                break
            }
        }

        let nFrames = generatedLatents.count / ldim
        guard nFrames > 0 else { return [] }

        // 4. Mimi decode [1, mimiChunkFrames, ldim] -> [1, 1, 245760]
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
        let audioPtr = audioArr.dataPointer.bindMemory(to: Float.self, capacity: sampleCount)
        for i in 0..<sampleCount {
            pcm[i] = audioPtr[i]
        }

        // Apply 5 ms (120-sample at 24 kHz) linear fade-in to avoid any initial step click.
        let fadeSamples = min(120, pcm.count)
        if fadeSamples > 0 {
            for i in 0..<fadeSamples {
                pcm[i] *= Float(i) / Float(fadeSamples)
            }
        }
        return pcm
    }

    static func computePlanSummary() async -> String {
        guard let dir = PocketVoiceStore.pocketDirectory, PocketVoiceStore.isInstalled else {
            return "Pocket TTS not downloaded (downloads on first offline Speak)"
        }
        guard #available(iOS 17.4, *) else {
            return "Compute plan requires iOS 17.4+"
        }
        do {
            let flowConfig = MLModelConfiguration()
            flowConfig.computeUnits = .cpuAndNeuralEngine
            let mimiConfig = MLModelConfiguration()
            mimiConfig.computeUnits = .cpuOnly

            let flowSummary = try await summarizeComputePlan(
                for: dir.appendingPathComponent("PocketFlowLMStep.mlmodelc"),
                label: "FlowLM",
                configuration: flowConfig
            )
            let mimiSummary = try await summarizeComputePlan(
                for: dir.appendingPathComponent("PocketMimiDecoder.mlmodelc"),
                label: "Mimi",
                configuration: mimiConfig
            )
            let prefix = PocketVoiceStore.installedManifestSummary.map { "\($0) • " } ?? ""
            return "\(prefix)\(flowSummary) • \(mimiSummary)"
        } catch {
            return "Compute plan unavailable: \(error.localizedDescription)"
        }
    }

    @available(iOS 17.4, *)
    private static func summarizeComputePlan(
        for compiledURL: URL,
        label: String,
        configuration: MLModelConfiguration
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
            if let main = program.functions["main"] {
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
