import Foundation

/// Compares dotted bundle versions ("2.0.0" < "2.1.0" < "2.10"), as in `manifest.json`. Missing parts count as 0;
/// a non-numeric part counts as 0 too.
public enum BundleVersion {
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = parts(lhs)
        let right = parts(rhs)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    private static func parts(_ version: String) -> [Int] {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        let body = trimmed.hasPrefix("v") ? String(trimmed.dropFirst()) : trimmed
        return body.split(separator: ".").map { Int($0) ?? 0 }
    }
}
