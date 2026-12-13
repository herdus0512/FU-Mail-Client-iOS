import AVFoundation
import FoundationModels
import FUMailKit
import Observation
import UIKit

/// A sentence or two about a quick look, written on this iPhone or iPad (nothing is sent anywhere) by the first of
/// these that works, as FU Memo's `MemoSummarizer` after its cloud step:
/// 1. the offline LFM model (`GemmaSummaryEngine`: LFM3 1.7B, or LFM2.5 1.2B until updated), when it's downloaded
///    and "Offline summary" is on;
/// 2. Apple Intelligence's model on the device (as the Android app falls back to Gemini Nano).
/// Fails with words to show when neither can.
enum OnDeviceSummary {
    struct SummaryResult: Sendable {
        let text: String
        let sourceLabel: String
    }

    struct Problem: Error { var message: String }

    /// FU Mail's lists are short; this only guards Apple Intelligence's context (Gemma cuts its own to fit).
    private static let maxContentCharacters = 12_000

    /// - Parameters:
    ///   - allowsSlowOfflineModel: false (for Siri) skips Gemma when its slow first load (LFM3 about 2 minutes) is likely.
    ///   - onStatus: progress words to show while it works ("Preparing offline model…"), or nil to clear them.
    static func summarize(
        _ kind: QuickLook,
        answer: QuickLook.Answer,
        allowsSlowOfflineModel: Bool = true,
        onStatus: (@MainActor @Sendable (String?) -> Void)? = nil
    ) async -> Result<SummaryResult, Problem> {
        let device = await MainActor.run { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
        let countHeader = QuickLook.siriSummary(answer)
        if QuickLook.isEmpty(answer) {
            return .success(SummaryResult(text: countHeader, sourceLabel: ""))
        }
        func withHeader(_ text: String) -> String { countHeader.isEmpty ? text : "\(countHeader) \(text)" }

        let fullContent = kind.summaryContent(for: answer)
        let content = fullContent.count > maxContentCharacters
            ? String(fullContent.prefix(maxContentCharacters))
            : fullContent
        let instruction = kind.summaryInstruction

        var gemmaFailure: String?
        if GemmaModelStore.useLocalLLM, GemmaModelStore.isInstalled,
           allowsSlowOfflineModel || GemmaModelStore.isPrepared {
            do {
                let text = try await GemmaSummaryEngine.shared.summarize(content: content, instruction: instruction) {
                    await onStatus?("Preparing offline model…")
                }
                await onStatus?(nil)
                if !text.isEmpty {
                    return .success(SummaryResult(text: withHeader(text), sourceLabel: "Summary by \(GemmaModelStore.modelLabel), on this \(device)"))
                }
                gemmaFailure = "it gave no answer"
            } catch {
                await onStatus?(nil)
                gemmaFailure = error.localizedDescription
            }
        }

        // Says why the offline model didn't write it, or that it can be downloaded, after a reason Apple Intelligence can't.
        func unavailable(_ reason: String) -> Result<SummaryResult, Problem> {
            if let gemmaFailure {
                return .failure(Problem(message: "\(reason) Offline \(GemmaModelStore.modelLabel) couldn't either: \(gemmaFailure)."))
            }
            if !GemmaModelStore.isInstalled, GemmaModelStore.useLocalLLM {
                return .failure(Problem(message: "\(reason) Download the offline model in Settings → Offline Summary to summarise offline."))
            }
            return .failure(Problem(message: reason))
        }

        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(.deviceNotEligible):
            return unavailable("This \(device) can't write summaries on the device (no Apple Intelligence).")
        case .unavailable(.appleIntelligenceNotEnabled):
            return unavailable("Apple Intelligence is off (Settings → Apple Intelligence & Siri).")
        case .unavailable(.modelNotReady):
            return unavailable("Apple Intelligence isn't ready on this \(device) yet. Try again in a minute.")
        case .unavailable:
            return unavailable("Apple Intelligence can't write a summary right now.")
        }

        let gemmaNote = gemmaFailure.map { " (offline \(GemmaModelStore.modelLabel): \($0))" } ?? ""
        let label = "Summary by Apple Intelligence, on this \(device)\(gemmaNote)"
        do {
            let text = try await LanguageModelSession().respond(to: kind.summaryPrompt(content)).content
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                return .failure(Problem(message: "Apple Intelligence couldn't write a summary: it gave no answer."))
            }
            return .success(SummaryResult(text: withHeader(text), sourceLabel: label))
        } catch {
            return .failure(Problem(message: "Apple Intelligence couldn't write a summary: \(error.localizedDescription)"))
        }
    }
}

