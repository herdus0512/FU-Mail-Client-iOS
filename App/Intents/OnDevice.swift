import AVFoundation
import FoundationModels
import FUMailKit
import Observation

/// A sentence or two about a quick look, written by Apple Intelligence's model on this iPhone (as the
/// Android app's Gemini Nano): nothing is sent anywhere. Fails with words to show when it can't.
enum OnDeviceSummary {
    struct Problem: Error { var message: String }

    static func summarize(_ kind: QuickLook, lines: String) async -> Result<String, Problem> {
        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(.deviceNotEligible):
            return .failure(Problem(message: "This iPhone can't write summaries on the device (no Apple Intelligence)."))
        case .unavailable(.appleIntelligenceNotEnabled):
            return .failure(Problem(message: "Apple Intelligence is off (Settings → Apple Intelligence & Siri)."))
        case .unavailable(.modelNotReady):
            return .failure(Problem(message: "Apple Intelligence isn't ready on this iPhone yet. Try again in a minute."))
        case .unavailable:
            return .failure(Problem(message: "Apple Intelligence can't write a summary right now."))
        }
        do {
            let text = try await LanguageModelSession().respond(to: kind.summaryPrompt(lines)).content
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .failure(Problem(message: "Apple Intelligence couldn't write a summary: it gave no answer."))
                : .success(text)
        } catch {
            return .failure(Problem(message: "Apple Intelligence couldn't write a summary: \(error.localizedDescription)"))
        }
    }

    /// For Siri: the summary, or nil when there's none within `limit` (Siri then reads the list).
    static func summary(_ kind: QuickLook, lines: String, limit: Duration = .seconds(5)) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { try? await summarize(kind, lines: lines).get() }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// Reads text aloud using Gemini Cloud TTS (`en-AU`, `Puck`) when online, falling back to
/// offline Kokoro-82M (`am_puck`) in `group.com.h3rdus.fuapp/Kokoro/` and then `AVSpeechSynthesizer`.
@MainActor
@Observable
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var isSpeaking = false
    private(set) var isSynthesizing = false
    private(set) var statusNote: String?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var synthTask: Task<Void, Never>?
    @ObservationIgnored private var cachedEngine: KokoroSpeechEngine?
    @ObservationIgnored private var loadTask: Task<KokoroSpeechEngine, Error>?

    override init() {
        super.init()
        synthesizer.delegate = self
        if KokoroSpeechEngine.isAvailable {
            _ = startPrewarmIfNeeded()
        }
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        stop()
        configureAudioSession()
        statusNote = nil
        isSpeaking = true
        isSynthesizing = true

        synthTask = Task { [weak self] in
            guard let self else { return }
            do {
                let apiKey = KokoroVoiceStore.geminiApiKey
                if KokoroVoiceStore.useCloudTts, !apiKey.isEmpty {
                    do {
                        let cloud = try await GeminiCloudTts.synthesize(
                            text: trimmed,
                            apiKey: apiKey,
                            customIPA: KokoroVoiceStore.mergedPronunciations
                        )
                        if Task.isCancelled { return }
                        self.isSynthesizing = false
                        try self.playPCMChunks([cloud.samples], sampleRate: Double(cloud.sampleRate))
                        return
                    } catch {
                        if Task.isCancelled { return }
                        // Fall through to offline Kokoro on offline/timeout/HTTP error.
                    }
                }

                if !KokoroSpeechEngine.isAvailable {
                    self.statusNote = "Downloading Kokoro voice (289 MB)…"
                    _ = try await KokoroVoiceStore.ensureInstalled()
                    if Task.isCancelled { return }
                    self.statusNote = nil
                }
                let engine = try await self.loadOrReuseKokoro()
                let chunks = try await Task.detached(priority: .userInitiated) {
                    try engine.synthesizeChunks(for: trimmed)
                }.value
                self.isSynthesizing = false
                if Task.isCancelled { return }
                if chunks.isEmpty {
                    self.isSpeaking = false
                    return
                }
                try self.playPCMChunks(chunks)
            } catch {
                self.isSynthesizing = false
                if !Task.isCancelled {
                    self.statusNote = "Kokoro unavailable (\(error.localizedDescription)); using system voice."
                    self.speakWithSystemTTS(trimmed)
                }
            }
        }
    }

    func stop() {
        synthTask?.cancel()
        synthTask = nil
        playerNode?.stop()
        audioEngine?.stop()
        audioEngine = nil
        playerNode = nil
        synthesizer.stopSpeaking(at: .immediate)
        isSynthesizing = false
        isSpeaking = false
    }

    private func startPrewarmIfNeeded() -> Task<KokoroSpeechEngine, Error> {
        if let loadTask { return loadTask }
        let task = Task.detached(priority: .utility) {
            try KokoroSpeechEngine.load()
        }
        loadTask = task
        return task
    }

    private func loadOrReuseKokoro() async throws -> KokoroSpeechEngine {
        if let cachedEngine { return cachedEngine }
        do {
            let loaded = try await startPrewarmIfNeeded().value
            cachedEngine = loaded
            return loaded
        } catch {
            loadTask = nil
            throw error
        }
    }

    private func playPCMChunks(_ chunks: [[Float]], sampleRate: Double = Double(KokoroPhonemizer.sampleRate)) throws {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 1
        ) else {
            isSpeaking = false
            return
        }

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()

        self.audioEngine = engine
        self.playerNode = node

        var scheduled = 0
        for (index, samples) in chunks.enumerated() {
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
            ) else { continue }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            if let channel = buffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        channel.update(from: base, count: samples.count)
                    }
                }
            }
            scheduled += 1
            let isLast = index == chunks.count - 1
            node.scheduleBuffer(buffer) { [weak self] in
                if isLast {
                    Task { @MainActor [weak self] in
                        self?.isSpeaking = false
                    }
                }
            }
        }

        if scheduled == 0 {
            isSpeaking = false
            return
        }
        node.play()
    }

    private func speakWithSystemTTS(_ text: String) {
        let ipaMap = Dictionary(
            KokoroVoiceStore.mergedPronunciations.map { ($0.word, $0.ipa) },
            uniquingKeysWith: { first, _ in first }
        )
        let parts = SpokenText.utteranceParts(summary: text, else: text, ipa: ipaMap)
        let attributed = NSMutableAttributedString(string: parts.text)
        let ipaKey = NSAttributedString.Key(AVSpeechSynthesisIPANotationAttribute)
        for item in parts.ipaRanges {
            attributed.addAttribute(ipaKey, value: item.ipa, range: item.range)
        }
        let utterance = AVSpeechUtterance(attributedString: attributed)
        utterance.voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}
