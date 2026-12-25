import SwiftUI

/// Numeric analysis settings start work only after Return or leaving the field.
struct AnalysisTextField: View {
    let placeholder: String
    @Binding var text: String
    private let submit: () -> Void
    @State private var draft = ""

    init(_ placeholder: String, text: Binding<String>, onSubmit: @escaping () -> Void = {}) {
        self.placeholder = placeholder; _text = text; submit = onSubmit
    }
    init(_ placeholder: String, value: Binding<Int>, onSubmit: @escaping () -> Void = {}) {
        self.init(placeholder, text: Binding(get: { String(value.wrappedValue) }, set: {
            if let number = Int($0) { value.wrappedValue = number }
        }), onSubmit: onSubmit)
    }
    var body: some View {
        TextField(placeholder, text: $draft)
            .onAppear { draft = text }
            .onChange(of: text) { draft = text }
            .onSubmit { commit(); submit() }
            // Focus changes arrive a view update later, after Command-Return has already read the settings.
            .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidEndEditingNotification)) { _ in commit() }
    }
    /// Setting an unchanged value can discard results that depend on it.
    private func commit() {
        if draft != text { text = draft }
        draft = text
    }
}
