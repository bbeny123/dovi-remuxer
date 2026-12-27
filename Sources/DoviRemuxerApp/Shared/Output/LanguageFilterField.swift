import SwiftUI
import DoviRemuxerCore

struct LanguageFilterField: View {
    let title: String
    @Binding var languages: [String]
    @Binding var all: Bool
    private let enabled: [Binding<Bool>]
    @State private var text: String
    private let labelWidth: CGFloat

    init(_ title: String, languages: Binding<[String]>, all: Binding<Bool>, enabled: [Binding<Bool>] = [], labelWidth: CGFloat = 35) {
        self.title = title; _languages = languages; _all = all
        self.enabled = enabled; self.labelWidth = labelWidth
        _text = State(initialValue: languages.wrappedValue.joined(separator: ", "))
    }
    private func parse(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
    var body: some View {
        HStack(spacing: 4) {
            if enabled.isEmpty { Text(title).foregroundStyle(.secondary).frame(width: labelWidth, alignment: .leading) }
            else { Toggle(title, sources: enabled, isOn: \.self).fixedSize().frame(width: 58, alignment: .leading) }
            DraftTextField(all ? localized("All languages") : localized("e.g. pl, en"), text: all ? .constant("") : Binding(get: { text }, set: {
                text = $0; languages = parse($0)
            })).disabled(all).accessibilityLabel(localized("\(title) languages"))
            Toggle(localized("All"), isOn: $all).fixedSize().accessibilityLabel(localized("All \(title) languages"))
        }.frame(minHeight: 24)
        .onChange(of: languages) { if parse(text) != languages { text = languages.joined(separator: ", ") } }
    }
}
