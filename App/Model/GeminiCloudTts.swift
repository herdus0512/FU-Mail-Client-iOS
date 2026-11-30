import Foundation
import Network

/// Calls Gemini Cloud TTS (`gemini-3.8-flash-lite-tts`, `en-AU`, `Puck`) with fast offline
/// detection and short timeouts so callers can fall back to offline Kokoro immediately.
enum GeminiCloudTts {
    struct AudioResult: Sendable {
        let samples: [Float]
        let sampleRate: Int
    }

    enum CloudError: Error, LocalizedError {
        case offline
        case invalidResponse
        case httpError(Int)
        case emptyAudio

        var errorDescription: String? {
            switch self {
            case .offline: return "Offline"
            case .invalidResponse: return "Invalid Gemini TTS response"
            case .httpError(let code): return "Gemini TTS HTTP \(code)"
            case .emptyAudio: return "Gemini TTS returned empty audio"
            }
        }
    }

    private static let endpoint = URL(
        string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash-lite-tts:generateContent"
    )!

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    static func synthesize(
        text: String,
        apiKey: String,
        customIPA: [(word: String, ipa: String)] = []
    ) async throws -> AudioResult {
        guard await isNetworkSatisfied() else {
            throw CloudError.offline
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let systemInstruction = buildPronunciationInstruction(for: text, customIPA: customIPA)
        let payload = RequestBody(
            systemInstruction: systemInstruction.map { .init(parts: [.init(text: $0)]) },
            contents: [.init(parts: [.init(text: text)])],
            generationConfig: .init(
                responseModalities: ["AUDIO"],
                speechConfig: .init(
                    languageCode: "en-AU",
                    voiceConfig: .init(prebuiltVoiceConfig: .init(voiceName: "Puck"))
                )
            )
        )
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw CloudError.httpError(http.statusCode)
        }

        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        guard
            let inline = decoded.candidates?.first?.content?.parts?.first?.inlineData,
            let rawB64 = inline.data,
            let pcmBytes = Data(base64Encoded: rawB64),
            pcmBytes.count >= 2
        else {
            throw CloudError.emptyAudio
        }

        let sampleRate = parseSampleRate(from: inline.mimeType) ?? 24_000
        let sampleCount = pcmBytes.count / 2
        var samples = [Float](repeating: 0, count: sampleCount)
        pcmBytes.withUnsafeBytes { raw in
            let int16Ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                samples[i] = Float(Int16(littleEndian: int16Ptr[i])) / 32_768.0
            }
        }
        return AudioResult(samples: samples, sampleRate: sampleRate)
    }

    private static func isNetworkSatisfied() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "com.h3rdus.fumail.netcheck")
            nonisolated(unsafe) var resumed = false
            monitor.pathUpdateHandler = { path in
                guard !resumed else { return }
                resumed = true
                monitor.cancel()
                continuation.resume(returning: path.status == .satisfied)
            }
            monitor.start(queue: queue)
        }
    }

    private static func parseSampleRate(from mimeType: String?) -> Int? {
        guard let mimeType else { return nil }
        for part in mimeType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed.hasPrefix("rate="), let rate = Int(trimmed.dropFirst(5)) {
                return rate
            }
        }
        return nil
    }

    private static func buildPronunciationInstruction(
        for text: String,
        customIPA: [(word: String, ipa: String)]
    ) -> String? {
        guard !customIPA.isEmpty else { return nil }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        var hints: [String] = []
        for (word, ipa) in customIPA {
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  regex.firstMatch(in: text, range: fullRange) != nil
            else { continue }
            hints.append("\(word) (/\(ipa)/)")
        }
        guard !hints.isEmpty else { return nil }
        return "Use these exact IPA pronunciations when reading aloud: \(hints.joined(separator: ", "))."
    }

    private struct RequestBody: Encodable {
        struct Content: Encodable {
            struct Part: Encodable { let text: String }
            let parts: [Part]
        }
        struct GenerationConfig: Encodable {
            struct SpeechConfig: Encodable {
                struct VoiceConfig: Encodable {
                    struct PrebuiltVoiceConfig: Encodable { let voiceName: String }
                    let prebuiltVoiceConfig: PrebuiltVoiceConfig
                }
                let languageCode: String
                let voiceConfig: VoiceConfig
            }
            let responseModalities: [String]
            let speechConfig: SpeechConfig
        }
        let systemInstruction: Content?
        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    private struct ResponseBody: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    struct InlineData: Decodable {
                        let mimeType: String?
                        let data: String?
                    }
                    let inlineData: InlineData?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?
    }
}
