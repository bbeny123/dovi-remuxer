import SwiftUI
import DoviRemuxerCore

struct RPUFixView: View {
    @Binding var options: RPUFixOptions
    let prepared: HybridPreview?
    let baseRPUAvailable: Bool
    let donorRPUAvailable: Bool
    let chooseJSON: (Bool) -> Void
    let saveJSON: (Data, String) -> Void
    let inspectL5: () -> Void
    var analysisEnabled: Binding<Bool>? = nil
    var detectL5: (() -> Void)? = nil
    var detectL5Disabled = false
    var detectingL5 = false
    var inspectL5Disabled = false
    var l5Error: String? = nil
    var resolvedL5: L5Configuration? = nil
    var resolvedL5Source: String? = nil
    var resolvedL5Warning: String? = nil
    var generationL6: L6Resolution? = nil
    var sourceCount = 1
    var showsP7 = false
    var p7Layer: String? = nil
    @State private var variableL5: (identity: String, result: Result<L5Configuration, Error>)?
    @State private var editorJSON: (identity: String, error: String?)?
    private var analysisOnly: Bool { analysisEnabled != nil }
    var body: some View {
        let enabled = analysisEnabled?.wrappedValue ?? true
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                if let analysisEnabled {
                    Toggle(localized("Analysis L5"), isOn: analysisEnabled).font(.body.weight(.semibold)).fixedSize()
                    InfoTip(text: localized("Use a separate active area for analysis. Output L5 is unchanged.")).fixedSize()
                } else {
                    Text(localized("L5")).font(.headline).fixedSize()
                    InfoTip(text: localized("Auto uses non-zero Base L5, then non-zero Donor L5, then detection. A majority result shows a warning. Unresolved L5 blocks Run.")).fixedSize()
                }
                Spacer(minLength: 0)
                if enabled {
                    if let detectL5 { Button(localized("Detect"), action: detectL5).disabled(detectL5Disabled).steadyDisabled(detectingL5) }
                    Button(localized("Inspect L5"), action: inspectL5).disabled(inspectL5Disabled)
                }
            }.frame(minHeight: 24)
            if enabled { l5Controls }
            if !analysisOnly {
                Divider()
                L6OptionsView(options: $options, prepared: prepared?.l6 ?? generationL6, baseRPUAvailable: baseRPUAvailable,
                              donorRPUAvailable: donorRPUAvailable, sourceCount: sourceCount)
                Divider()
                if showsP7 {
                    HStack(spacing: 4) {
                        // The RPU has one layer. MEL needs no permission to drop FEL from the next source.
                        Toggle(localized("Convert P7 to P8.1"), isOn: Binding(get: { options.convertP7.converts(profile: 7, layer: p7Layer) }, set: {
                            options.convertP7 = !$0 ? .off : p7Layer == "MEL" ? .mel : .all
                        })).font(.headline).fixedSize()
                        InfoTip(text: P7ConversionPicker.info)
                    }
                    Divider()
                }
                DisclosureSection(localized("Scene cuts and editor JSON"),
                                  help: localized("Editor JSON is applied first. The selected L5, L6 and scene-cut fixes take precedence.") + "\n\n"
                                    + localized("Use frame numbers after synchronization. These fields change scene-cut flags and leave video frames intact."), accessory: {
                    FileLoadButton(title: localized("Editor JSON file"), file: $options.editorFile,
                                   error: editorJSON?.identity == editorIdentity ? editorJSON?.error : nil,
                                   validating: options.editorFile != nil && editorJSON?.identity != editorIdentity,
                                   choose: { chooseJSON(false) }, saveExample: { saveJSON(RPUFixOptions.example, "dovi-editor.json") })
                }) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(localized("First frame scene cut"), isOn: $options.firstCut)
                        Toggle(localized("Remove last frame scene cut"), isOn: $options.lastCut)
                        Toggle(localized("Clear consecutive cuts at start/end"), isOn: $options.edgeCuts)
                            .help(localized("For a consecutive run touching the first or last frame, keeps its first and last scene-cut flags and clears those between them. Of two adjacent flags, keeps only the one on the first or last frame. Video frames are unchanged."))
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 10) {
                            GridRow {
                                Text(localized("Add cuts")).foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
                                AnalysisTextField(localized("e.g. 10, 25, 100"), text: $options.addCuts)
                                    .accessibilityLabel(localized("Add scene cuts"))
                            }
                            GridRow {
                                Text(localized("Clear cuts")).foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
                                AnalysisTextField(localized("e.g. 1-3, 10"), text: $options.clearCuts)
                                    .accessibilityLabel(localized("Clear scene-cut flags"))
                            }
                        }
                    }.font(.body).padding(.top, 8)
                }.font(.headline)
            }
        }
        .task(id: variableIdentity) {
            variableL5 = nil
            let identity = variableIdentity
            guard enabled, options.l5Mode == .file, let file = options.l5File else { return }
            let result = await Task.detached(priority: .utility) {
                Result { try L5Configuration.read(file) }
            }.value
            guard !Task.isCancelled else { return }
            variableL5 = (identity, result)
        }
        .task(id: editorIdentity) {
            editorJSON = nil
            guard let file = options.editorFile else { return }
            let identity = editorIdentity
            let error = await Task.detached(priority: .utility) {
                do {
                    try EditorJSON.validate(file)
                    return nil as String?
                } catch { return error.localizedDescription }
            }.value
            guard !Task.isCancelled else { return }
            editorJSON = (identity, error)
        }
    }
    private var l5Mode: Binding<L5Mode> {
        Binding(get: { options.l5Mode }, set: { options.selectL5Mode($0) })
    }
    @ViewBuilder private var l5Controls: some View {
        HStack(spacing: 8) {
            Text(localized("Source")).frame(width: 75, alignment: .leading)
            HStack(spacing: 4) {
                PopUpPicker(title: localized("L5 source"), selection: l5Mode,
                            labels: { $0 == .detection && previewL5 != nil ? localized("Detected") : $0.title },
                            values: L5Mode.allCases.filter { $0 != .keep && ($0 != .detection || options.l5Mode == .detection) && (!analysisOnly || ![.base, .donor, .auto].contains($0)) },
                            disabled: [.detection] + (baseRPUAvailable ? [] : [.base]) + (donorRPUAvailable ? [] : [.donor]))
                    .frame(minWidth: 70, maxWidth: .infinity).frame(height: 24)
                if options.l5Mode == .file {
                    FileLoadButton(title: localized("L5 JSON file"), file: $options.l5File, required: true,
                                   error: variableL5Error, validating: options.l5File != nil && variableL5?.identity != variableIdentity,
                                   choose: { chooseJSON(true) }, saveExample: {
                        if let data = try? L5Configuration.example.data() { saveJSON(data, "variable-L5.json") }
                    })
                } else if options.l5Mode != .manual {
                    if options.l5Mode == .detection, options.detectionArea != nil {
                        Button(localized("Edit")) { options.selectL5Mode(.manual) }.fixedSize()
                    }
                    HStack(spacing: 0) {
                        Button {
                            if let data = try? previewL5?.data() { saveJSON(data, "L5.json") }
                        } label: { Image(systemName: "square.and.arrow.up").frame(width: 24, height: 24) }
                        .buttonStyle(.plain).iconHover().disabled(previewL5 == nil)
                    }
                    .contentShape(Rectangle()).fastHelp(exportL5Help)
                    .accessibilityLabel(localized("Export L5 JSON"))
                }
            }
        }
        if options.l5Mode == .manual { areaFields }
        if let l5Error {
            Label(localized("L5 unresolved"), systemImage: "xmark.circle.fill").font(.caption).foregroundStyle(.red).lineLimit(1)
                .fastHelp(l5Error).accessibilityHint(l5Error)
        } else if let l5 = previewL5 {
            RPUMetadataPreview(source: previewL5Source, full: l5.rangeDescriptions.full, compact: l5.rangeDescriptions.compact,
                               warning: previewL5Warning)
        } else if [.auto, .base, .donor].contains(options.l5Mode), sourceCount > 0 {
            Text(sourceCount > 1 ? localized("Extract RPUs to preview L5 values.") : localized("Extract RPU to preview L5 values.")).font(.caption).foregroundStyle(.secondary)
        } else if options.l5Mode == .detection, sourceCount > 0 {
            Label(localized("L5 not detected"), systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).lineLimit(1)
                .fastHelp(localized("Detect or inspect L5, or set Constant."))
        }
    }
    private var variableL5Error: String? {
        guard variableL5?.identity == variableIdentity, case .failure(let error) = variableL5?.result else { return nil }
        return localized("Invalid L5 JSON") + "\n" + error.localizedDescription
    }
    private var editorIdentity: String {
        guard let file = options.editorFile else { return "" }
        return (try? FileStamp(file).key) ?? file.path
    }
    private var previewL5Source: String? {
        switch options.l5Mode {
        case .auto, .base, .donor: prepared?.l5.source ?? resolvedL5Source
        case .detection: localized("Detected")
        case .file: localized("Variable")
        case .keep, .manual: nil
        }
    }
    private var exportL5Help: String {
        let purpose = localized("Export the current L5 active area and frame ranges as JSON.")
        guard previewL5 == nil else { return purpose }
        let reason = options.l5Mode == .detection ? localized("Detect or inspect L5 first.")
            : sourceCount > 1 ? localized("Extract RPUs to make L5 available.") : localized("Extract RPU to make L5 available.")
        return purpose + "\n\n" + reason
    }
    private var previewL5Warning: String? {
        if let resolvedL5Warning { return resolvedL5Warning }
        return prepared?.l5.warning != nil || options.l5Mode == .detection && options.detectionWarning
            ? localized("Majority result — review in Inspect L5.") : nil
    }
    private var variableIdentity: String {
        guard analysisEnabled?.wrappedValue != false, options.l5Mode == .file, let file = options.l5File else { return "" }
        return (try? FileStamp(file).key) ?? file.path
    }
    private var previewL5: L5Configuration? {
        switch options.l5Mode {
        case .file:
            if variableL5?.identity == variableIdentity, case .success(let value) = variableL5?.result { return value }
            return nil
        case .detection:
            return options.detectionArea.map { L5Configuration(area: $0) } ?? prepared?.l5.configuration ?? resolvedL5
        case .auto, .base, .donor: return prepared?.l5.configuration ?? resolvedL5
        case .keep, .manual: return nil
        }
    }
    private var areaFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                areaField(localized("Top"), value: $options.area.top)
                areaField(localized("Bottom"), value: $options.area.bottom)
            }
            GridRow {
                areaField(localized("Left"), value: $options.area.left)
                areaField(localized("Right"), value: $options.area.right)
            }
        }
    }
    @ViewBuilder private func areaField(_ title: String, value: Binding<Int>) -> some View {
        Text(title).accessibilityHidden(true)
        AnalysisTextField("0", value: value)
            .accessibilityLabel(analysisOnly ? localized("Analysis L5 \(title)") : localized("L5 \(title)"))
    }
}
