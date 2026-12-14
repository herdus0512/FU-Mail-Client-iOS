import FUMailKit
@_exported import FUUI
import SwiftUI

/// A warning line, as on the Mac: an orange triangle and the text.
struct WarningText: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .appFont(.footnote)
        .foregroundStyle(StatusColors.warning)
    }
}