/// Reads text aloud using Gemini Cloud TTS (`en-AU`, `Puck`) when online, falling back to
/// offline Kyutai Pocket TTS (`en-AU`) in `group.com.h3rdus.fuapp/Pocket/` and then `AVSpeechSynthesizer`.
@MainActor
@Observable
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var isSpeaking = false
    private(set) var isSynthesizing = false
    private(set) var statusNote: String?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var pcmStream: PCMStream?
    @ObservationIgnored private var synthTask: Task<Void, Never>?
    @ObservationIgnored private var cachedKokoroEngine: KokoroSpeechEngine?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// `offlineOnly` skips Gemini Cloud TTS (Settings → Test Offline Voice).
    func speak(_ text: String, offlineOnly: Bool = false) {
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
                if !offlineOnly, KokoroVoiceStore.useCloudTts, !apiKey.isEmpty {
                    do {
                        let cloud = try await GeminiCloudTts.synthesize(
                            text: trimmed,
                            apiKey: apiKey
                        )
                        if Task.isCancelled { return }
                        self.isSynthesizing = false
                        try self.playPCMChunks([cloud.samples], sampleRate: Double(cloud.sampleRate))
                        return
                    } catch {
                        if Task.isCancelled { return }
                        // Fall through to offline Pocket TTS on offline/timeout/HTTP error.
                    }
                }

                do {
                    if !PocketSpeechEngine.isAvailable {
                        self.statusNote = "Downloading Pocket TTS voice (\(PocketVoiceStore.approximateDownloadSize))…"
                        _ = try await PocketVoiceStore.ensureInstalled()
                        if Task.isCancelled { return }
                        self.statusNote = nil
                    }
                    let cache = PocketEngineCache.shared
                    let wasLoaded = await cache.isLoaded
                    if !wasLoaded { self.statusNote = "Loading offline voice…" }
                    let engine = try await cache.acquire()
                    self.statusNote = nil
                    do {
                        try await self.streamPocket(engine, text: trimmed, wasLoaded: wasLoaded)
                        await cache.done()
                    } catch {
                        await cache.done()
                        throw error
                    }
                    return
                } catch {
                    if Task.isCancelled { return }
                    guard KokoroSpeechEngine.isAvailable else { throw error }
                }

                let kokoro = try await self.loadOrReuseKokoro()
                let chunks = try await Task.detached(priority: .userInitiated) {
                    try kokoro.synthesizeChunks(for: trimmed)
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
                    self.statusNote = "Offline voice unavailable (\(error.localizedDescription)); using system voice."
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
        pcmStream = nil
        synthesizer.stopSpeaking(at: .immediate)
        isSynthesizing = false
        isSpeaking = false
    }

    /// Speaks Pocket TTS chunk by chunk: each chunk is scheduled as soon as it's synthesized while the next one is made,
    /// so audio starts after the first chunk instead of the whole text. If a later chunk fails, what was already
    /// scheduled still plays (no fallback that would start over). Records `PocketSpeechStats` for Settings.
    private func streamPocket(_ engine: PocketSpeechEngine, text: String, wasLoaded: Bool) async throws {
        let sampleRate = Double(engine.config.sampleRate)
        var stats = PocketSpeechStats(
            bundleVersion: engine.bundleVersion,
            stepContract: engine.stepContract,
            flowLoadSeconds: wasLoaded ? nil : engine.flowLoadSeconds,
            mimiLoadSeconds: wasLoaded ? nil : engine.mimiLoadSeconds,
            prefillUnavailable: engine.prefillUnavailable
        )
        let start = ContinuousClock.now
        var stream: PCMStream?
        func play(_ pcm: [Float]) throws {
            guard !pcm.isEmpty else { return }
            if stream == nil {
                stream = try startStream(sampleRate: sampleRate)
                isSynthesizing = false
                let first = PocketSpeechEngine.seconds(start.duration(to: .now))
                stats.firstAudioSeconds = first
                PocketSpeechEngine.log.notice(
                    "first audio \(first, format: .fixed(precision: 2), privacy: .public) s after loading"
                )
            }
            stream?.schedule(pcm)
        }
        do {
            for chunk in engine.textChunks(for: text) {
                if Task.isCancelled { return }
                // Until audio has started, decode the chunk's first frames early and play them at once.
                for try await event in Self.pocketEvents(engine, chunk: chunk, early: stream == nil) {
                    if Task.isCancelled { return }
                    switch event {
                    case .early(let pcm):
                        try play(pcm)
                    case .done(let pcm, let chunkStats):
                        PocketSpeechEngine.log.notice(
                            "\(PocketSpeechStats.line(for: chunkStats, index: stats.chunks.count), privacy: .public)"
                        )
                        stats.chunks.append(chunkStats)
                        try play(pcm)
                    }
                }
            }
        } catch {
            guard stream != nil else { throw error }
            PocketSpeechEngine.log.error("chunk failed after audio started: \(error.localizedDescription, privacy: .public)")
        }
        stats.record()
        PocketSpeechEngine.log.notice("\(stats.report, privacy: .public)")
        isSynthesizing = false
        if let stream {
            stream.finish()
        } else {
            isSpeaking = false
        }
    }

    private enum PocketEvent: Sendable {
        /// The first chunk's early-decoded frames, to play at once.
        case early([Float])
        /// The chunk (or, after `early`, the rest of it) and its timings.
        case done([Float], PocketSpeechEngine.ChunkStats)
    }

    /// One chunk synthesized off the main actor, its audio delivered in order. Cancelling the consumer stops it.
    private nonisolated static func pocketEvents(
        _ engine: PocketSpeechEngine,
        chunk: String,
        early: Bool
    ) -> AsyncThrowingStream<PocketEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let result = try engine.synthesizeChunk(
                        text: chunk,
                        early: early ? { continuation.yield(.early($0)) } : nil
                    )
                    continuation.yield(.done(result.pcm, result.stats))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Starts an audio engine for buffers scheduled as they arrive; `isSpeaking` turns off after the last one plays.
    private func startStream(sampleRate: Double) throws -> PCMStream? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
        audioEngine = engine
        playerNode = node
        node.play()
        let stream = PCMStream(node: node, format: format) { [weak self, weak node] in
            // Only if this stream is still the current one (not stopped or replaced by a new Speak).
            guard let self, let node, self.playerNode === node else { return }
            self.isSpeaking = false
            self.pcmStream = nil
        }
        pcmStream = stream
        return stream
    }

    private func loadOrReuseKokoro() async throws -> KokoroSpeechEngine {
        if let cachedKokoroEngine { return cachedKokoroEngine }
        let loaded = try await Task.detached(priority: .userInitiated) {
            try KokoroSpeechEngine.load()
        }.value
        cachedKokoroEngine = loaded
        return loaded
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

/// Buffers scheduled on one player node as they're synthesized; calls `onEnd` once `finish()` was called and every
/// scheduled buffer has played.
@MainActor
private final class PCMStream {
    private let node: AVAudioPlayerNode
    private let format: AVAudioFormat
    private let onEnd: @MainActor () -> Void
    private var pending = 0
    private var finished = false

    init(node: AVAudioPlayerNode, format: AVAudioFormat, onEnd: @escaping @MainActor () -> Void) {
        self.node = node
        self.format = format
        self.onEnd = onEnd
    }

    func schedule(_ samples: [Float]) {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    channel.update(from: base, count: samples.count)
                }
            }
        }
        pending += 1
        node.scheduleBuffer(buffer) { [weak self] in
            Task { @MainActor [weak self] in self?.played() }
        }
    }

    func finish() {
        finished = true
        if pending == 0 { onEnd() }
    }

    private func played() {
        pending -= 1
        if finished, pending == 0 { onEnd() }
    }
}
