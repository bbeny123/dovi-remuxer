import AppKit
import SwiftUI

struct PresetNumberField: NSViewRepresentable {
    let title: String
    @Binding var value: Int
    let presets: [Int]
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSComboBox {
        let control = NSComboBox(frame: .zero)
        control.addItems(withObjectValues: presets.map(String.init))
        control.delegate = context.coordinator
        control.target = context.coordinator
        control.action = #selector(Coordinator.commit(_:))
        control.setAccessibilityLabel(title)
        return control
    }
    func updateNSView(_ control: NSComboBox, context: Context) {
        context.coordinator.value = $value
        if control.currentEditor() == nil || context.coordinator.lastValue != value { control.stringValue = String(value) }
        context.coordinator.lastValue = value
        control.isEnabled = isEnabled
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSComboBox, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }
    @MainActor final class Coordinator: NSObject, NSComboBoxDelegate {
        var value: Binding<Int>
        var lastValue: Int
        init(value: Binding<Int>) { self.value = value; lastValue = value.wrappedValue }
        @objc func commit(_ control: NSComboBox) {
            if let number = Int(control.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), number != value.wrappedValue {
                value.wrappedValue = number
            }
            control.stringValue = String(value.wrappedValue)
        }
        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let control = notification.object as? NSComboBox,
                  let text = control.objectValueOfSelectedItem as? String, let number = Int(text), number != value.wrappedValue else { return }
            value.wrappedValue = number
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            if let control = notification.object as? NSComboBox { commit(control) }
        }
    }
}
