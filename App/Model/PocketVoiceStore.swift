import Foundation

/// Manages the shared on-device Kyutai Pocket TTS (`en-AU`) CoreML voice bundle inside
/// `group.com.h3rdus.fuapp/Pocket/` so FU Memo and FU Mail share one downloaded copy on device.
enum PocketVoiceStore {
    static let bundleURL = URL(string: "https://tts.cooltym.net/pocket-ios.zip")!
    static let approximateDownloadSize = "~155 MB"
    static let expectedBytes: Int64 = 162_529_280

    private static let installer = AppGroupBundleInstaller(
        folderName: "Pocket",
        bundleURL: bundleURL,
        requiredItems: [
            "PocketFlowLMStep.mlmodelc",
            "PocketMimiDecoder.mlmodelc",
            "pocket_au_prompt_kv.bin",
            "pocket_bos_emb.bin",
            "pocket_tokenizer.json",
            "pocket_config.json",
        ],
        noun: "voice",
        expectedBytes: expectedBytes
    )

    static var pocketDirectory: URL? { installer.directory }
    static var isInstalled: Bool { installer.isInstalled }

    private struct ManifestInfo: Decodable {
        let version: String?
    }

    private struct PronunciationItem: Decodable {
        let word: String
        let phonetic: String?
    }

    static var customPhonetics: [(word: String, phonetic: String)] {
        guard let url = pocketDirectory?.appendingPathComponent("custom_pronunciations.json"),
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([PronunciationItem].self, from: data)
        else { return [] }
        return items.compactMap { item in
            let w = item.word.trimmingCharacters(in: .whitespacesAndNewlines)
            let p = (item.phonetic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (!w.isEmpty && !p.isEmpty) ? (w, p) : nil
        }
    }

    static var installedManifestSummary: String? {
        guard let url = pocketDirectory?.appendingPathComponent("manifest.json"),
              let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(ManifestInfo.self, from: data),
              let version = info.version, !version.isEmpty
        else { return nil }
        return "v\(version)"
    }

    static func ensureInstalled(progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        try await installer.install(force: false, progress: progress)
    }

    static func refresh(progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        try await installer.install(
            force: true,
            beforeSwap: { await PocketEngineCache.shared.release() },
            progress: progress
        )
    }
}
