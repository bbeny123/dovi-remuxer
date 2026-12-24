import SwiftUI
import DoviRemuxerCore

struct L6OptionsView: View {
    @Binding var options: RPUFixOptions
    var prepared: L6Resolution? = nil
    var showPreview = true
    var settingsForm = false
    var baseRPUAvailable = true
    var donorRPUAvailable = true
    var sourceCount = 1
    private var source: Binding<L6Mode?> {
        Binding(get: { options.fixL6 ? options.l6Mode : nil }, set: { mode in
            var value = options
            value.fixL6 = mode != nil
            if let mode { value.l6Mode = mode }
            options = value
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if settingsForm {
                SettingsRow(title: localized("L6"), help: help, width: 188) { picker }
            } else {
                HStack(spacing: 8) {
                    Text(localized("L6")).font(.headline).frame(width: 75, alignment: .leading)
                    HStack(spacing: 4) {
                        picker
                        InfoTip(text: help).frame(width: 24, height: 24)
                    }
                }
            }
            if options.fixL6, options.l6Mode == .constant {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        Text(localized("MDL min")).fixedSize()
                        PresetNumberField(title: localized("MDL min"), value: $options.l6.min_display_mastering_luminance, presets: [1, 50]).frame(minWidth: 70, maxWidth: .infinity).frame(height: 24)
                            .help(localized("Choose a preset or enter a custom value. MDL min uses units of 0.0001 nit: 1 = 0.0001 nit; 50 = 0.005 nit."))
                        Text(localized("MDL max")).fixedSize()
                        PresetNumberField(title: localized("MDL max"), value: $options.l6.max_display_mastering_luminance, presets: [1000, 2000, 4000, 10000]).frame(minWidth: 70, maxWidth: .infinity).frame(height: 24)
                            .help(localized("Choose a preset or enter a custom value in nits."))
                    }
                    GridRow {
                        Text(localized("MaxCLL")).fixedSize()
                        AnalysisTextField("1000", value: $options.l6.max_content_light_level).frame(minWidth: 70, maxWidth: .infinity).frame(height: 24).accessibilityLabel(localized("MaxCLL"))
                        Text(localized("MaxFALL")).fixedSize()
                        AnalysisTextField("400", value: $options.l6.max_frame_average_light_level).frame(minWidth: 70, maxWidth: .infinity).frame(height: 24).accessibilityLabel(localized("MaxFALL"))
                    }
                }
            } else if options.fixL6, showPreview {
                if let l6 = prepared?.value {
                    let full = localized("MDL min \(l6.min_display_mastering_luminance) · MDL max \(l6.max_display_mastering_luminance) · MaxCLL \(l6.max_content_light_level) · MaxFALL \(l6.max_frame_average_light_level)")
                    RPUMetadataPreview(source: prepared?.source, full: full,
                                       compact: localized("MDL \(l6.min_display_mastering_luminance)/\(l6.max_display_mastering_luminance) · CLL \(l6.max_content_light_level) · FALL \(l6.max_frame_average_light_level)"),
                                       warning: prepared?.approximate == true
                                        ? localized("Variable L6. Preview shows source values. Run uses the synchronized frames.")
                                        : prepared?.review == true ? localized("Some L6 values are estimated or incomplete. Review before running.") : nil)
                } else if sourceCount > 0 {
                    Text(sourceCount > 1 ? localized("Extract RPUs to preview L6 values.") : localized("Extract RPU to preview L6 values.")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private var help: String {
        localized("RPU Source leaves L6 unchanged. Auto tries Base L6, Donor L6, Base HDR metadata, then Donor HDR metadata; missing values use L1 as a fallback. Variable L6 uses the highest MaxCLL and MaxFALL independently. Modified L6 is constant.")
    }
    private var picker: some View {
        PopUpPicker(title: localized("L6 source"), selection: source,
                    labels: { $0?.title ?? localized("RPU Source") }, values: [nil] + L6Mode.allCases.map(Optional.some),
                    disabled: (baseRPUAvailable ? [] : [.base]) + (donorRPUAvailable ? [] : [.donor]))
            .frame(maxWidth: .infinity).frame(height: 24)
    }
}
