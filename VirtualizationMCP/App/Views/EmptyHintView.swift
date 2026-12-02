import SwiftUI

/// Shared placeholder shown when a section has no content.
struct EmptyHintView: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        ContentUnavailableView {
            Label("Nothing here", systemImage: "tray")
        } description: {
            Text(text)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview("Empty Hint") {
    EmptyHintView("No VM states. Create one from a VM image.")
        .frame(width: 400, height: 300)
}
