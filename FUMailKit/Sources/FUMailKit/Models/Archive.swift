import Foundation
import FUShared

extension EmailListCard {
    /// How many more an archive list can show, when the archives said how many matched.
    public var remainingCount: Int? {
        guard let more, let total = more.total else { return nil }
        return max(total - items.count, 0)
    }
}
