import Foundation
import Observation

/// Drives Settings' offline-model rows: download (with progress), prepare, refresh and delete. Shared, so a download
/// keeps going and shows its progress again when Settings is closed and reopened.
@MainActor
@Observable
final class GemmaModelController {
    static let shared = GemmaModelController()

    enum Phase: Equatable {
        case idle
        case downloading(Double)
        case preparing
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var isInstalled = GemmaModelStore.isInstalled
    private(set) var detail = ""

    var isBusy: Bool {
        switch phase {
        case .downloading, .preparing: return true
        case .idle, .failed: return false
        }
    }

    private init() {
        refreshDetail()
    }

    /// Re-reads what's installed (FU Memo may have changed the shared folder).
    func refresh() {
        guard !isBusy else { return }
        isInstalled = GemmaModelStore.isInstalled
        refreshDetail()
    }

    /// Downloads (or with `force`, re-downloads) the bundle, then prepares it for the Neural Engine.
    func download(force: Bool) {
        guard !isBusy else { return }
        phase = .downloading(0)
        Task {
            do {
                try await GemmaModelStore.install(force: force) { fraction in
                    Task { @MainActor in
                        let controller = GemmaModelController.shared
                        if case .downloading = controller.phase {
                            controller.phase = .downloading(fraction)
                        }
                    }
                }
                isInstalled = true
                refreshDetail()
                try await prepare()
            } catch {
                phase = .failed("Download failed: \(error.localizedDescription)")
                isInstalled = GemmaModelStore.isInstalled
                refreshDetail()
            }
        }
    }

    /// Loads both functions once (the ~40 s Neural Engine compile) and measures the compute plan.
    func prepareNow() {
        guard !isBusy, isInstalled else { return }
        Task {
            do {
                try await prepare()
            } catch {
                phase = .failed("Preparing failed: \(error.localizedDescription)")
            }
        }
    }

    func delete() {
        guard !isBusy else { return }
        Task {
            do {
                try await GemmaModelStore.remove()
                phase = .idle
            } catch {
                phase = .failed("Delete failed: \(error.localizedDescription)")
            }
            isInstalled = GemmaModelStore.isInstalled
            refreshDetail()
        }
    }

    private func prepare() async throws {
        phase = .preparing
        do {
            _ = try await GemmaSummaryEngine.shared.prepare()
            phase = .idle
            refreshDetail()
        } catch {
            refreshDetail()
            throw error
        }
    }

    private func refreshDetail() {
        guard isInstalled else {
            detail = "Not downloaded"
            return
        }
        let version = GemmaModelStore.installedVersion.map { "\($0) • " } ?? ""
        if GemmaModelStore.isPrepared, let plan = GemmaModelStore.preparedComputePlan {
            detail = version + plan
        } else if GemmaModelStore.isPrepared {
            detail = version + "Ready"
        } else {
            detail = version + "Prepares on first use (~40 s)"
        }
    }
}
