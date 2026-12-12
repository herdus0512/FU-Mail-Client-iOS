import Foundation
import UIKit

/// The app's one loaded Pocket TTS voice, on the same lifecycle as `GemmaSummaryEngine`:
/// - not loaded at launch; loaded only when Speak falls back to Pocket TTS,
/// - shared across Quick Look and the rest of the app,
/// - released 60 s after the last use, on memory warnings, when the app goes to the background,
/// - released, and kept from loading, while its files are replaced (`beginReplacement()` / `endReplacement()`),
///   and dropped when FU Memo has installed another version in the shared folder.
actor PocketEngineCache {
    static let shared = PocketEngineCache()

    private static let idleRelease: Duration = .seconds(60)

    private var engine: PocketSpeechEngine?
    private var loading: Task<PocketSpeechEngine, Error>?
    private var releaseTask: Task<Void, Never>?
    private var activeUses = 0
    private var isReplacing = false

    var isLoaded: Bool { engine != nil }

    func acquire() async throws -> PocketSpeechEngine {
        releaseTask?.cancel()
        if isReplacing {
            throw NSError(domain: "PocketEngineCache", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The offline voice is being updated."
            ])
        }
        if let engine, activeUses == 0, engine.bundleVersion != PocketVoiceStore.installedVersionNumber {
            self.engine = nil
        }
        activeUses += 1
        do {
            return try await loadIfNeeded()
        } catch {
            done()
            throw error
        }
    }

    func done() {
        activeUses = max(0, activeUses - 1)
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleRelease)
            guard !Task.isCancelled else { return }
            await self?.releaseIfIdle()
        }
    }

    func release() {
        releaseTask?.cancel()
        releaseTask = nil
        engine = nil
    }

    /// Before the voice's files are replaced: releases it, waits for running Speaks to finish and keeps new ones from
    /// loading it until `endReplacement()`.
    func beginReplacement() async {
        isReplacing = true
        release()
        while activeUses > 0 {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    func endReplacement() {
        isReplacing = false
    }

    @MainActor
    static func installLifecycleObservers() {
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didReceiveMemoryWarningNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { await PocketEngineCache.shared.release() }
            }
        }
    }

    private func loadIfNeeded() async throws -> PocketSpeechEngine {
        if let engine { return engine }
        if let loading { return try await loading.value }
        let task = Task.detached(priority: .userInitiated) {
            try PocketSpeechEngine.load()
        }
        loading = task
        do {
            let loaded = try await task.value
            loading = nil
            if isReplacing {
                throw NSError(domain: "PocketEngineCache", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "The offline voice is being updated."
                ])
            }
            engine = loaded
            return loaded
        } catch {
            loading = nil
            throw error
        }
    }

    private func releaseIfIdle() {
        guard activeUses == 0 else { return }
        engine = nil
        releaseTask = nil
    }
}
