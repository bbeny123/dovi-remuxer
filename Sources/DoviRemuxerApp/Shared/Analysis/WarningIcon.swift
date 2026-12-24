import SwiftUI

struct WarningIcon: View {
    let text: String
    var color: Color = .orange

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color)
            .fastHelp(text).accessibilityLabel(text)
    }
}
