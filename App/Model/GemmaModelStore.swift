import Foundation

/// The offline LFM2.5 1.2B summary model: `lfm25-1.2b-ios.zip` (`v2.0.0`, built by FU-LLM-iOS) installed into
/// `group.com.h3rdus.fuapp/LLM/`, shared with FU Memo. Unlike the voice it's only downloaded when the user taps
/// Download in Settings. The bundle contract (functions, inputs, `manifest.json`) is in FU-LLM-iOS's README.
enum GemmaModelStore {
    static let bundleURL = URL(string: "https://tts.cooltym.net/lfm25-1.2b-ios.zip")!
    /// The size of `lfm25-1.2b-ios.zip`, for progress when the server sends no Content-Length. Update it with the bundle.
    static let expectedDownloadBytes: Int64 = 607_128_060
    static let approximateDownloadSize = "~610 MB"

    private static let useLocalLLMDefaultsKey = "use_local_llm"
    private static let preparedFingerprintKey = "gemma_prepared_fingerprint"
    private static let preparedComputePlanKey = "gemma_compute_plan"

    static let installer = AppGroupBundleInstaller(
        folderName: "LLM",
        bundleURL: bundleURL,
        requiredItems: ["LFM25_1_2B.mlmodelc", "tokenizer.json", "tokenizer_config.json", "LICENSE", "manifest.json"],
        noun: "offline model",
        expectedBytes: expectedDownloadBytes
    )

    static var directory: URL? { installer.directory }
    static var isInstalled: Bool { installer.isInstalled }

    /// Settings → "Offline LFM2.5 summary". Per app (`UserDefaults.standard`), on by default, while the model
    /// files remain shared with FU Memo in `group.com.h3rdus.fuapp/LLM/`.
    static var useLocalLLM: Bool {
        get {
            if UserDefaults.standard.object(forKey: useLocalLLMDefaultsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: useLocalLLMDefaultsKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: useLocalLLMDefaultsKey) }
    }

    struct Manifest: Decodable, Sendable {
        let version: String?
        let model: String
        let contextLength: Int
        let prefillChunk: Int
        let vocabSize: Int?
        let lmHeadChunks: Int
        let bosTokenId: Int32
        let stopTokenIds: [Int32]
        let chatFormat: String?
        let computePlan: String?
    }

    static func loadManifest() throws -> Manifest {
        guard let url = directory?.appendingPathComponent("manifest.json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
    }

    static var installedVersion: String? {
        guard isInstalled, let version = try? loadManifest().version, !version.isEmpty else { return nil }
        return "v\(version)"
    }

    // MARK: - Prepared (the Neural Engine compile, cached by iOS)

    /// Changes with the bundle, the app build and iOS, after which iOS may compile the model again (~40 s).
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

    /// Downloads and installs the bundle (`force` re-downloads it). The loaded model is released before the swap.
    static func install(force: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await installer.install(
            force: force,
            beforeSwap: {
                await GemmaSummaryEngine.shared.release()
                clearPrepared()
            },
            progress: progress
        )
    }

    static func remove() async throws {
        await GemmaSummaryEngine.shared.release()
        clearPrepared()
        try await installer.remove()
    }
}
