import SwiftUI
import DoviRemuxerCore

struct HybridDefaultsView: View {
    @Binding var defaults: HybridDefaults
    var body: some View {
        SettingsLayout {
            SettingsCard(localized("Track defaults")) {
                LanguageFilterField(localized("Audio"), languages: $defaults.audioLanguages, all: $defaults.audioAllLanguages, labelWidth: 75)
                LanguageFilterField(localized("SRT"), languages: $defaults.srtLanguages, all: $defaults.srtAllLanguages, labelWidth: 75)
                LanguageFilterField(localized("PGS"), languages: $defaults.pgsLanguages, all: $defaults.pgsAllLanguages, labelWidth: 75)
                SettingsToggle(localized("Select nearby SRT"), isOn: $defaults.nearbySRT)
                LanguageFilterField(localized("Nearby SRT"), languages: $defaults.nearbySRTLanguages, all: $defaults.nearbySRTAllLanguages, labelWidth: 75).disabled(!defaults.nearbySRT)
                SettingsToggle(localized("Show Donor"), isOn: $defaults.showDonor)
                    .help(localized("Show Donor audio, subtitles and attachments by default. Hidden Donor content is excluded from output. Donor tracks start unchecked."))
                Text(localized("Filters apply to Base. The first audio track is always selected, plus the first same-language AC-3 or E-AC-3 for TrueHD. Nearby SRT is always discovered. Changes apply at the next launch.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("Container defaults")) {
                SettingsRow(title: localized("Output"), width: 188) {
                    PopUpPicker(title: localized("Output"), selection: $defaults.output, labels: { $0.title }, values: HybridOutput.allCases)
                }
                SettingsRow(title: localized("Chapters"), width: 188) {
                    PopUpPicker(title: localized("Chapters"), selection: $defaults.chapters, labels: { $0.title }, values: HybridChapters.allCases)
                }
                SettingsRow(title: localized("Attachments"), width: 188) {
                    PopUpPicker(title: localized("Attachments"), selection: $defaults.attachments, labels: { $0.title }, values: HybridAttachments.allCases)
                }
            }
            SettingsCard(localized("RPU defaults")) {
                SettingsRow(title: localized("Convert P7 to P8.1"), help: P7ConversionPicker.info, width: 188) {
                    PopUpPicker(title: localized("Convert P7 to P8.1"), selection: $defaults.fix.convertP7,
                        labels: { $0.title }, values: P7Conversion.allCases)
                }
                L6OptionsView(options: $defaults.fix, showPreview: false, settingsForm: true)
                SettingsRow(title: localized("Output L5"), width: 188) {
                    PopUpPicker(title: localized("Output L5"), selection: $defaults.fix.l5Mode,
                        labels: { $0.title }, values: [.auto, .base, .donor, .manual, .detection])
                }
                if defaults.fix.l5Mode == .manual {
                    SettingsL5Fields(area: $defaults.fix.area)
                }
                SettingsToggle(localized("Detect separate analysis L5"), isOn: $defaults.analysisDetection)
                SettingsToggle(localized("First frame scene cut"), isOn: $defaults.fix.firstCut)
                SettingsToggle(localized("Remove last frame scene cut"), isOn: $defaults.fix.lastCut)
                SettingsToggle(localized("Clear consecutive cuts at start/end"), isOn: $defaults.fix.edgeCuts)
            }
            SettingsCard(localized("Donor alignment")) {
                SettingsNumberField(localized("Quick shift sample"), value: $defaults.quickShiftSeconds, in: 1...600, unit: "s")
                Text(localized("Uses full Base RPU and a Donor prefix. Existing full Donor RPU takes priority; Donor cuts always require full RPU.")).foregroundStyle(.secondary)
            }
            SettingsCard(localized("Generate — ProRes")) {
                SettingsRow(title: localized("Encoder"), width: 188) {
                    PopUpPicker(title: localized("Encoder"), selection: $defaults.proresEncoder,
                        labels: { $0.title }, values: ProResEncoder.allCases)
                }
                SettingsRow(title: localized("Profile"), width: 188) {
                    PopUpPicker(title: localized("Profile"), selection: $defaults.proresProfile,
                        labels: { profile in
                            profile.map { ProResEncoder.profiles[$0] } ?? localized("Auto: \(ProResEncoder.profiles[defaults.proresEncoder.defaultProfile])")
                        }, values: [nil] + ProResEncoder.profiles.indices.map(Optional.some))
                }
                Text(localized("Used for new ProRes renders. Changes apply at the next launch.")).foregroundStyle(.secondary)
            }
        }
    }
}
