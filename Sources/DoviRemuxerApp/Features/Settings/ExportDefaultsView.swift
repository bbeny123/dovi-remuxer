import SwiftUI
import DoviRemuxerCore

struct ExportDefaultsView: View {
    @Binding var defaults: ExportDefaults
    private let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3)

    var body: some View {
        SettingsLayout {
            SettingsCard(localized("Export types — startup defaults")) {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach([ExportKind.hevc, .rpu, .srt, .png, .mp3, .topsubs], id: \.self) { kind in kindToggle(kind) }
                }
                Divider()
                Text(localized("RPU data")).fontWeight(.semibold)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach([ExportKind.l5, .cuts, .edl], id: \.self) { kind in kindToggle(kind) }
                }
                Divider()
                Text(localized("HEVC outputs")).fontWeight(.semibold)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(HEVCLayer.allCases, id: \.self) { layer in
                        Toggle(layer.title, isOn: Binding(get: { defaults.layers.contains(layer) }, set: {
                            if $0 { defaults.layers.insert(layer) } else { defaults.layers.remove(layer) }
                        }))
                    }
                }
                if defaults.kinds.contains(.hevc), defaults.layers.isEmpty {
                    Label(localized("HEVC skipped"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .help(localized("No HEVC variants selected. Other export types are unaffected."))
                }
                Text(localized("Output subfolder and sample length defaults are in General. Changes here apply at the next launch."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Track filters")) {
                LanguageFilterField(localized("MP3"), languages: $defaults.audioLanguages, all: $defaults.audioAllLanguages)
                LanguageFilterField(localized("SRT"), languages: $defaults.srtLanguages, all: $defaults.srtAllLanguages)
                LanguageFilterField(localized("PGS"), languages: $defaults.pgsLanguages, all: $defaults.pgsAllLanguages)
                SettingsNumberField(localized("PGS Max Y"), value: $defaults.maximumY,
                    help: localized("Y is measured in pixels from the top of the frame: smaller values are higher. Select images with Y ≤ this threshold. SUP and PNG files are preserved; changing the threshold reuses the SUP."))
                Text(localized("Language lists are independent of Remux. All selects every language and preserves the list for later use."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("PNG")) {
                SettingsToggle(localized("Automatic timestamps"), isOn: $defaults.automaticPictures)
                if !defaults.automaticPictures { PNGTimestampField(text: $defaults.pictureTimes) }
                SettingsRow(title: localized("Tone mapping")) {
                    PopUpPicker(title: localized("Tone mapping"), selection: $defaults.toneMap, labels: { $0.title }, values: HDRToneMap.allCases)
                }
            }
            SettingsCard(localized("RPU metadata")) {
                SettingsRow(title: localized("Fallback FPS"), width: 112) {
                    TextField("23.976", text: $defaults.fps).accessibilityLabel(localized("Fallback FPS"))
                }
                Text(localized("Video uses its detected FPS. Leave blank for 23.976 (24000/1001) when the input has no frame rate."))
                    .foregroundStyle(.secondary)
            }
        }.textFieldStyle(.roundedBorder)
    }
    private func kindToggle(_ kind: ExportKind) -> some View {
        Toggle(kind.title, isOn: Binding(get: { defaults.kinds.contains(kind) }, set: {
            if $0 { defaults.kinds.insert(kind) } else { defaults.kinds.remove(kind) }
        }))
    }
}
