import AppKit
import SwiftUI

// SwiftUI's menu Picker keeps its intrinsic width even inside a wider frame.
struct PopUpPicker<Value: Equatable>: NSViewRepresentable {
    let title: String
    @Binding var selection: Value
    let labels: (Value) -> String
    let values: [Value]
    var disabled: [Value] = []
    var selectedLabel: ((Value) -> String)? = nil
    var controlSize: NSControl.ControlSize = .regular
    var showsArrow = true
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSPopUpButton {
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        control.autoenablesItems = false
        control.target = context.coordinator
        control.action = #selector(Coordinator.choose(_:))
        control.setAccessibilityLabel(title)
        return control
    }
    func updateNSView(_ control: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.values = values
        control.controlSize = controlSize
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
        let titles = values.map(labels)
        if control.itemTitles != titles {
            control.removeAllItems()
            // addItems(withTitles:) drops repeated titles, which would shift the indexes.
            for title in titles { control.menu?.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        }
        control.isEnabled = isEnabled
        for (index, value) in values.enumerated() {
            control.item(at: index)?.isEnabled = !disabled.contains(value)
        }
        control.selectItem(at: values.firstIndex(of: selection) ?? -1)
        if let cell = control.cell as? NSPopUpButtonCell {
            cell.arrowPosition = showsArrow ? .arrowAtCenter : .noArrow
            cell.usesItemFromMenu = selectedLabel == nil
            if let selectedLabel { cell.menuItem = NSMenuItem(title: selectedLabel(selection), action: nil, keyEquivalent: "") }
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection, values: values) }
    @MainActor final class Coordinator: NSObject {
        var selection: Binding<Value>
        var values: [Value]
        init(selection: Binding<Value>, values: [Value]) { self.selection = selection; self.values = values }
        @objc func choose(_ control: NSPopUpButton) {
            guard values.indices.contains(control.indexOfSelectedItem), control.selectedItem?.isEnabled == true else { return }
            selection.wrappedValue = values[control.indexOfSelectedItem]
        }
    }
}
