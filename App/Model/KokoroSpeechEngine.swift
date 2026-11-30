import AVFoundation
import CoreML
import FUMailKit
import Foundation

/// On-device Kokoro-82M (`am_puck`) neural TTS engine using CoreML + AVAudioEngine.
/// Reads models from the shared App Group directory (`KokoroVoiceStore.kokoroDirectory`).
final class KokoroSpeechEngine: @unchecked Sendable {
    private let encoder: MLModel
    private let decoder: MLModel
    private let phonemizer: KokoroPhonemizer
    private let styleTable: [Float]
    private let styleRows: Int

    private init(
        encoder: MLModel,
        decoder: MLModel,
        phonemizer: KokoroPhonemizer,
        styleTable: [Float],
        styleRows: Int
    ) {
        self.encoder = encoder
        self.decoder = decoder
        self.phonemizer = phonemizer
        self.styleTable = styleTable
        self.styleRows = styleRows
    }

    static var isAvailable: Bool {
        locateResource("kokoro_vocab", ext: "json") != nil &&
        locateResource("am_puck_style", ext: "bin") != nil &&
        locateModel("KokoroPuckEncoder") != nil &&
        locateModel("KokoroPuckDecoder") != nil
    }

    static func load() throws -> KokoroSpeechEngine {
        guard
            let vocabURL = locateResource("kokoro_vocab", ext: "json"),
            let styleURL = locateResource("am_puck_style", ext: "bin"),
            let encURL = locateModel("KokoroPuckEncoder"),
            let decURL = locateModel("KokoroPuckDecoder")
        else {
            throw NSError(domain: "KokoroSpeechEngine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Kokoro model assets are not installed."
            ])
        }

        let vocabData = try Data(contentsOf: vocabURL)
        let vocab = try JSONDecoder().decode([String: Int].self, from: vocabData)

        var lexicon: [String: String] = [:]
        if let lexURL = locateResource("en_us_lexicon", ext: "json"),
           let lexData = try? Data(contentsOf: lexURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: lexData) {
            lexicon = decoded
        }

