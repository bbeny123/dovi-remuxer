import SwiftUI
import DoviRemuxerCore

struct RemuxRulesView: View {
    @Bindable var remux: RemuxWorkspace
    let chooseDirectory: (Bool) -> Void
    var detectL5: () -> Void = {}
    var busy = false
    var cleanupGeneration = 0
    var tools: Tools?
    var display: RemuxWorkspace.DisplayPlanning?
    @State private var working: (revision: WorkingRevision, result: RemuxWorkingFileStatus)?
    private struct WorkingRevision: Equatable {
        let cleanup: Int
        let planning: Int
        let jobs: [UUID: JobStatus]
        let toolPaths: [String: URL]
    }
    private struct WorkingRequest: Equatable {
        let requests: [RemuxRequest]
        let pending: Int
        let revision: WorkingRevision
    }
    var body: some View {
        let snapshot = display ?? remux.displayPlanning
        let planning = snapshot.result
        let currentRules = snapshot.rules
        let allocations = planning?.allocations ?? []
        let workingDirectory = snapshot.workingDirectory
        let selected = remux.items.filter(\.selected)
        let plans = planning?.plans ?? [:]
        let kinds = remux.workingKinds(plans, rules: currentRules)
        let selectedPlans = selected.compactMap { plans[$0.url] }
        let requests = selectedPlans.map(\.request)
        let revision = WorkingRevision(cleanup: cleanupGeneration, planning: remux.planningRevision,
                                       jobs: snapshot.input?.jobs ?? [:], toolPaths: tools?.paths ?? [:])
        let workingRequest = WorkingRequest(requests: requests, pending: selected.count - requests.count, revision: revision)
        VStack(alignment: .leading, spacing: 16) {
            RemuxRuleControls(remux: remux, customized: Set(remux.items.flatMap(\.customRules)), busy: busy,
                canDetectL5: remux.items.contains { item in
                    item.selected && !item.customRules.contains(.l5) && item.canDetectL5(rules: currentRules)
                },
                l5Detected: remux.items.contains { !$0.customRules.contains(.l5) && $0.detectedL5Area != nil }, detectL5: detectL5).equatable()
            Divider()
            HStack {
                Text(localized("Output")).font(.headline)
                Spacer()
                Toggle(localized("Subfolder"), isOn: $remux.createSubfolder).toggleStyle(.checkbox)
                InfoTip(text: localized("Puts the output and selected external SRT copies in a subfolder named after the movie or episode (e.g. S01E01).\n\nShared for this session across Remux, Export and Hybrid."))
            }
            SampleControl(seconds: $remux.sampleSeconds, sampleLength: $remux.sampleLength)
            directory(localized("Base directory"), path: $remux.outputPath, temp: false, allocations: allocations)
            directory(localized("Working directory"), path: $remux.tempPath, temp: true, allocations: allocations, capacityDirectory: workingDirectory)
            if !kinds.isEmpty {
                let locations = remux.workingLocations(plans)
                Text(localized("Working files")).font(.headline)
                WorkingFilesView(options: $remux.workingFiles, kinds: kinds, locations: locations,
                    temp: workingDirectory,
                    pendingSources: locations.count != remux.items.filter(\.selected).count, statuses: working?.result.statuses ?? [:], allocations: allocations)
            }
        }.textFieldStyle(.roundedBorder)
            .task(id: workingRequest) {
                guard let tools, !workingRequest.requests.isEmpty else { working = nil; return }
                let previous = working?.revision == revision ? working?.result : nil
                let result = await Self.checkWorkingFiles(selectedPlans, pending: workingRequest.pending, tools: tools, previous: previous)
                if !Task.isCancelled { working = (revision, result) }
            }
    }
    @concurrent private static func checkWorkingFiles(_ plans: [RemuxPlan], pending: Int, tools: Tools,
                                                     previous: RemuxWorkingFileStatus?) async -> RemuxWorkingFileStatus {
        RemuxWorkingFileStatus(plans, pendingSources: pending, previous: previous) { try $0.cachedWorkingFiles(tools: tools) }
    }
    private func directory(_ title: String, path: Binding<String>, temp: Bool, allocations: [DiskAllocation], capacityDirectory: URL? = nil) -> some View {
        DirectoryPathField(title: title, path: path, allocations: allocations,
            emptyDirectories: temp ? [] : remux.items.filter(\.selected).map { $0.url.deletingLastPathComponent() }, choose: { chooseDirectory(temp) },
            placeholder: temp ? capacityDirectory?.path ?? localized("Choose a directory") : localized("Beside each source"), capacityDirectory: capacityDirectory)
    }
}

