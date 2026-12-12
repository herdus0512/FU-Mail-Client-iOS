import Compression
import Foundation

/// Minimal pure-Swift ZIP extractor (stored + deflate via Apple's `Compression` framework)
/// for unpacking the precompiled CoreML bundles (Kokoro voice, Gemma model) downloaded at runtime.
public enum ZipExtractor {
    public enum ZipError: Error, LocalizedError {
        case invalidArchive(String)
        case unsupportedCompression(UInt16)
        case decompressionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidArchive(let reason):
                return "The downloaded archive is not a valid ZIP file (\(reason))."
            case .unsupportedCompression(let method):
                return "Unsupported ZIP compression method: \(method)."
            case .decompressionFailed(let entry):
                return "Failed to decompress \(entry)."
            }
        }
    }

    public static func extract(zipURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: zipURL, options: [.mappedIfSafe])
        let eocdOffset = try findEndOfCentralDirectory(in: data)

        let totalEntries = Int(readUInt16(data, at: eocdOffset + 10))
        let centralDirOffset = Int(readUInt32(data, at: eocdOffset + 16))
        guard centralDirOffset >= 0, centralDirOffset < data.count else {
            throw ZipError.invalidArchive("bad CD offset \(centralDirOffset) / \(data.count)")
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        var destCanonical = normalizePath(destinationDir.resolvingSymlinksInPath().standardizedFileURL.path)
        while destCanonical.count > 1, destCanonical.hasSuffix("/") {
            destCanonical.removeLast()
        }

        var cursor = centralDirOffset
        for idx in 0..<totalEntries {
            guard cursor + 46 <= data.count, readUInt32(data, at: cursor) == 0x0201_4b50 else {
                throw ZipError.invalidArchive("bad CD header at entry \(idx)/\(totalEntries)")
            }

            let method = readUInt16(data, at: cursor + 10)
            let compressedSize = Int(readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(readUInt32(data, at: cursor + 24))
            let nameLen = Int(readUInt16(data, at: cursor + 28))
            let extraLen = Int(readUInt16(data, at: cursor + 30))
            let commentLen = Int(readUInt16(data, at: cursor + 32))
            let localHeaderOffset = Int(readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLen <= data.count else {
                throw ZipError.invalidArchive("bad CD name length at entry \(idx)")
            }
            let name = String(data: data.subdata(in: nameStart..<(nameStart + nameLen)), encoding: .utf8) ?? ""
            cursor = nameStart + nameLen + extraLen + commentLen

            // Skip macOS AppleDouble / resource-fork metadata and empty names
            if name.isEmpty || name.hasPrefix("__MACOSX/") || name.split(separator: "/").contains(where: { $0.hasPrefix("._") }) {
                continue
            }

            let pathComponents = name.split(separator: "/")
            guard !name.hasPrefix("/"), !name.contains("\\"), !pathComponents.contains("..") else {
                throw ZipError.invalidArchive("unsafe path \(name)")
            }

            let targetURL = destinationDir.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
            let targetCanonical = normalizePath(targetURL.path)
            guard targetCanonical == destCanonical || targetCanonical.hasPrefix(destCanonical + "/") else {
                throw ZipError.invalidArchive("unsafe path \(name) (\(targetCanonical) vs \(destCanonical))")
            }

            if name.hasSuffix("/") {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                continue
            }

            guard localHeaderOffset + 30 <= data.count, readUInt32(data, at: localHeaderOffset) == 0x0403_4b50 else {
                throw ZipError.invalidArchive("bad LFH at \(localHeaderOffset) for \(name)")
            }
            let localNameLen = Int(readUInt16(data, at: localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16(data, at: localHeaderOffset + 28))
            let payloadStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            let payloadEnd = payloadStart + compressedSize
            guard payloadStart >= 0, payloadEnd <= data.count else {
                throw ZipError.invalidArchive("truncated payload for \(name) (\(payloadEnd) > \(data.count))")
            }

            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            guard method == 0 || method == 8 else {
                throw ZipError.unsupportedCompression(method)
            }
            // Written in pieces so a large entry (the ~920 MB LFM2.5 weights) never sits in memory whole.
            guard fm.createFile(atPath: targetURL.path, contents: nil) else {
                throw ZipError.decompressionFailed(name)
            }
            let handle = try FileHandle(forWritingTo: targetURL)
            defer { try? handle.close() }
            let written: Int
            if method == 0 {
                written = try writeStored(data, range: payloadStart..<payloadEnd, to: handle)
            } else {
                written = try inflate(data, range: payloadStart..<payloadEnd, to: handle, entry: name)
            }
            guard written == uncompressedSize else {
                throw ZipError.decompressionFailed(name)
            }
        }
    }

    private static let chunkSize = 1 << 20

    private static func writeStored(_ data: Data, range: Range<Int>, to handle: FileHandle) throws -> Int {
        var offset = range.lowerBound
        while offset < range.upperBound {
            let end = min(offset + chunkSize, range.upperBound)
            try handle.write(contentsOf: data.subdata(in: offset..<end))
            offset = end
        }
        return range.count
    }

    /// Raw-deflate (`COMPRESSION_ZLIB` is raw deflate, as ZIP stores it) through a stream into `handle`.
    private static func inflate(_ data: Data, range: Range<Int>, to handle: FileHandle, entry: String) throws -> Int {
        guard !range.isEmpty else { return 0 }
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipError.decompressionFailed(entry)
        }
        defer { compression_stream_destroy(streamPointer) }

        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { output.deallocate() }
        var total = 0

        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw ZipError.decompressionFailed(entry)
            }
            streamPointer.pointee.src_ptr = UnsafePointer(base.advanced(by: range.lowerBound))
            streamPointer.pointee.src_size = range.count
            while true {
                streamPointer.pointee.dst_ptr = output
                streamPointer.pointee.dst_size = chunkSize
                let status = compression_stream_process(streamPointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - streamPointer.pointee.dst_size
                if produced > 0 {
                    try handle.write(contentsOf: Data(bytesNoCopy: output, count: produced, deallocator: .none))
                    total += produced
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0, streamPointer.pointee.src_size == 0 {
                        throw ZipError.decompressionFailed(entry)
                    }
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw ZipError.decompressionFailed(entry)
                }
            }
        }
        return total
    }

    private static func normalizePath(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    private static func findEndOfCentralDirectory(in data: Data) throws -> Int {
        let minOffset = max(0, data.count - 65_557)
        var i = data.count - 22
        while i >= minOffset {
            if readUInt32(data, at: i) == 0x0605_4b50 {
                return i
            }
            i -= 1
        }
        let head = data.prefix(16).map { String(format: "%02x", $0) }.joined()
        throw ZipError.invalidArchive("EOCD not found, size=\(data.count), head=\(head)")
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
