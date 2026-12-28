import SwiftUI

struct RPUActionLabel: View {
    let title: String
    var symbol = "tray.and.arrow.down"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).frame(width: 12, height: 12)
            Text(title)
        }
    }
}
