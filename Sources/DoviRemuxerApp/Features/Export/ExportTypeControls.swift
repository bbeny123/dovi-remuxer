import SwiftUI
import DoviRemuxerCore

extension Binding where Value == Set<ExportKind> {
    func contains(_ kind: ExportKind) -> Binding<Bool> {
        Binding<Bool>(get: { wrappedValue.contains(kind) }, set: { if $0 { wrappedValue.insert(kind) } else { wrappedValue.remove(kind) } })
    }
}

extension Binding where Value == Bool {
    /// PGS is exported when at least one of its outputs, `.images` or `.sup`, is checked.
    static func topsubs(_ part: TopsubsOutput, kinds: Binding<Set<ExportKind>>, output: Binding<TopsubsOutput>) -> Binding<Bool> {
        let other: TopsubsOutput = part == .images ? .sup : .images
        return Binding(get: { kinds.wrappedValue.contains(.topsubs) && output.wrappedValue != other }, set: { selected in
            let otherSelected = kinds.wrappedValue.contains(.topsubs) && output.wrappedValue != part
            if selected || otherSelected { output.wrappedValue = !selected ? other : otherSelected ? .imagesAndSUP : part }
            kinds.contains(.topsubs).wrappedValue = selected || otherSelected
        })
    }
}

/// RPU and HEVC toggles share their columns.
private let columnWidth: CGFloat = 64

struct ExportRPUToggles: View {
    @Binding var kinds: Set<ExportKind>

    var body: some View {
        HStack(spacing: 0) {
            toggle(.rpu, localized("RPU"))
            toggle(.l5, localized("L5"))
            toggle(.cuts, localized("Cuts"))
            toggle(.edl, localized("EDL"))
        }
    }
    private func toggle(_ kind: ExportKind, _ title: String) -> some View {
        Toggle(title, isOn: $kinds.contains(kind)).fixedSize().help(kind.title).accessibilityLabel(kind.title)
            .frame(width: columnWidth, alignment: .leading)
    }
}

/// HEVC is exported when at least one output is checked.
struct ExportHEVCToggles: View {
    @Binding var kinds: Set<ExportKind>
    @Binding var layers: Set<HEVCLayer>

    var body: some View {
        HStack(spacing: 0) {
            ForEach(HEVCLayer.allCases, id: \.self) { layer in
                Toggle(layer == .combined ? localized("Full") : layer.title, isOn: Binding(get: { selected.contains(layer) }, set: { value in
                    layers = value ? selected.union([layer]) : selected.subtracting([layer])
                    if layers.isEmpty { kinds.remove(.hevc) } else { kinds.insert(.hevc) }
                })).fixedSize().help(layer.title).accessibilityLabel(layer.title)
                    .frame(width: columnWidth, alignment: .leading)
            }
        }
    }
    private var selected: Set<HEVCLayer> { kinds.contains(.hevc) ? layers : [] }
}

/// The PGS checkbox above these outputs is mixed when only one is checked.
struct ExportTopsubsToggles: View {
    let images: Binding<Bool>
    let sup: Binding<Bool>

    var body: some View {
        HStack(spacing: 14) {
            Toggle(localized("Topsubs"), isOn: images).fixedSize().help(localized("PNG images of subtitles placed high in the frame"))
            Toggle(localized("SUP"), isOn: sup).fixedSize().help(localized("Complete PGS subtitles"))
        }
    }
}

struct PNGTimestampField: View {
    @Binding var text: String
    static var modeHelp: String {
        localized("• Auto: the midpoint for videos up to 10 minutes, 1/3 and 2/3 for longer videos, and 25%, 50% and 75% for videos over 30 minutes\n• Custom: seconds, HH:MM:SS or whole percentages from 0% to 99%, separated by commas\n\nPercentages use each video's duration.")
    }

    var body: some View {
        DraftTextField(localized("e.g. 120, 33%, 00:20:00"), text: $text).accessibilityLabel(localized("PNG timestamps"))
    }
}

struct PNGTimestampPicker: View {
    @Binding var automatic: Bool

    var body: some View {
        PopUpPicker(title: localized("Timestamps"), selection: $automatic, labels: { $0 ? localized("Auto") : localized("Custom") }, values: [true, false])
    }
}
