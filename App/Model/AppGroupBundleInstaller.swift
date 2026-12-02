import Foundation
import FUMailKit

/// Downloads a zipped model bundle and installs it into a folder of the shared App Group `group.com.h3rdus.fuapp`
/// (shared with FU Memo): checks the size, unzips into a staging folder next to the target, checks the expected
/// files and swaps it into place. One download runs at a time per bundle; later callers wait for it.
actor AppGroupBundleInstaller {
    static let appGroupID = "group.com.h3rdus.fuapp"

    let folderName: String
    let bundleURL: URL
    let requiredItems: [String]
    /// "voice" / "offline model", for error messages.
    let noun: String
    /// The bundle's size, for progress when the server doesn't send a Content-Length.
    let expectedBytes: Int64?

    private var inFlight: Task<URL, Error>?

    init(folderName: String, bundleURL: URL, requiredItems: [String], noun: String, expectedBytes: Int64? = nil) {
        self.folderName = folderName
        self.bundleURL = bundleURL
        self.requiredItems = requiredItems
        self.noun = noun
        self.expectedBytes = expectedBytes
    }

    /// `<App Group>/<folderName>/`, or Application Support for unsigned simulator builds without the App Group.
    nonisolated var directory: URL? {
        let fm = FileManager.default
        if let groupRoot = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) {
            return groupRoot.appendingPathComponent(folderName, isDirectory: true)
        }
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(folderName, isDirectory: true)
    }

    nonisolated var isInstalled: Bool {
        guard let dir = directory else { return false }
        let fm = FileManager.default
        return requiredItems.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// Installs the bundle unless it's already there (`force` re-downloads it, bypassing caches). `progress` gets the
    /// download's fraction (0…1) when this call starts the download.
    func install(
        force: Bool,
        beforeSwap: (@Sendable () async -> Void)? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        if !force, isInstalled, let dir = directory {
            return dir
        }
        if let existing = inFlight {
            return try await existing.value
        }
        let task = Task<URL, Error> {
            try await self.downloadAndInstall(cacheBust: force, beforeSwap: beforeSwap, progress: progress)
        }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }

    /// Deletes the installed bundle.
    func remove() throws {
        guard let dir = directory, FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    private func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "AppGroupBundleInstaller.\(folderName)", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func downloadAndInstall(
        cacheBust: Bool,
        beforeSwap: (@Sendable () async -> Void)?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard let targetDir = directory else {
            throw failure(1, "Shared App Group container is unavailable.")
        }

        let fm = FileManager.default
        let parentDir = targetDir.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let downloadURL: URL
        if cacheBust, var components = URLComponents(url: bundleURL, resolvingAgainstBaseURL: false) {
            var items = components.queryItems ?? []
            items.append(URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970))))
            components.queryItems = items
            downloadURL = components.url ?? bundleURL
        } else {
            downloadURL = bundleURL
        }

        var request = URLRequest(url: downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        request.setValue("application/zip", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let delegate = progress.map { DownloadProgressDelegate(expectedBytes: expectedBytes, onProgress: $0) }
        let (downloadedTempURL, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        defer { try? fm.removeItem(at: downloadedTempURL) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw failure(http.statusCode, "The \(noun) download failed (HTTP \(http.statusCode)).")
        }

        let fileSize = (try? fm.attributesOfItem(atPath: downloadedTempURL.path)[.size] as? Int64) ?? 0
        let expectedSize = response.expectedContentLength
        if expectedSize > 0, fileSize != expectedSize {
            throw failure(3, "The downloaded \(noun) archive is incomplete (\(fileSize) of \(expectedSize) bytes).")
        }
        if fileSize < 22 {
            throw failure(3, "The downloaded \(noun) archive is empty (\(fileSize) bytes).")
        }

        let stagingDir = parentDir.appendingPathComponent("\(folderName).staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingDir) }

        try ZipExtractor.extract(zipURL: downloadedTempURL, to: stagingDir)
        try? fm.removeItem(at: downloadedTempURL)  // frees the zip's space before the swap

        // Check the layout before swapping it into place.
        let missing = requiredItems.filter { !fm.fileExists(atPath: stagingDir.appendingPathComponent($0).path) }
        if !missing.isEmpty {
            throw failure(2, "The downloaded \(noun) archive is missing: \(missing.joined(separator: ", ")).")
        }

        await beforeSwap?()
        if fm.fileExists(atPath: targetDir.path) {
            try fm.removeItem(at: targetDir)
        }
        try fm.moveItem(at: stagingDir, to: targetDir)
        return targetDir
    }
}

/// Reports a download's progress from the task's received byte count.
private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let expectedBytes: Int64?
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(expectedBytes: Int64?, onProgress: @escaping @Sendable (Double) -> Void) {
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
    }

    private let lock = NSLock()
    private var lastPercent = -1

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.observe(\.countOfBytesReceived, options: [.new]) { [weak self] task, _ in
            self?.report(received: task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive)
        }
        lock.withLock { self.observation = observation }
    }

    private func report(received: Int64, expected: Int64) {
        let total = expected > 0 ? expected : (expectedBytes ?? 0)
        guard total > 0 else { return }
        let fraction = min(1, Double(received) / Double(total))
        let percent = Int(fraction * 100)
        let changed = lock.withLock {
            guard percent != lastPercent else { return false }
            lastPercent = percent
            return true
        }
        if changed { onProgress(fraction) }
    }

    deinit { observation?.invalidate() }
}
