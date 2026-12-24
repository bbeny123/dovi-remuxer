import SwiftUI
import DoviRemuxerCore

struct RemuxRuleResetButton: View {
    @Binding var source: RemuxSource
    let rule: RemuxRule
    var alwaysVisible = false
    @Environment(\.isEnabled) private var isEnabled

    private var custom: Bool { source.customRules.contains(rule) }

    var body: some View {
        if custom || alwaysVisible {
            Button { source.customRules.remove(rule) } label: {
                Image(systemName: "arrow.counterclockwise")
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).iconHover(custom && isEnabled ? .orange : Color(nsColor: .disabledControlTextColor)).controlSize(.small)
            .disabled(!custom)
            .accessibilityLabel(localized("Use rules: \(rule.title) · \(source.url.lastPathComponent)"))
            .help(localized("Use the shared \(rule.title) rule. Other edits are preserved."))
            .keepsRowHeight()
        }
    }
}

extension View {
    /// Lets a 20 pt icon button overlap the row's edges, so showing it does not make a text row taller.
    func keepsRowHeight() -> some View { frame(height: 12) }
}
