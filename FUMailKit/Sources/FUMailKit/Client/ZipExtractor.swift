import Compression
import Foundation

/// Minimal pure-Swift ZIP extractor (stored + deflate via Apple's `Compression` framework)
/// for unpacking precompiled CoreML bundles downloaded at runtime.
public enum ZipExtractor {
    public enum ZipError: Error, LocalizedError {
        case invalidArchive
        case unsupportedCompression(UInt16)
        case decompressionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidArchive:
                return "Downloaded voice archive is not a valid ZIP file."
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
            throw ZipError.invalidArchive
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let destCanonical = destinationDir.standardizedFileURL.path

        var cursor = centralDirOffset
        for _ in 0..<totalEntries {
            guard cursor + 46 <= data.count, readUInt32(data, at: cursor) == 0x0201_4b50 else {
                throw ZipError.invalidArchive
            }

            let method = readUInt16(data, at: cursor + 10)
            let compressedSize = Int(readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(readUInt32(data, at: cursor + 24))
            let nameLen = Int(readUInt16(data, at: cursor + 28))
            let extraLen = Int(readUInt16(data, at: cursor + 30))
            let commentLen = Int(readUInt16(data, at: cursor + 32))
            let localHeaderOffset = Int(readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLen <= data.count else { throw ZipError.invalidArchive }
            let name = String(data: data.subdata(in: nameStart..<(nameStart + nameLen)), encoding: .utf8) ?? ""
            cursor = nameStart + nameLen + extraLen + commentLen

            // Skip macOS AppleDouble / resource-fork metadata and empty names
            if name.isEmpty || name.hasPrefix("__MACOSX/") || name.split(separator: "/").contains(where: { $0.hasPrefix("._") }) {
                continue
            }

            let targetURL = destinationDir.appendingPathComponent(name).standardizedFileURL
            guard targetURL.path == destCanonical || targetURL.path.hasPrefix(destCanonical + "/") else {
                throw ZipError.invalidArchive
            }

            if name.hasSuffix("/") {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                continue
            }

            guard localHeaderOffset + 30 <= data.count, readUInt32(data, at: localHeaderOffset) == 0x0403_4b50 else {
                throw ZipError.invalidArchive
            }
            let localNameLen = Int(readUInt16(data, at: localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16(data, at: localHeaderOffset + 28))
            let payloadStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            let payloadEnd = payloadStart + compressedSize
            guard payloadStart >= 0, payloadEnd <= data.count else {
                throw ZipError.invalidArchive
            }

            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let outData: Data
            if method == 0 {
                outData = data.subdata(in: payloadStart..<payloadEnd)
            } else if method == 8 {
                if uncompressedSize == 0 {
                    outData = Data()
                } else {
                    var decompressed = Data(count: uncompressedSize)
                    let decodedCount = decompressed.withUnsafeMutableBytes { dstBuf in
                        data.withUnsafeBytes { srcBuf in
                            guard let dstPtr = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let srcBase = srcBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                            else { return 0 }
                            return compression_decode_buffer(
                                dstPtr,
                                uncompressedSize,
                                srcBase.advanced(by: payloadStart),
                                compressedSize,
                                nil,
                                COMPRESSION_ZLIB
                            )
                        }
                    }
                    guard decodedCount == uncompressedSize else {
                        throw ZipError.decompressionFailed(name)
                    }
                    outData = decompressed
                }
            } else {
                throw ZipError.unsupportedCompression(method)
            }

            try outData.write(to: targetURL, options: .atomic)
        }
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
        throw ZipError.invalidArchive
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
