import SwiftUI
import DoviRemuxerCore

struct RemuxRuleResetButton: View {
    @Binding var source: RemuxSource
    let rule: RemuxRule
    /// Shown while the shared rule applies. The button takes its place, so its help includes this text.
    var info: String? = nil
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        if source.customRules.contains(rule) {
            Button { source.customRules.remove(rule) } label: {
                Image(systemName: "arrow.counterclockwise")
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).iconHover(isEnabled ? .orange : Color(nsColor: .disabledControlTextColor)).controlSize(.small)
            .accessibilityLabel(localized("Use rules: \(rule.title) · \(source.url.lastPathComponent)"))
            .help([localized("Use the shared \(rule.title) rule. Other edits are preserved."), info].compactMap { $0 }.joined(separator: "\n\n"))
            .keepsRowHeight()
        } else if let info { InfoTip(text: info).keepsRowHeight() }
    }
}

extension View {
    /// Lets a 20 pt icon button overlap the row's edges, so showing it does not make a text row taller.
    func keepsRowHeight() -> some View { frame(height: 12) }
}
