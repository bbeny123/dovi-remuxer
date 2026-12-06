import SwiftUI
import DoviRemuxerCore

struct SettingsRow<Content: View>: View {
    let title: String
    var help: String? = nil
    var unit: String? = nil
    var width: CGFloat = 160
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(title).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
                if let unit { Text(verbatim: "(\(unit))").foregroundStyle(.secondary).accessibilityHidden(true) }
                if let help { InfoTip(text: help) }
            }
            Spacer(minLength: 0)
            content().frame(width: width)
        }.frame(minHeight: 24)
    }
}

struct SettingsToggle: View {
    let title: String
    @Binding var isOn: Bool
    var help: String? = nil

    init(_ title: String, isOn: Binding<Bool>, help: String? = nil) {
        self.title = title; _isOn = isOn; self.help = help
    }
    var body: some View {
        SettingsRow(title: title, help: help, width: 44) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel(title)
        }
    }
}

/// A decimal separator is never interpreted as a thousands separator in settings.
struct SettingsNumberFormat {
    let range: ClosedRange<Double>
    let step: Double?

    func parse(_ text: String) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")),
              value.isFinite else { return nil }
        return normalized(value)
    }
    func normalized(_ value: Double) -> Double {
        let bounded = min(range.upperBound, max(range.lowerBound, value))
        var rounded = bounded
        if let step {
            // Decimal rounding keeps halfway values such as 3.65 consistent with the displayed step.
            var units = Decimal(string: String(bounded))! / Decimal(string: String(step))!
            var result = Decimal()
            NSDecimalRound(&result, &units, 0, .plain)
            rounded = NSDecimalNumber(decimal: result * Decimal(string: String(step))!).doubleValue
        }
        return min(range.upperBound, max(range.lowerBound, rounded))
    }
    func string(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
    }
}

struct SettingsNumberField: View {
    let title: String
    let value: Binding<Double>
    let format: SettingsNumberFormat
    let increment: Double?
    var help: String?
    var unit: String?

    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil, increment: Double? = nil,
         unit: String? = nil, help: String? = nil) {
        self.title = title; self.value = value; format = SettingsNumberFormat(range: range, step: step)
        self.increment = increment ?? step
        self.unit = unit; self.help = help
    }
    init(_ title: String, value: Binding<Int>, in range: ClosedRange<Int> = 0...Int.max, step: Int = 1,
         unit: String? = nil, help: String? = nil) {
        self.init(title, value: Binding(get: { Double(value.wrappedValue) }, set: {
            if let number = Int(exactly: $0.rounded()) { value.wrappedValue = number }
        }), in: Double(range.lowerBound)...Double(range.upperBound), step: Double(step), unit: unit, help: help)
    }
    var body: some View {
        SettingsRow(title: title, help: help, unit: unit, width: 112) {
            HStack(spacing: 4) {
                SettingsNumericInput(title: unit.map { "\(title) (\($0))" } ?? title, value: value, format: format)
                if let step = increment {
                    Stepper(title,
                        onIncrement: { change(step) }, onDecrement: { change(-step) })
                        .labelsHidden().fixedSize().accessibilityLabel(localized("Adjust \(title)"))
                } else { Color.clear.frame(width: 20, height: 1) }
            }
        }
    }
    private func change(_ amount: Double) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        value.wrappedValue = format.normalized(value.wrappedValue + amount)
    }
}

private struct SettingsNumericInput: NSViewRepresentable {
    let title: String
    @Binding var value: Double
    let format: SettingsNumberFormat
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSTextField {
        let control = NSTextField(frame: .zero)
        control.bezelStyle = .roundedBezel
        control.isBezeled = true
        control.alignment = .right
        control.font = .systemFont(ofSize: NSFont.systemFontSize)
        control.usesSingleLineMode = true
        control.cell?.isScrollable = true
        control.delegate = context.coordinator
        control.target = context.coordinator
        control.action = #selector(Coordinator.commit(_:))
        control.cell?.setAccessibilityLabel(title)
        return control
    }
    func updateNSView(_ control: NSTextField, context: Context) {
        context.coordinator.value = $value
        context.coordinator.format = format
        if control.currentEditor() == nil || context.coordinator.lastValue != value { control.stringValue = format.string(value) }
        context.coordinator.lastValue = value
        control.isEnabled = isEnabled
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    func makeCoordinator() -> Coordinator { Coordinator(value: $value, format: format) }
    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var value: Binding<Double>
        var format: SettingsNumberFormat
        var lastValue: Double
        init(value: Binding<Double>, format: SettingsNumberFormat) {
            self.value = value; self.format = format; lastValue = value.wrappedValue
        }
        @objc func commit(_ control: NSTextField) {
            if let number = format.parse(control.stringValue), number != value.wrappedValue { value.wrappedValue = number }
            control.stringValue = format.string(value.wrappedValue)
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            if let control = notification.object as? NSTextField { commit(control) }
        }
    }
}

struct SettingsL5Fields: View {
    @Binding var area: ActiveArea
    var body: some View {
        SettingsNumberField(localized("Top"), value: $area.top, in: 0...65535)
        SettingsNumberField(localized("Bottom"), value: $area.bottom, in: 0...65535)
        SettingsNumberField(localized("Left"), value: $area.left, in: 0...65535)
        SettingsNumberField(localized("Right"), value: $area.right, in: 0...65535)
    }
}
