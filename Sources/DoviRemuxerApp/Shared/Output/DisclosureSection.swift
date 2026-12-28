import SwiftUI

/// Keep the native disclosure arrow and make the section title clickable too.
struct DisclosureSection<Content: View, Accessory: View>: View {
    let title: String
    private let help: String?
    private let accessory: Accessory
    private let expansion: Binding<Bool>?
    private let content: () -> Content
    @State private var expanded = false

    init(_ title: String, isExpanded: Binding<Bool>? = nil, @ViewBuilder content: @escaping () -> Content) where Accessory == EmptyView {
        self.init(title, isExpanded: isExpanded, accessory: { EmptyView() }, content: content)
    }
    init(_ title: String, help: String? = nil, isExpanded: Binding<Bool>? = nil,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.help = help; self.accessory = accessory()
        expansion = isExpanded; self.content = content
    }
    private var isExpanded: Binding<Bool> { expansion ?? $expanded }
    var body: some View {
        DisclosureGroup(isExpanded: isExpanded) {
            if isExpanded.wrappedValue { content() }
        } label: {
            HStack(spacing: 6) {
                Button { isExpanded.wrappedValue.toggle() } label: {
                    Text(title).frame(maxWidth: help == nil ? .infinity : nil, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).textHover()
                if let help { InfoTip(text: help).font(.body) }
                Spacer(minLength: 0).contentShape(Rectangle()).onTapGesture { isExpanded.wrappedValue.toggle() }
                // Compensate for the native disclosure label's trailing inset.
                accessory.padding(.trailing, -4)
            }
        }
    }
}