        let styleData = try Data(contentsOf: styleURL)
        let floatCount = styleData.count / MemoryLayout<Float>.size
        let styleTable = styleData.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(floatCount))
        }
        let styleRows = max(1, floatCount / 256)

        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly

        let encCompiled = try compiledURL(for: encURL)
        let decCompiled = try compiledURL(for: decURL)
        let encoder = try MLModel(contentsOf: encCompiled, configuration: config)
        let decoder = try MLModel(contentsOf: decCompiled, configuration: config)

        let phonemizer = KokoroPhonemizer(
            vocab: vocab,
            lexicon: lexicon,
            customIPA: KokoroVoiceStore.mergedPronunciations
        )
        return KokoroSpeechEngine(
            encoder: encoder,
            decoder: decoder,
            phonemizer: phonemizer,
            styleTable: styleTable,
            styleRows: styleRows
        )
    }

    func tokenChunks(for text: String) -> [[Int32]] {
        let ipa = phonemizer.phonemize(text)
        return phonemizer.chunkTokenIDs(from: ipa)
    }

    func synthesizeChunks(for text: String) throws -> [[Float]] {
        let chunks = tokenChunks(for: text)
        var results: [[Float]] = []
        results.reserveCapacity(chunks.count)
        for chunk in chunks {
            if Task.isCancelled { break }
            let pcm = try synthesizeChunk(tokens: chunk)
            if !pcm.isEmpty {
                results.append(pcm)
            }
        }
        return results
    }

    func synthesizeChunk(tokens: [Int32]) throws -> [Float] {
        let bucketSize = KokoroPhonemizer.bucketSize
        let maxFrames = KokoroPhonemizer.maxFrames
        let tokenCount = min(tokens.count, bucketSize)

        let inputIDs = try MLMultiArray(shape: [1, NSNumber(value: bucketSize)], dataType: .int32)
        let idPtr = inputIDs.dataPointer.bindMemory(to: Int32.self, capacity: bucketSize)
        for i in 0..<bucketSize {
            idPtr[i] = i < tokenCount ? tokens[i] : 0
        }

        let styleIdx = min(tokenCount, styleRows - 1)
        let styleOffset = styleIdx * 256
        let refS = try MLMultiArray(shape: [1, 256], dataType: .float32)
        let stylePtr = refS.dataPointer.bindMemory(to: Float.self, capacity: 256)
        for i in 0..<256 {
            stylePtr[i] = styleTable[styleOffset + i]
        }

        let speed = try MLMultiArray(shape: [1], dataType: .float32)
        speed.dataPointer.bindMemory(to: Float.self, capacity: 1)[0] = 1.2

        let encProvider = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputIDs),
            "ref_s": MLFeatureValue(multiArray: refS),
            "speed": MLFeatureValue(multiArray: speed),
        ])
        let encOut = try encoder.prediction(from: encProvider)

        var predDurArray: MLMultiArray?
        var dArray: MLMultiArray?
        var tEnArray: MLMultiArray?

        for name in encOut.featureNames {
            guard let arr = encOut.featureValue(for: name)?.multiArrayValue else { continue }
            let shape = arr.shape.map(\.intValue)
            if shape == [bucketSize] {
                predDurArray = arr
            } else if shape == [1, bucketSize, 640] {
                dArray = arr
            } else if shape == [1, 512, bucketSize] {
                tEnArray = arr
            }
        }

        guard let predDurArr = predDurArray, let dArr = dArray, let tEnArr = tEnArray else {
            throw NSError(domain: "KokoroSpeechEngine", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Unexpected CoreML encoder output shapes."
            ])
        }

        let predDur = readInt32Array(predDurArr, count: bucketSize)
        let (alnMatrix, activeFrames) = KokoroPhonemizer.buildAlignmentMatrix(
            predDur: predDur,
            tokenCount: tokenCount,
            bucketSize: bucketSize,
            maxFrames: maxFrames
        )
        guard activeFrames > 0 else { return [] }

        let alnMulti = try MLMultiArray(
            shape: [1, NSNumber(value: bucketSize), NSNumber(value: maxFrames)],
            dataType: .float32
        )
        let alnPtr = alnMulti.dataPointer.bindMemory(to: Float.self, capacity: alnMatrix.count)
        alnMatrix.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                alnPtr.update(from: base, count: alnMatrix.count)
            }
        }

        let decProvider = try MLDictionaryFeatureProvider(dictionary: [
            "d": MLFeatureValue(multiArray: dArr),
            "t_en": MLFeatureValue(multiArray: tEnArr),
            "pred_aln_trg": MLFeatureValue(multiArray: alnMulti),
            "ref_s": MLFeatureValue(multiArray: refS),
        ])
        let decOut = try decoder.prediction(from: decProvider)

        guard
            let firstOut = decOut.featureNames.first,
            let audioArr = decOut.featureValue(for: firstOut)?.multiArrayValue
        else {
            return []
        }

        let sampleCount = min(activeFrames * KokoroPhonemizer.samplesPerFrame, audioArr.count)
        return readFloatArray(audioArr, count: sampleCount)
    }

    private func readInt32Array(_ array: MLMultiArray, count: Int) -> [Int32] {
        var result = [Int32](repeating: 0, count: count)
        if array.dataType == .int32 {
            let ptr = array.dataPointer.bindMemory(to: Int32.self, capacity: count)
            for i in 0..<count { result[i] = ptr[i] }
        } else {
            for i in 0..<count { result[i] = array[i].int32Value }
        }
        return result
    }

    private func readFloatArray(_ array: MLMultiArray, count: Int) -> [Float] {
        var result = [Float](repeating: 0, count: count)
        if array.dataType == .float32 {
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            for i in 0..<count { result[i] = ptr[i] }
        } else {
            for i in 0..<count { result[i] = array[i].floatValue }
        }
        return result
    }

    private static func compiledURL(for url: URL) throws -> URL {
        if url.pathExtension == "mlmodelc" {
            return url
        }
        return try MLModel.compileModel(at: url)
    }

    private static func locateModel(_ name: String) -> URL? {
        locateResource(name, ext: "mlmodelc") ?? locateResource(name, ext: "mlpackage")
    }

    private static func locateResource(_ name: String, ext: String) -> URL? {
        if let groupDir = KokoroVoiceStore.kokoroDirectory {
            let candidate = groupDir.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Kokoro")
            ?? Bundle.main.url(forResource: name, withExtension: ext)
    }
}