/// Updates only when a rule changes. The plan and the source list change with every edit and every file read.
private struct RemuxRuleControls: View, Equatable {
    let remux: RemuxWorkspace
    let customized: Set<RemuxRule>
    let busy: Bool
    let canDetectL5: Bool
    let l5Detected: Bool
    let detectL5: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.remux === b.remux && a.customized == b.customized && a.busy == b.busy && a.canDetectL5 == b.canDetectL5 && a.l5Detected == b.l5Detected
    }
    private enum L5Rule { case keep, constant, detection }
    private var l5Rule: Binding<L5Rule> {
        Binding(get: { remux.useDetectedL5 ? .detection : remux.rpu.l5 == .constant ? .constant : .keep }, set: {
            guard $0 != .detection else { return }
            remux.useDetectedL5 = false
            remux.rpu.l5 = $0 == .constant ? .constant : .keep
        })
    }
    var body: some View {
        @Bindable var remux = remux
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(localized("Shared rules")).font(.headline)
                InfoTip(text: localized("Rules update sources using automatic selection. Custom selections are preserved. The checkmark restores this rule for every source, including unchecked sources. Filenames, metadata titles and added HEVC/SRT files are preserved."))
            }
            VStack(alignment: .leading, spacing: 8) {
                ruleHeader(.container)
                Picker(localized("Container"), selection: $remux.format) {
                    Text(localized("Auto")).tag(OutputFormat.auto)
                    Text(localized("MKV")).tag(OutputFormat.mkv)
                    Text(localized("MP4")).tag(OutputFormat.mp4)
                }.pickerStyle(.segmented).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 8) {
                ruleHeader(.audio)
                languages(localized("Additional audio languages"), text: $remux.audioLanguages, all: $remux.audioAllLanguages)
            }
            VStack(alignment: .leading, spacing: 8) {
                ruleHeader(.subtitles)
                HStack(spacing: 8) {
                    Text(localized("SRT")).foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
                    languages(localized("Text subtitle languages (SRT / mov_text)"), text: $remux.srtLanguages, all: $remux.srtAllLanguages)
                }
                HStack(spacing: 8) {
                    Text(localized("PGS")).foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
                    languages(localized("PGS subtitle languages"), text: $remux.pgsLanguages, all: $remux.pgsAllLanguages)
                }
            }
            HStack {
                Toggle(localized("Nearby SRT"), isOn: $remux.autoSubtitles)
                InfoTip(text: localized("Matching external SRT files are muxed without language filtering. MP4 converts them to mov_text. Copy external SRT beside output in Settings controls separate SRT copies. Manually added SRT files remain available when Nearby SRT is off."))
            }
            HStack {
                Toggle(localized("Keep chapters"), isOn: $remux.keepChapters)
                apply(.chapters)
                Spacer()
            }
            HStack {
                Toggle(localized("Keep attachments"), isOn: $remux.keepAttachments)
                apply(.attachments)
                Spacer()
            }
            Divider()
            HStack(spacing: 6) {
                Toggle(localized("Fix RPU"), isOn: $remux.rpu.enabled).font(.headline)
                apply(.rpu, info: localized("Only active fixes inspect the original RPU from the video. Unchanged metadata skips video extraction and injection."))
                Spacer()
            }
            if remux.rpu.enabled {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 4) {
                        Text(RemuxRule.convertP7.title).fixedSize()
                        apply(.convertP7, info: P7ConversionPicker.info).frame(width: 20)
                        P7ConversionPicker(selection: $remux.rpu.convertP7)
                    }.frame(width: 223) // Ends with Detect below.
                    HStack(spacing: 4) {
                        HStack(spacing: 4) {
                            Text(localized("L5")).fixedSize()
                            apply(.l5, info: localized("Active area (black bars). Keep leaves L5 unchanged. Constant uses the same margins for every source. Detect analyses each source separately.")).frame(width: 20)
                        }.frame(width: 40, alignment: .leading)
                        Picker(localized("Shared L5 rule"), selection: l5Rule) {
                            Text(localized("Keep")).frame(width: 70, alignment: .leading).tag(L5Rule.keep)
                            Text(localized("Constant")).frame(width: 70, alignment: .leading).tag(L5Rule.constant)
                            if remux.useDetectedL5 {
                                Text(l5Detected ? localized("Detected") : localized("Detection"))
                                    .frame(width: 70, alignment: .leading).tag(L5Rule.detection).disabled(true)
                            }
                        }.labelsHidden().frame(width: 110)
                        Button(localized("Detect"), action: detectL5).controlSize(.regular).fixedSize()
                            .disabled(busy || !canDetectL5).help(localized("Analyse selected sources that use the shared L5 rule. Sources with their own L5 setting are unchanged."))
                        RemuxDetectionBadge(remux: remux)
                        Spacer(minLength: 0)
                    }
                    if !remux.useDetectedL5, remux.rpu.l5 == .constant { RemuxL5Fields(area: $remux.rpu.area) }
                    HStack(spacing: 4) {
                        HStack(spacing: 4) {
                            Text(localized("L6")).fixedSize()
                            apply(.l6, info: localized("Keep leaves L6 unchanged. Auto uses the RPU, then HDR metadata. Missing values use L1.")).frame(width: 20)
                        }.frame(width: 40, alignment: .leading)
                        Picker(localized("Shared L6 rule"), selection: $remux.rpu.fixL6) {
                            Text(localized("Keep")).frame(width: 70, alignment: .leading).tag(false)
                            Text(localized("Auto")).frame(width: 70, alignment: .leading).tag(true)
                        }.labelsHidden().frame(width: 110)
                        Spacer(minLength: 0)
                    }
                    HStack { Toggle(localized("First frame scene cut"), isOn: $remux.rpu.firstCut); apply(.firstCut); Spacer() }
                    HStack { Toggle(localized("Remove last frame scene cut"), isOn: $remux.rpu.lastCut); apply(.lastCut); Spacer() }
                    HStack { Toggle(localized("Clear consecutive cuts at start/end"), isOn: $remux.rpu.edgeCuts); apply(.edgeCuts); Spacer() }
                    HStack { Toggle(localized("Save RPU beside output"), isOn: $remux.rpu.saveRPU); apply(.saveRPU); Spacer() }
                }
            }
        }
    }
    private func languages(_ title: String, text: Binding<String>, all: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            DraftTextField(all.wrappedValue ? localized("All languages") : title,
                      text: Binding(get: { all.wrappedValue ? "" : text.wrappedValue }, set: { text.wrappedValue = $0 }))
                .disabled(all.wrappedValue).accessibilityLabel(title)
            Toggle(localized("All"), isOn: all).fixedSize().accessibilityLabel(localized("All languages: \(title)"))
        }.frame(minHeight: 24)
    }
    private func ruleHeader(_ rule: RemuxRule) -> some View {
        HStack {
            Text(rule.title).font(.subheadline.weight(.semibold))
            switch rule {
            case .container: apply(rule, info: localized("Auto: MP4 for DV 5/8 without lossless audio, bitmap subtitles or attachments; otherwise MKV."))
            case .audio: apply(rule, info: localized("Keeps the first audio track, plus the first same-language AC-3 or E-AC-3 for TrueHD. Additional languages keep all matching tracks. Track order follows the source unless edited."))
            default: apply(rule)
            }
            Spacer()
        }
    }
    /// The restore button takes the place of the row's info icon, so its help includes that text.
    @ViewBuilder private func apply(_ rule: RemuxRule, info: String? = nil) -> some View {
        if customized.contains(rule) {
            Button { remux.applyToAll(rule) } label: { Image(systemName: "checkmark").frame(width: 20, height: 20).contentShape(Rectangle()) }
                .buttonStyle(.plain).iconHover().controlSize(.small).fixedSize()
                .help([localized("Restore this rule for every source, including unchecked sources. Other edits are preserved."), info]
                    .compactMap { $0 }.joined(separator: "\n\n"))
                .accessibilityLabel(localized("Apply \(rule.title) to all sources"))
                .keepsRowHeight()
        } else if let info { InfoTip(text: info).keepsRowHeight() }
    }
}

