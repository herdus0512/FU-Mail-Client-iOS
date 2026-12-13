import Foundation
import FUMailKit
import Network

/// The offline LFM3 1.7B summary model: `lfm3-1.7b-ios.zip` (`v3.0.0`, built by FU-LLM-iOS) installed into
/// `group.com.h3rdus.fuapp/LLM/`, shared with FU Memo. Unlike the voice it's only downloaded when the user taps
/// Download (or Update) in Settings. The bundle contract (functions, inputs, `manifest.json`) is in FU-LLM-iOS's README.
/// An installed LFM2.5 1.2B bundle (v2.x) still works and shows "Update available": the model file is the one
/// `manifest.json` names.
enum GemmaModelStore {
    /// The bundle version this build expects. An installed bundle with a lower `manifest.json` version shows
    /// "Update available" in Settings. Update it, `expectedDownloadBytes` and the doc comment with each new bundle.
    static let bundleVersion = "3.0.0"
    /// `?v=` keeps the CDN from serving an older zip after a new bundle is uploaded.
    static let bundleURL = URL(string: "https://tts.cooltym.net/lfm3-1.7b-ios.zip?v=\(bundleVersion)")!
    /// The size of `lfm3-1.7b-ios.zip` v3.0.0, for progress when the server sends no Content-Length.
    static let expectedDownloadBytes: Int64 = 1_475_128_921
    static let approximateDownloadSize = "~1.4 GB"

    private static let useLocalLLMDefaultsKey = "use_local_llm"
    private static let preparedFingerprintKey = "gemma_prepared_fingerprint"
    private static let preparedComputePlanKey = "gemma_compute_plan"

    /// The model file isn't listed: it's the one `manifest.json` names (`LFM3_1_7B.mlmodelc`, or
    /// `LFM25_1_2B.mlmodelc` in an LFM2.5 bundle), checked by `isInstalled`.
    static let installer = AppGroupBundleInstaller(
        folderName: "LLM",
        bundleURL: bundleURL,
        requiredItems: ["tokenizer.json", "tokenizer_config.json", "LICENSE", "manifest.json"],
        noun: "offline model",
        expectedBytes: expectedDownloadBytes
    )

    static var directory: URL? { installer.directory }
    static var isInstalled: Bool {
        guard installer.isInstalled, let dir = directory, let manifest = try? loadManifest() else { return false }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(manifest.model).path)
    }

    /// Whether the installed bundle is LFM3 (`manifest.json` name "lfm3-…"), not LFM2.5.
    static var isLFM3Installed: Bool {
        guard isInstalled, let name = try? loadManifest().name else { return false }
        return name.lowercased().hasPrefix("lfm3")
    }

    /// The installed model's name for labels, e.g. "LFM3 1.7B"; this build's model when none is installed.
    static var modelLabel: String {
        isInstalled && !isLFM3Installed ? "LFM2.5 1.2B" : "LFM3 1.7B"
    }

    /// About how much space the installed model takes (for the Delete confirmation).
    static var installedSizeText: String {
        isLFM3Installed ? "1.6 GB" : "930 MB"
    }

    /// Settings → "Offline summary". Per app (`UserDefaults.standard`), on by default, while the model
    /// files remain shared with FU Memo in `group.com.h3rdus.fuapp/LLM/`.
    static var useLocalLLM: Bool {
        get {
            if UserDefaults.standard.object(forKey: useLocalLLMDefaultsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: useLocalLLMDefaultsKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: useLocalLLMDefaultsKey) }
    }

    struct Manifest: Decodable, Sendable {
        let name: String?
        let version: String?
        let model: String
        let contextLength: Int
        let prefillChunk: Int
        let vocabSize: Int?
        let lmHeadChunks: Int
        let bosTokenId: Int32
        let stopTokenIds: [Int32]
        let chatFormat: String?
        /// Text after the assistant header (LFM3: `<think></think>`, which turns its thinking off).
        let promptSuffix: String?
        let computePlan: String?
    }

    static func loadManifest() throws -> Manifest {
        guard let url = directory?.appendingPathComponent("manifest.json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
    }

    /// The installed bundle's `manifest.json` version, e.g. "2.1.0".
    static var installedVersionNumber: String? {
        guard isInstalled, let version = try? loadManifest().version, !version.isEmpty else { return nil }
        return version
    }

    static var installedVersion: String? {
        installedVersionNumber.map { "v\($0)" }
    }

    /// Whether the installed bundle is older than `bundleVersion` (or has no version). False when FU Memo has
    /// already installed the new one in the shared folder, so it isn't downloaded twice.
    static var isUpdateAvailable: Bool {
        guard isInstalled else { return false }
        guard let installed = installedVersionNumber else { return true }
        return BundleVersion.compare(installed, bundleVersion) == .orderedAscending
    }

    /// Whether the current network is cellular or otherwise metered (a Personal Hotspot, Low Data Mode), so the
    /// ~922 MB download should be confirmed first.
    static func isOnExpensiveNetwork() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "com.h3rdus.fumail.llm.netcheck")
            nonisolated(unsafe) var resumed = false
            monitor.pathUpdateHandler = { path in
                guard !resumed else { return }
                resumed = true
                monitor.cancel()
                continuation.resume(returning: path.isExpensive || path.isConstrained)
            }
            monitor.start(queue: queue)
        }
    }

    // MARK: - Prepared (the Neural Engine compile, cached by iOS)

    /// Changes with the bundle, the app build and iOS, after which iOS may compile the model again (LFM3: about
    /// 2 minutes).
    private static var fingerprint: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(installedVersion ?? "?")|\(build)|\(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    /// Whether this app has loaded the installed model since the last bundle, app or iOS update, so loading it
    /// should be quick. Kept in this app's own defaults: each app has its own compiled cache.
    static var isPrepared: Bool {
        isInstalled && UserDefaults.standard.string(forKey: preparedFingerprintKey) == fingerprint
    }

    /// The compute plan measured on this device when it was last prepared from Settings.
    static var preparedComputePlan: String? {
        UserDefaults.standard.string(forKey: preparedComputePlanKey)
    }

    static func markPrepared(computePlan: String? = nil) {
        UserDefaults.standard.set(fingerprint, forKey: preparedFingerprintKey)
        if let computePlan {
            UserDefaults.standard.set(computePlan, forKey: preparedComputePlanKey)
        }
    }

    static func clearPrepared() {
        UserDefaults.standard.removeObject(forKey: preparedFingerprintKey)
        UserDefaults.standard.removeObject(forKey: preparedComputePlanKey)
    }

    // MARK: - Install / remove

    /// Downloads and installs the bundle (`force` re-downloads it). Before the files are replaced, the loaded model
    /// is released and any summary still running finishes; new summaries wait for the swap to end.
    static func install(force: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        do {
            _ = try await installer.install(
                force: force || !isInstalled,
                beforeSwap: {
                    await GemmaSummaryEngine.shared.beginReplacement()
                    clearPrepared()
                },
                progress: progress
            )
        } catch {
            await GemmaSummaryEngine.shared.endReplacement()
            throw error
        }
        await GemmaSummaryEngine.shared.endReplacement()
    }

    static func remove() async throws {
        await GemmaSummaryEngine.shared.release()
        clearPrepared()
        try await installer.remove()
    }
}
