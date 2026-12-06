import AppKit
import SwiftUI

// SwiftUI's segmented Picker can ignore its frame on the first layout.
struct SegmentedPicker<Value: CaseIterable & Equatable>: NSViewRepresentable {
    let title: String
    @Binding var selection: Value?
    let labels: (Value) -> String
    var disabled: [Value] = []
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: Value.allCases.map(labels), trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.choose(_:)))
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(title)
        return control
    }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.isEnabled = isEnabled
        let values = Array(Value.allCases)
        for (index, value) in values.enumerated() {
            control.setEnabled(!disabled.contains(value), forSegment: index)
        }
        control.selectedSegment = selection.flatMap { values.firstIndex(of: $0) } ?? -1
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }
    @MainActor final class Coordinator: NSObject {
        var selection: Binding<Value?>
        init(selection: Binding<Value?>) { self.selection = selection }
        @objc func choose(_ control: NSSegmentedControl) {
            let values = Array(Value.allCases)
            guard values.indices.contains(control.selectedSegment) else { return }
            selection.wrappedValue = values[control.selectedSegment]
        }
    }
}
