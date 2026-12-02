import FUMailKit
import Foundation

/// Manages the shared on-device Kokoro CoreML voice bundle inside `group.com.h3rdus.fuapp/Kokoro/`
/// so FU Memo and FU Mail share one downloaded ~289 MB copy on device.
enum KokoroVoiceStore {
    static let appGroupID = AppGroupBundleInstaller.appGroupID
    static let bundleURL = URL(string: "https://tts.cooltym.net/kokoro-ios.zip")!

    private static let geminiKeyDefaultsKey = "gemini_tts_api_key"
    private static let cloudTtsDefaultsKey = "use_cloud_tts"

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    static var geminiApiKey: String {
        get { sharedDefaults.string(forKey: geminiKeyDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { sharedDefaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: geminiKeyDefaultsKey) }
    }

    static var useCloudTts: Bool {
        get {
            if sharedDefaults.object(forKey: cloudTtsDefaultsKey) == nil { return true }
            return sharedDefaults.bool(forKey: cloudTtsDefaultsKey)
        }
        set { sharedDefaults.set(newValue, forKey: cloudTtsDefaultsKey) }
    }

    private static let requiredItems = [
        "KokoroPuckEncoder.mlmodelc",
        "KokoroPuckDecoder.mlmodelc",
        "kokoro_vocab.json",
        "am_puck_style.bin",
        "en_us_lexicon.json",
    ]

    static var kokoroDirectory: URL? {
        let fm = FileManager.default
        if let groupRoot = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return groupRoot.appendingPathComponent("Kokoro", isDirectory: true)
        }
        // Fallback for unsigned simulator builds where the App Group container is unavailable.
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Kokoro", isDirectory: true)
    }

    static var isInstalled: Bool {
        guard let dir = kokoroDirectory else { return false }
        let fm = FileManager.default
        return requiredItems.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    private struct PronunciationItem: Decodable {
        let word: String
        let ipa: String
    }

    static var customPronunciations: [(word: String, ipa: String)] {
        guard let url = kokoroDirectory?.appendingPathComponent("custom_pronunciations.json"),
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([PronunciationItem].self, from: data)
        else { return [] }
        return items.compactMap { item in
            let w = item.word.trimmingCharacters(in: .whitespacesAndNewlines)
            let p = item.ipa.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!w.isEmpty && !p.isEmpty) ? (w, p) : nil
        }
    }

    /// Combines `custom_pronunciations.json` from the shared App Group with any fallback entries in `SpokenText.ipa`.
    static var mergedPronunciations: [(word: String, ipa: String)] {
        var merged = customPronunciations
        let seen = Set(merged.map { $0.word.lowercased() })
        for (word, ipa) in SpokenText.ipa where !seen.contains(word.lowercased()) {
            merged.append((word, ipa))
        }
        return merged
    }

    static func ensureInstalled() async throws -> URL {
        try await Coordinator.shared.ensureInstalled(force: false)
    }

    static func refresh() async throws -> URL {
        try await Coordinator.shared.ensureInstalled(force: true)
    }

    private actor Coordinator {
        static let shared = Coordinator()
        private var inFlight: Task<URL, Error>?

        func ensureInstalled(force: Bool) async throws -> URL {
            if !force, KokoroVoiceStore.isInstalled, let dir = KokoroVoiceStore.kokoroDirectory {
                return dir
            }
            if let existing = inFlight {
                return try await existing.value
            }
            let task = Task<URL, Error> {
                try await downloadAndInstall()
            }
            inFlight = task
            do {
                let url = try await task.value
                inFlight = nil
                return url
            } catch {
                inFlight = nil
                throw error
            }
        }

        private func downloadAndInstall() async throws -> URL {
            guard let targetDir = KokoroVoiceStore.kokoroDirectory else {
                throw NSError(domain: "KokoroVoiceStore", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Shared App Group container is unavailable."
                ])
            }

            let fm = FileManager.default
            let parentDir = targetDir.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            let (downloadedTempURL, response) = try await URLSession.shared.download(from: KokoroVoiceStore.bundleURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "KokoroVoiceStore", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "Voice download failed (HTTP \(http.statusCode))."
                ])
            }

            let stagingDir = parentDir.appendingPathComponent("Kokoro.staging-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? fm.removeItem(at: downloadedTempURL)
                try? fm.removeItem(at: stagingDir)
            }

            try ZipExtractor.extract(zipURL: downloadedTempURL, to: stagingDir)

            let missing = KokoroVoiceStore.requiredItems.filter {
                !fm.fileExists(atPath: stagingDir.appendingPathComponent($0).path)
            }
            if !missing.isEmpty {
                throw NSError(domain: "KokoroVoiceStore", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Downloaded voice archive is missing: \(missing.joined(separator: ", "))."
                ])
            }

            if fm.fileExists(atPath: targetDir.path) {
                try fm.removeItem(at: targetDir)
            }
            try fm.moveItem(at: stagingDir, to: targetDir)
            return targetDir
        }
    }
}
