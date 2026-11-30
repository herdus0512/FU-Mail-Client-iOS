import Foundation

/// Cleans trailing EOS burst/squelch artifacts from Gemini Cloud TTS raw L16 PCM output.
public enum GeminiCloudAudio {
    /// Scans the last 600 ms for an isolated trailing EOS burst (even with brief trailing silence or
    /// <= 30 ms internal zero-gaps), trims before it, applies a 35 ms linear fade-out, and appends
    /// 40 ms of zero-amplitude silence.
    public static func cleanTailArtifact(pcm16: Data, sampleRate: Int) -> [Float] {
        let sampleCount = pcm16.count / 2
        guard sampleCount > 0, sampleRate > 0 else { return [] }

        var samples = [Int16](repeating: 0, count: sampleCount)
        var globalPeak = 0
        pcm16.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let s = Int16(littleEndian: ptr[i])
                samples[i] = s
                let mag = abs(Int(s))
                if mag > globalPeak { globalPeak = mag }
            }
        }

        var endIndex = sampleCount
        let winSamples = max(1, sampleRate / 100) // 10 ms
        let scanSamples = min(sampleCount, (sampleRate * 600) / 1000)

        if sampleCount > sampleRate / 2 && scanSamples >= winSamples * 6 {
            let scanStart = sampleCount - scanSamples
            let winCount = scanSamples / winSamples
            var winMax = [Int](repeating: 0, count: winCount)
            for w in 0..<winCount {
                var peak = 0
                let base = scanStart + w * winSamples
                for j in 0..<winSamples {
                    let mag = abs(Int(samples[base + j]))
                    if mag > peak { peak = mag }
                }
                winMax[w] = peak
            }

            let quietThreshold = max(600, min(1500, globalPeak / 16))

            // 1. Skip any trailing silence windows at the very end.
            var idx = winCount - 1
            while idx >= 0 && winMax[idx] < quietThreshold {
                idx -= 1
            }
            let burstEnd = idx

            // 2. Walk backward across the trailing squelch, bridging <= 30 ms internal gaps, up to 300 ms.
            while idx >= 0 && (burstEnd - idx) <= 30 {
                if winMax[idx] >= quietThreshold {
                    idx -= 1
                } else {
                    var bridge = -1
                    for look in 1...3 {
                        let prev = idx - look
                        if prev >= 0 && winMax[prev] >= quietThreshold {
                            bridge = prev
                            break
                        }
                    }
                    if bridge >= 0 && (burstEnd - bridge) <= 30 {
                        idx = bridge - 1
                    } else {
                        break
                    }
                }
            }
            let burstLen = burstEnd - idx

            // 3. If that burst region is 1..30 windows and preceded by >= 20 ms quiet valley, trim it.
            if (1...30).contains(burstLen) && idx >= 1 && winMax[idx] < quietThreshold && winMax[idx - 1] < quietThreshold {
                endIndex = scanStart + (idx + 1) * winSamples
            }
        }

        // 4. Apply a smooth 35 ms linear fade-out and append 40 ms of silence.
        let fadeSamples = min(endIndex, (sampleRate * 35) / 1000)
        for i in 0..<fadeSamples {
            let pos = endIndex - fadeSamples + i
            let gain = Float(fadeSamples - 1 - i) / Float(fadeSamples)
            samples[pos] = Int16(clamping: Int(Float(samples[pos]) * gain))
        }

        let padSamples = (sampleRate * 40) / 1000
        var out = [Float](repeating: 0, count: endIndex + padSamples)
        for i in 0..<endIndex {
            out[i] = Float(samples[i]) / 32_768.0
        }
        return out
    }
}
