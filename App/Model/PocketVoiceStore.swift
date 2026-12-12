import Foundation
import FUMailKit

/// Manages the shared on-device Kyutai Pocket TTS (`en-AU`) CoreML voice bundle inside
/// `group.com.h3rdus.fuapp/Pocket/` so FU Memo and FU Mail share one downloaded copy on device.
enum PocketVoiceStore {
    /// The bundle version this build expects (v2.1.0: `stepContract` 2 and the `prefill` function). An installed
    /// bundle with a lower `manifest.json` version shows "Update available" in Settings; older bundles still play.
    /// Update it, `expectedBytes` and `approximateDownloadSize` with each new bundle.
    static let bundleVersion = "2.1.0"
    /// `?v=` keeps the CDN from serving an older zip after a new bundle is uploaded.
    static let bundleURL = URL(string: "https://tts.cooltym.net/pocket-ios.zip?v=\(bundleVersion)")!
    static let approximateDownloadSize = "~152 MB"
    static let expectedBytes: Int64 = 158_835_345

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

    /// The installed bundle's `manifest.json` version, e.g. "2.0.0".
    static var installedVersionNumber: String? {
        guard isInstalled,
              let url = pocketDirectory?.appendingPathComponent("manifest.json"),
              let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(ManifestInfo.self, from: data),
              let version = info.version, !version.isEmpty
        else { return nil }
        return version
    }

    static var installedManifestSummary: String? {
        installedVersionNumber.map { "v\($0)" }
    }

    /// Whether the installed bundle is older than `bundleVersion` (or has no version). False when FU Memo has
    /// already installed the new one in the shared folder, so it isn't downloaded twice.
    static var isUpdateAvailable: Bool {
        guard isInstalled else { return false }
        guard let installed = installedVersionNumber else { return true }
        return BundleVersion.compare(installed, bundleVersion) == .orderedAscending
    }

    static func ensureInstalled(progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        try await installer.install(force: false, progress: progress)
    }

    /// Re-downloads the bundle (also the update). Before the files are replaced, the loaded voice is released and any
    /// chunk still being spoken finishes; new Speaks wait for the swap to end.
    static func refresh(progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        do {
            let url = try await installer.install(
                force: true,
                beforeSwap: { await PocketEngineCache.shared.beginReplacement() },
                progress: progress
            )
            await PocketEngineCache.shared.endReplacement()
            return url
        } catch {
            await PocketEngineCache.shared.endReplacement()
            throw error
        }
    }
}
