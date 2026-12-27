import SwiftUI
import DoviRemuxerCore

struct ExportDefaultsView: View {
    @Binding var defaults: ExportDefaults

    var body: some View {
        SettingsLayout {
            SettingsCard(localized("RPU")) {
                ExportRPUToggles(kinds: $defaults.kinds)
                SettingsRow(title: localized("Fallback FPS"), width: 112) {
                    TextField("23.976", text: $defaults.fps).accessibilityLabel(localized("Fallback FPS"))
                }
                Text(localized("Video uses its detected FPS. Leave blank for 23.976 (24000/1001) when the input has no frame rate."))
                    .foregroundStyle(.secondary)
                Divider()
                Text(localized("HEVC")).fontWeight(.semibold)
                ExportHEVCToggles(kinds: $defaults.kinds, layers: $defaults.layers)
                Text(localized("Output subfolder and sample length defaults are in General. Changes here apply at the next launch."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Tracks")) {
                LanguageFilterField(localized("MP3"), languages: $defaults.audioLanguages, all: $defaults.audioAllLanguages, enabled: [$defaults.kinds.contains(.mp3)])
                LanguageFilterField(localized("SRT"), languages: $defaults.srtLanguages, all: $defaults.srtAllLanguages, enabled: [$defaults.kinds.contains(.srt)])
                Divider()
                let images = Binding.topsubs(.images, kinds: $defaults.kinds, output: $defaults.topsubsOutput)
                let sup = Binding.topsubs(.sup, kinds: $defaults.kinds, output: $defaults.topsubsOutput)
                LanguageFilterField(localized("PGS"), languages: $defaults.pgsLanguages, all: $defaults.pgsAllLanguages, enabled: [images, sup])
                ExportTopsubsToggles(images: images, sup: sup)
                if images.wrappedValue {
                    SettingsNumberField(localized("PGS Max Y"), value: $defaults.maximumY,
                        help: localized("Y is measured in pixels from the top of the frame: smaller values are higher. Select images with Y ≤ this threshold."))
                }
                Text(localized("Language lists are independent of Remux. All selects every language and preserves the list for later use."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Frames")) {
                SettingsToggle(ExportKind.png.title, isOn: $defaults.kinds.contains(.png))
                SettingsRow(title: localized("Timestamps"), help: PNGTimestampField.modeHelp) { PNGTimestampPicker(automatic: $defaults.automaticPictures) }
                if !defaults.automaticPictures { PNGTimestampField(text: $defaults.pictureTimes) }
                SettingsRow(title: localized("Tone mapping"), help: localized("Converts HDR frames to SDR. SDR video is unchanged.") + "\n" + HDRToneMap.modesHelp) {
                    PopUpPicker(title: localized("Tone mapping"), selection: $defaults.toneMap, labels: { $0.title }, values: HDRToneMap.allCases)
                }
            }
        }.textFieldStyle(.roundedBorder)
    }
}
