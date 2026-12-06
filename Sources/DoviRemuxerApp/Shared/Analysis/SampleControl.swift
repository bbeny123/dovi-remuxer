import DoviRemuxerCore
import SwiftUI

struct SampleControl: View {
    @Binding var seconds: Double?
    @Binding var sampleLength: Double
    var tip = localized("Uses the first N seconds and adds .sample to the output filename. Without re-encoding, the exact boundary depends on keyframes and decoding order.")
    var body: some View {
        HStack(spacing: 8) {
            Toggle(localized("Sample"), isOn: Binding(get: { seconds != nil }, set: { seconds = $0 ? sampleLength : nil }))
                .toggleStyle(.checkbox).fixedSize()
            if seconds != nil {
                TextField(localized("Seconds"), value: Binding(get: { seconds ?? sampleLength }, set: { value in
                    sampleLength = value
                    if seconds != nil { seconds = value }
                }), format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 65).accessibilityLabel(localized("Sample length in seconds"))
                Text(localized("s")).font(.caption).foregroundStyle(.secondary)
            }
            InfoTip(text: tip)
        }.frame(minHeight: 24)
    }
}