private struct RemuxDetectionBadge: View {
    let remux: RemuxWorkspace
    var body: some View {
        let rules = remux.rules
        let analysed = remux.items.filter { $0.selected && !$0.customRules.contains(.l5) && $0.canDetectL5(rules: rules) }
        if remux.useDetectedL5, !analysed.isEmpty {
            let usable = analysed.filter { $0.detectedL5Area != nil }.count
            let consistent = analysed.filter { $0.detectedL5Area != nil && $0.l5Detection?.status == .consistent }.count
            let pending = analysed.filter { !$0.hasL5DetectionAttempt }.count
            let unresolved = analysed.count - usable - pending
            let color: Color = unresolved > 0 ? .red : consistent == analysed.count ? .green : .orange
            let rows: [(status: String, count: Int, detail: String)] = [
                (localized("Matching"), consistent, localized("All samples agree")),
                (localized("Majority"), usable - consistent, localized("Used; review in Inspect L5")),
                (localized("Unresolved"), unresolved, localized("Run is blocked")),
                (localized("Pending"), pending, localized("Analysed at Run"))
            ]
            let text = rows.map { "\($0.status): \($0.count)/\(analysed.count) — \($0.detail)" }.joined(separator: "\n")
            Image(systemName: unresolved > 0 ? "xmark.circle.fill" : consistent == analysed.count ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(color).frame(width: 16, height: 24).fastHelp(text) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        ForEach(rows.indices, id: \.self) { i in
                            GridRow {
                                Text(rows[i].status)
                                Text(verbatim: "\(rows[i].count)/\(analysed.count)").monospacedDigit().gridColumnAlignment(.trailing)
                                Text(rows[i].detail)
                            }
                        }
                    }
                }.accessibilityLabel(text)
        }
    }
}
