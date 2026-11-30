import Foundation
import Testing
@testable import FUMailKit

struct GeminiCloudAudioTests {
    private func encodePCM16(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            var le = s.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    @Test func trimsTrailingMultiPulseBurstAfterQuietValleyAndPadsSilence() {
        let sampleRate = 24_000
        let win = sampleRate / 100 // 240 samples = 10 ms
        // 700 ms speech (amplitude 10_000) + 100 ms quiet valley + 50 ms multi-pulse squelch (with 20 ms zero gap) + 20 ms silence.
        var pcm = [Int16](repeating: 10_000, count: 70 * win)
        pcm += [Int16](repeating: 0, count: 10 * win)
        pcm += [Int16](repeating: 32_000, count: 2 * win)
        pcm += [Int16](repeating: 0, count: 2 * win)
        pcm += [Int16](repeating: 32_000, count: 1 * win)
        pcm += [Int16](repeating: 0, count: 2 * win)

        let cleaned = GeminiCloudAudio.cleanTailArtifact(pcm16: encodePCM16(pcm), sampleRate: sampleRate)
        // Trimmed right after the 100 ms quiet valley (80 * win) + 40 ms zero pad (4 * win) = 84 * win.
        #expect(cleaned.count == 84 * win)
        // No full-scale squelch survives anywhere in the cleaned output.
        #expect(cleaned.allSatisfy { abs($0) < 0.5 })
        // Trailing 40 ms pad is exact zero silence.
        #expect(cleaned.suffix(4 * win).allSatisfy { $0 == 0 })
    }

    @Test func preservesNormalSpeechEndingWithoutValleyAndFadesOut() {
        let sampleRate = 24_000
        let win = sampleRate / 100
        let pcm = [Int16](repeating: 12_000, count: 80 * win)

        let cleaned = GeminiCloudAudio.cleanTailArtifact(pcm16: encodePCM16(pcm), sampleRate: sampleRate)
        #expect(cleaned.count == (80 + 4) * win)
        // Fade-out ends at zero before the 40 ms pad.
        #expect(cleaned[80 * win - 1] == 0)
        #expect(cleaned.suffix(4 * win).allSatisfy { $0 == 0 })
    }
}
