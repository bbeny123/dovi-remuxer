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

/// Text that affects the whole tab. Typing updates only the field; the value follows after a short pause or on leaving the field.
struct DraftTextField: View {
    let placeholder: String
    @Binding var text: String
    let prompt: Text?
    @State private var draft: String
    /// The value that the draft started from.
    @State private var original: String
    @State private var pending: Task<Void, Never>?

    init(_ placeholder: String, text: Binding<String>, prompt: Text? = nil) {
        self.placeholder = placeholder; _text = text; self.prompt = prompt
        _draft = State(initialValue: text.wrappedValue); _original = State(initialValue: text.wrappedValue)
    }
    var body: some View {
        DraftField(placeholder: placeholder, prompt: prompt, draft: $draft).equatable()
            .onChange(of: draft) {
                pending?.cancel(); pending = nil
                guard draft != text else { return }
                pending = Task {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    commit()
                }
            }
            .onChange(of: text) { reset() }
            .onSubmit { commit() }
            .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidEndEditingNotification)) { _ in commit() }
            .onDisappear { commit() }
    }
    private func commit() {
        // A value changed elsewhere wins over a draft of the previous one.
        if draft != original, text == original { text = draft }
        reset()
    }
    /// The owner can also reject or correct the text.
    private func reset() {
        pending?.cancel(); pending = nil
        draft = text; original = text
    }
}

/// Updating a native field that has its own font restarts the animation of its focus ring, so it updates only for new text.
private struct DraftField: View, Equatable {
    let placeholder: String
    let prompt: Text?
    @Binding var draft: String

    nonisolated static func == (a: Self, b: Self) -> Bool { a.placeholder == b.placeholder && a.prompt == b.prompt }
    var body: some View { TextField(placeholder, text: $draft, prompt: prompt) }
}
