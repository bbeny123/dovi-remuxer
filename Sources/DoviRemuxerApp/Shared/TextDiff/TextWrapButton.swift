import SwiftUI
import DoviRemuxerCore

struct TextWrapButton: View {
    @Binding var wraps: Bool

    var body: some View {
        Button { wraps.toggle() } label: {
            Label(localized("Wrap text"), systemImage: wraps ? "arrow.turn.down.left" : "arrow.right")
                .labelStyle(.iconOnly).frame(width: 18, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).iconHover()
        .accessibilityValue(wraps ? localized("Enabled") : localized("Disabled"))
        .help(wraps ? localized("Disable line wrapping") : localized("Enable line wrapping"))
    }
}
