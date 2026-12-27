import SwiftUI
import DoviRemuxerCore

struct RemuxL5Fields: View {
    @Binding var area: ActiveArea
    var body: some View {
        HStack(spacing: 8) {
            margin(localized("Top"), value: $area.top)
            margin(localized("Bottom"), value: $area.bottom)
            margin(localized("Left"), value: $area.left)
            margin(localized("Right"), value: $area.right)
        }.fixedSize()
    }
    private func margin(_ title: String, value: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).fixedSize()
            AnalysisTextField("0", value: value).accessibilityLabel(localized("L5 \(title)"))
        }.frame(width: 65)
    }
}

struct P7ConversionPicker: View {
    static let info = localized("Removes the enhancement layer (EL) and writes DV Profile 8.1. The base layer is not re-encoded. MEL adds nothing to the picture. FEL does, so its picture data is lost and brightness can differ.\n\nOther profiles are unchanged. Dual-track sources stay Profile 7.")
    @Binding var selection: P7Conversion
    var body: some View {
        PopUpPicker(title: localized("P7 → P8.1"), selection: $selection, labels: { $0.title }, values: P7Conversion.allCases)
            .frame(maxWidth: .infinity).frame(height: 24)
    }
}

struct RemuxSourceRPUView: View {
    @Binding var source: RemuxSource
    let rules: BatchRules
    var detectingL5: URL?
    var busy = false
    let detect: () -> Void
    let chooseJSON: () -> Void
    let saveExample: () -> Void
    var inspect: () -> Void = {}
    @State private var json: (identity: String, result: Result<L5Configuration, Error>)?
    @State private var activation = 0
    private enum L5Selection: Hashable { case mode(RemuxL5Mode), detected }
    private var effective: RemuxRPUOptions { source.effectiveRPU(rules: rules) }
    private var jsonResult: Result<L5Configuration, Error>? { json?.identity == jsonIdentity ? json?.result : nil }
    private var jsonError: Error? { if case .failure(let error) = jsonResult { error } else { nil } }
    private var jsonIdentity: String {
        // The file can change in another app.
        _ = activation
        guard effective.l5 == .file, let file = effective.l5File else { return "" }
        let video = source.tracks.first { $0.kind == .video && $0.selected }
        return ((try? FileStamp(file).key) ?? file.path) + "|\(video?.width ?? 0)x\(video?.height ?? 0)"
    }
    private var l5Selection: Binding<L5Selection> {
        Binding(get: { source.usesDetectedL5(rules: rules) ? .detected : .mode(effective.l5) }, set: { choice in
            if case .mode(let mode) = choice {
                value(.l5, \.l5).wrappedValue = mode
            }
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle(localized("Fix RPU"), isOn: value(.rpu, \.enabled)).font(.headline)
                RemuxRuleResetButton(source: $source, rule: .rpu)
                Spacer()
            }
            if effective.enabled {
                HStack(spacing: 6) {
                    Text(localized("RPU offset"))
                    AnalysisTextField("0", text: Binding(get: { source.rpu.offsetText }, set: {
                        let value = $0.trimmingCharacters(in: .whitespaces)
                        if value.isEmpty { source.rpu.offset = nil }
                        else if let frames = Int(value) { source.rpu.offset = frames == 0 ? nil : frames }
                    }))
                    .frame(width: 76).disabled(rules.sampleSeconds != nil)
                    .accessibilityLabel(localized("RPU offset in frames"))
                    Text(localized("frames"))
                    InfoTip(text: localized("Shifts RPU metadata before other fixes. +2 delays a cut from frame 7 to 9. -2 moves it from 7 to 5.\n\nThe frame count stays unchanged. Edge frames are repeated without duplicating scene cuts. Frame 0 starts a scene. L5 JSON ranges use the video timeline.\n\nLeave blank or enter 0 to disable. Ignored for samples."))
                    Spacer()
                }
                .foregroundStyle(rules.sampleSeconds == nil ? Color.primary : Color.secondary)
                HStack(spacing: 6) {
                    ruleLabel(.l5)
                    // Native popup widths also depend on their menu items.
                    Picker(localized("L5"), selection: l5Selection) {
                        if source.usesDetectedL5(rules: rules) {
                            Text(source.detectedL5Area != nil ? localized("Detected") : localized("Detection"))
                                .frame(width: 70, alignment: .leading).tag(L5Selection.detected).disabled(true)
                        }
                        ForEach(RemuxL5Mode.allCases, id: \.self) { Text($0.title).frame(width: 70, alignment: .leading).tag(L5Selection.mode($0)) }
                    }.labelsHidden().frame(width: 110)
                    if effective.l5 == .file {
                        FileLoadButton(title: localized("L5 JSON file"), file: value(.l5, \.l5File), required: true,
                                       error: jsonError.map { localized("Invalid L5 JSON") + "\n" + $0.localizedDescription },
                                       validating: effective.l5File != nil && jsonResult == nil,
                                       choose: chooseJSON, saveExample: saveExample)
                    } else {
                        Button(action: detect) {
                            HStack {
                                if detectingL5 == source.url { ActivityIndicator(active: true) }
                                Text(localized("Detect"))
                            }.frame(maxWidth: .infinity)
                        }.frame(width: 110)
                            .disabled(busy || !source.canDetectL5(rules: rules))
                        detectionStatus
                    }
                    Button(localized("Inspect L5"), action: inspect).fixedSize()
                    Spacer(minLength: 0)
                }
                if effective.l5 == .file, case .success(let value) = jsonResult {
                    Text(value.rangeDescription).font(.caption).textSelection(.enabled)
                }
                if source.usesDetectedL5(rules: rules) {
                    if let area = source.detectedL5Area {
                        HStack(alignment: .bottom, spacing: 8) {
                            RemuxL5Fields(area: .constant(area)).disabled(true)
                            Button(localized("Edit")) { source.useConstantL5(area) }.controlSize(.small).fixedSize().frame(height: 24)
                                .help(localized("Copy detected values to Constant and edit them"))

                            Spacer(minLength: 0)
                        }
                    } else if !source.hasL5DetectionAttempt, !source.selectsRawHEVC {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                            Text(localized("L5 will be detected at Run. You can also use Detect.")).inlineFont(.caption1)
                        }.foregroundStyle(.orange)
                    }
                } else if effective.l5 == .constant {
                    RemuxL5Fields(area: value(.l5, \.area))
                }
                HStack(spacing: 6) {
                    ruleLabel(.l6)
                    Picker(localized("L6"), selection: value(.l6, \.fixL6)) {
                        Text(localized("Keep")).frame(width: 70, alignment: .leading).tag(false)
                        Text(localized("Auto")).frame(width: 70, alignment: .leading).tag(true)
                    }.labelsHidden().frame(width: 110)
                    Spacer(minLength: 0)
                }
                // The file has one known layer, so its rule is a plain yes or no.
                if let video = source.tracks.first(where: { $0.kind == .video && $0.selected }), video.dvProfile == 7 {
                    HStack {
                        Toggle(RemuxRule.convertP7.title, isOn: Binding(get: { effective.converts(video) }, set: {
                            source.setRPU(.convertP7, \.convertP7, to: $0 ? .all : .off, rules: rules)
                        }))
                        RemuxRuleResetButton(source: $source, rule: .convertP7, info: P7ConversionPicker.info)
                        if effective.converts(video), video.enhancementLayer != "MEL" {
                            Label(localized("FEL picture data will be lost."), systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Spacer(minLength: 0)
                    }
                }
                option(.firstCut, \.firstCut)
                option(.lastCut, \.lastCut)
                option(.edgeCuts, \.edgeCuts)
                option(.saveRPU, \.saveRPU)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in activation += 1 }
        .task(id: jsonIdentity) {
            json = nil
            guard effective.l5 == .file, let file = effective.l5File else { return }
            let identity = jsonIdentity
            let video = source.tracks.first { $0.kind == .video && $0.selected }
            let result = await Task.detached(priority: .utility) {
                Result { try L5Configuration.read(file, width: video?.width, height: video?.height) }
            }.value
            guard !Task.isCancelled else { return }
            json = (identity, result)
        }
    }
    @ViewBuilder private var detectionStatus: some View {
        if source.usesDetectedL5(rules: rules), source.hasL5DetectionAttempt {
            let consistent = source.l5Detection?.status == .consistent
            let usable = source.detectedL5Area != nil
            let text = source.l5DetectionFailure ?? (consistent ? localized("All samples agree. This L5 will be used.")
                : localized("More than half of all samples agree. This L5 will be used, but inspect the samples before remuxing."))
            Image(systemName: consistent ? "checkmark.circle.fill" : usable ? "exclamationmark.triangle.fill" : "xmark.circle.fill")
                .foregroundStyle(consistent ? Color.green : usable ? .orange : .red)
                .fastHelp(text).accessibilityLabel(text)
        }
    }
    private func value<T>(_ rule: RemuxRule, _ path: WritableKeyPath<RemuxRPUOptions, T>) -> Binding<T> {
        Binding(get: { effective[keyPath: path] }, set: { updated in
            source.setRPU(rule, path, to: updated, rules: rules)
        })
    }
    private func option(_ rule: RemuxRule, _ path: WritableKeyPath<RemuxRPUOptions, Bool>) -> some View {
        HStack {
            Toggle(rule.title, isOn: value(rule, path))
            RemuxRuleResetButton(source: $source, rule: rule)
            Spacer()
        }
    }
    private func ruleLabel(_ rule: RemuxRule) -> some View {
        HStack(spacing: 4) {
            Text(rule == .l5 ? localized("L5") : localized("L6"))
            RemuxRuleResetButton(source: $source, rule: rule, info: rule == .l5
                ? localized("Active area (black bars). Keep leaves L5 unchanged. Constant uses fixed margins. JSON file sets L5 per frame range. Detect analyses this source.")
                : localized("Keep leaves L6 unchanged. Auto uses the RPU, then HDR metadata. Missing values use L1.")).frame(width: 20)
        }.frame(width: 40, alignment: .leading)
    }
}
