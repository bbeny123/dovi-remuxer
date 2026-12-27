import SwiftUI
import DoviRemuxerCore

struct RemuxDefaultsView: View {
    @Binding var defaults: RemuxDefaults
    private enum L5Rule: CaseIterable {
        case keep, constant, detection
        var title: String {
            switch self {
            case .keep: localized("Keep")
            case .constant: localized("Constant")
            case .detection: localized("Detection")
            }
        }
    }
    private var l5: Binding<L5Rule> {
        Binding(get: { defaults.useDetectedL5 ? .detection : defaults.rpu.l5 == .constant ? .constant : .keep }, set: {
            defaults.useDetectedL5 = $0 == .detection
            defaults.rpu.l5 = $0 == .constant ? .constant : .keep
        })
    }
    var body: some View {
        SettingsLayout {
            SettingsCard(localized("Shared rules — startup defaults")) {
                SettingsRow(title: localized("Container")) {
                    PopUpPicker(title: localized("Container"), selection: $defaults.format,
                        labels: { $0 == .auto ? localized("Auto") : $0.rawValue.uppercased() }, values: OutputFormat.allCases)
                }
                SettingsToggle(localized("Nearby SRT"), isOn: $defaults.autoSubtitles)
                SettingsToggle(localized("Keep chapters"), isOn: $defaults.keepChapters)
                SettingsToggle(localized("Keep attachments"), isOn: $defaults.keepAttachments)
                Text(localized("Directory defaults are in Working files. Sample length is in General. Changes here apply at the next launch.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("Track languages")) {
                LanguageFilterField(localized("Audio"), languages: $defaults.audioLanguages, all: $defaults.audioAllLanguages)
                LanguageFilterField(localized("SRT"), languages: $defaults.srtLanguages, all: $defaults.srtAllLanguages)
                LanguageFilterField(localized("PGS"), languages: $defaults.pgsLanguages, all: $defaults.pgsAllLanguages)
                Text(localized("Without All, audio keeps the first track, the first same-language AC-3 or E-AC-3 for TrueHD and additional languages. SRT includes mov_text. Nearby SRT is not language-filtered. Export has separate language defaults."))
                    .foregroundStyle(.secondary)
            }
            SettingsCard(localized("Fix RPU — startup defaults")) {
                SettingsToggle(localized("Fix RPU"), isOn: $defaults.rpu.enabled)
                SettingsRow(title: localized("Convert P7 to P8.1"), help: P7ConversionPicker.info) {
                    PopUpPicker(title: localized("Convert P7 to P8.1"), selection: $defaults.rpu.convertP7,
                        labels: { $0.title }, values: P7Conversion.allCases)
                }
                SettingsRow(title: localized("L5")) {
                    PopUpPicker(title: localized("L5"), selection: l5, labels: { $0.title }, values: L5Rule.allCases)
                }
                if defaults.rpu.l5 == .constant { SettingsL5Fields(area: $defaults.rpu.area) }
                if defaults.useDetectedL5 {
                    Text(localized("Run detects L5 for selected sources. A majority is used with a warning. Unresolved L5 blocks Run. Importing files does not start detection."))
                        .foregroundStyle(.secondary)
                }
                SettingsRow(title: localized("L6")) {
                    PopUpPicker(title: localized("L6"), selection: $defaults.rpu.fixL6,
                        labels: { $0 ? localized("Auto") : localized("Keep") }, values: [false, true])
                }
                SettingsToggle(localized("First frame scene cut"), isOn: $defaults.rpu.firstCut)
                SettingsToggle(localized("Remove last frame scene cut"), isOn: $defaults.rpu.lastCut)
                SettingsToggle(localized("Clear consecutive cuts at start/end"), isOn: $defaults.rpu.edgeCuts)
                SettingsToggle(localized("Save RPU beside output"), isOn: $defaults.rpu.saveRPU)
                Text(localized("L5 JSON is selected per source. Fix options are inactive while Fix RPU is off."))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
