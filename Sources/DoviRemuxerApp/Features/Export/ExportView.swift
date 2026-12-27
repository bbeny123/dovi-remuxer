import SwiftUI
import DoviRemuxerCore

struct ExportView: View {
    @Bindable var export: ExportModel
    @Bindable var context: RemuxModel
    @State private var showOutputs = false
    @State private var showCommands = false
    @State private var commandPreview: (request: CommandRequest, results: CommandResults)?

    private struct CommandRequest: Equatable, Sendable {
        let plans: [ExportPlan]
        let tools: Tools
    }

    private typealias CommandResults = [URL: Result<[String], Error>]

    var body: some View {
        let input = export.planningInput
        let planning = export.displayPlanning
        let statuses = export.outputJobStatuses(planning)
        var previews = planning?.previews ?? [:]
        for source in statuses.keys {
            if let plan = planning?.plans[source] { previews[source] = .success(plan) }
        }
        if export.currentPlanning == nil, let queue = export.queue {
            for (source, preview) in previews {
                if case .failure(let error) = preview, let plan = planning?.plans[source], queue.releasedOutput(error) { previews[source] = .success(plan) }
            }
        }
        return VStack(spacing: 0) {
            RememberingHSplitView(size: context.rulesColumnSize, limits: 340...480, otherMinimum: 610, trailingPane: true) {
                ScrollView { inputs(previews: previews, statuses: statuses).padding(16).frame(maxWidth: .infinity, alignment: .leading).containerRelativeFrame(export.items.isEmpty ? .vertical : []) }.frame(minWidth: 610, idealWidth: 740)
            } detail: {
                ScrollView { rules(planning, previews: previews).padding(16).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minWidth: 340, idealWidth: context.rulesColumnSize.value, maxWidth: 480)
            }
        }
        .steadyDisabled(export.submitting || export.busy && !export.readingMetadata)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in export.add(urls, context: context) }
        .onAppear { export.inherit(context, expandSingle: true) }
        .onChange(of: context.session.inputs) { export.inherit(context, expandSingle: true) }
        .onChange(of: export.busy) { if !export.busy { export.inherit(context, deferredOnly: true, expandSingle: true) } }
        .task(id: input) {
            try? await Task.sleep(for: .milliseconds(40))
            await export.refreshPreviews(input, configuration: context.configuration)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in export.planningRevision += 1 }
        .onChange(of: context.tempCleanupGeneration) { export.planningRevision += 1 }
    }
    private func inputs(previews: [URL: Result<ExportPlan, Error>], statuses: [URL: JobStatus]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SourceListHeader(selected: export.items.count(where: \.selected), count: export.items.count,
                selectAll: { value in for i in export.items.indices { export.items[i].selected = value } },
                clearDisabled: export.items.isEmpty,
                history: context.session.availableHistory(excluding: export.items.map(\.url), types: ExportPlan.inputExtensions),
                clear: { export.clear() }, add: { export.choose(context) },
                useHistory: { export.add([$0], context: context) })
            if export.items.isEmpty {
                AnalysisPlaceholder(title: export.busy ? localized("Reading sources…") : localized("Add files or folders"), symbol: "folder.badge.plus",
                                    detail: localized("Videos, HEVC, RPU, SUP or TXT/EDL."), busy: export.busy,
                                    actionTitle: localized("Add…"), action: { export.choose(context) })
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(export.items) { source in
                        ExportSourceCard(source: sourceBinding(source), options: export.options, preview: previews[source.url], jobStatus: statuses[source.url], busy: export.busy,
                                         applyFilters: { export.applyFilters(source: source.url, kind: $0) }, detect: { export.analyze([source.url], context: context) }, remove: { export.remove(source.url) })
                    }
                }
            }
        }
        .disabled(context.waitingForTools)
    }
    private func sourceBinding(_ source: ExportSource) -> Binding<ExportSource> {
        Binding(get: { export.items.first { $0.id == source.id } ?? source }, set: { value in
            if let index = export.items.firstIndex(where: { $0.id == source.id }) { export.items[index] = value }
        })
    }
    private func rules(_ planning: ExportPlanningResult?, previews: [URL: Result<ExportPlan, Error>]) -> some View {
        let allocations = planning?.allocations ?? []
        return VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    ExportRPUToggles(kinds: $export.options.kinds)
                    if export.needsFallbackFPS { fallbackFPS }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            } label: { Text(localized("RPU")).font(.subheadline.weight(.semibold)) }
            GroupBox {
                ExportHEVCToggles(kinds: $export.options.kinds, layers: $export.options.layers)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            } label: {
                HStack {
                    Text(localized("HEVC")).font(.subheadline.weight(.semibold))
                    InfoTip(text: localized("Select any combination to save separate files. Full HEVC preserves the complete stream, including EL when present. BL saves the base layer; EL requires DV P7. No video encoding."))
                }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    languages(localized("MP3"), filter: $export.options.audioLanguages, kind: .mp3, enabled: [$export.options.kinds.contains(.mp3)])
                    languages(localized("SRT"), filter: $export.options.srtLanguages, kind: .srt, enabled: [$export.options.kinds.contains(.srt)])
                    Divider()
                    let images = Binding.topsubs(.images, kinds: $export.options.kinds, output: $export.options.topsubsOutput)
                    let sup = Binding.topsubs(.sup, kinds: $export.options.kinds, output: $export.options.topsubsOutput)
                    languages(localized("PGS"), filter: $export.options.topsubsLanguages, kind: .topsubs, enabled: [images, sup])
                    topsubs(images: images, sup: sup)
                }.padding(4)
            } label: { Text(localized("Tracks")).font(.subheadline.weight(.semibold)) }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(ExportKind.png.title, isOn: $export.options.kinds.contains(.png))
                    if export.options.kinds.contains(.png) {
                        frameOption(localized("Timestamps"), help: PNGTimestampField.modeHelp) { PNGTimestampPicker(automatic: $export.automaticPictures) }
                        if !export.automaticPictures {
                            PNGTimestampField(text: $export.pictureTimes).padding(.trailing, 3)
                        }
                        frameOption(localized("Tone mapping"), help: localized("Converts HDR frames to SDR. SDR video is unchanged.") + "\n" + HDRToneMap.modesHelp) {
                            PopUpPicker(title: localized("Tone mapping"), selection: $export.options.toneMap, labels: { $0.title }, values: HDRToneMap.allCases)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            } label: { Text(localized("Frames")).font(.subheadline.weight(.semibold)) }
            Divider()
            HStack {
                Text(localized("Output")).font(.headline); Spacer()
                Toggle(localized("Subfolder"), isOn: $export.createSubfolder)
                InfoTip(text: localized("Creates a subfolder named after the movie or episode (e.g. S01E01). SRT filenames use the cleaned title. Other exports keep the full input filename.\n\nShared for this session across Remux, Export and Hybrid."))
            }
            if export.options.kinds.contains(where: \.supportsSample) {
                SampleControl(seconds: $export.options.sampleSeconds, sampleLength: $export.sampleLength,
                    tip: localized("Sample mode applies to RPU, HEVC, MP3 and topsubs. Other selected exports cover the full input."))
            }
            directory(localized("Base directory"), path: $export.outputPath, temp: false, allocations: allocations)
            directory(localized("Working directory"), path: $export.tempPath, temp: true, allocations: allocations,
                      capacityDirectory: try? export.directories.workingDirectory)
            Divider()
            previewSections(previews, planning: planning)
        }.textFieldStyle(.roundedBorder)
    }
    private func languages(_ title: String, filter: Binding<ExportLanguages>, kind: ExportKind, enabled: [Binding<Bool>]) -> some View {
        HStack(spacing: 8) {
            LanguageFilterField(title, languages: filter.languages, all: filter.all, enabled: enabled)
            applyFilter(kind)
        }
    }
    private func topsubs(images: Binding<Bool>, sup: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            ExportTopsubsToggles(images: images, sup: sup)
            Spacer(minLength: 0)
            if images.wrappedValue {
                Text(localized("Max Y"))
                TextField("600", value: $export.options.maximumY, format: .number).frame(width: 60)
                    .accessibilityLabel(localized("PGS Max Y"))
                trailingTip(localized("Y is measured in pixels from the top of the frame: smaller values are higher. Select images with Y ≤ this threshold."))
            }
        }.frame(minHeight: 24)
    }
    private func frameOption(_ title: String, help: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(title).accessibilityHidden(true)
            Spacer(minLength: 0)
            control().frame(width: 130)
            trailingTip(help)
        }
    }
    /// Shares its column with the filter checkmarks.
    private func trailingTip(_ text: String) -> some View { InfoTip(text: text).frame(width: 20).offset(x: -1) }
    private func applyFilter(_ kind: ExportKind) -> some View {
        Button { export.applyFiltersToAll(kind) } label: {
            Image(systemName: "checkmark").frame(width: 20, height: 20).contentShape(Rectangle())
        }
            .buttonStyle(.plain).iconHover().controlSize(.small).disabled(export.items.allSatisfy { $0.followsFilters(export.options, kind: kind) })
            .help(localized("Apply this filter to every source, including unchecked sources."))
            .accessibilityLabel(localized("Apply \(kind.title) filters to all sources"))
    }
    private var fallbackFPS: some View {
        HStack(spacing: 6) {
            Text(localized("FPS"))
            DraftTextField("23.976", text: $export.options.fps).frame(width: 65).accessibilityLabel(localized("Fallback FPS"))
            InfoTip(text: localized("Fallback for inputs without a frame rate, such as RPU/BIN and TXT/EDL. Video uses its detected FPS. Leave blank for 23.976 (24000/1001). EDL uses non-drop-frame timecode: 24 nominal frames at 23.976 FPS. Cuts keep original frame numbers, without shift."))
        }.fixedSize(horizontal: true, vertical: false)
    }
    private func directory(_ title: String, path: Binding<String>, temp: Bool, allocations: [DiskAllocation], capacityDirectory: URL? = nil) -> some View {
        DirectoryPathField(title: title, path: path, allocations: allocations,
            emptyDirectories: temp ? [] : export.selected.map { $0.url.deletingLastPathComponent() }, choose: { export.chooseDirectory(temp: temp) },
            placeholder: temp ? capacityDirectory?.path ?? localized("Choose a directory") : localized("Beside each source"),
            capacityDirectory: capacityDirectory)
    }
    private func previewSections(_ previews: [URL: Result<ExportPlan, Error>], planning: ExportPlanningResult?) -> some View {
        let settingsError = planning?.settingsError
        let plans = context.tools != nil || showOutputs ? export.plans(from: previews) : []
        let displayed = plans.isEmpty && showOutputs && settingsError == nil && planning == nil
            ? export.lastOutputPlans : plans
        let request = context.tools.map { CommandRequest(plans: plans.compactMap { try? $0.1.get() }, tools: $0) }
        let results = commandPreview.flatMap { $0.request == request ? $0.results : nil }
        return VStack(alignment: .leading, spacing: 16) {
            DisclosureSection(localized("Output files"), isExpanded: $showOutputs) { previewEntries(displayed, commands: false, settingsError: settingsError) }
            DisclosureGroup(isExpanded: $showCommands) {
                if showCommands { previewEntries(plans, commands: true, results: results, settingsError: settingsError).padding(.trailing, 4) }
            } label: {
                HStack(spacing: 8) {
                    Button(localized("Commands")) { showCommands.toggle() }.buttonStyle(.plain).textHover()
                    Spacer(minLength: 0).contentShape(Rectangle()).onTapGesture { showCommands.toggle() }
                    Button { if let request { Task { await copyCommands(request) } } } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).iconHover().controlSize(.small)
                        .disabled(request?.plans.contains(where: { !$0.items.isEmpty }) != true)
                        .help(localized("Copy commands for valid selected files."))
                        .accessibilityLabel(localized("Copy all Export commands"))
                }
            }
        }
        .task(id: showCommands ? request : nil) {
            guard showCommands, let request, results == nil else { return }
            let results = await readCommands(request)
            if !Task.isCancelled { commandPreview = (request, results) }
        }
    }

    private func readCommands(_ request: CommandRequest) async -> CommandResults {
        guard !request.plans.isEmpty else { return [:] }
        let runner = ToolRunner(), id = UUID()
        context.lightRunners[id] = runner; context.lightInputs[id] = request.plans.map(\.input)
        defer { context.lightRunners[id] = nil; context.lightInputs[id] = nil }
        let log: LogSink = { [context] event in Task { @MainActor in context.append(event) } }
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                var results: CommandResults = [:]
                for plan in request.plans {
                    results[plan.input] = Result {
                        try runner.checkCancellation()
                        return try plan.resolvedCommands(tools: request.tools, runner: runner, log: log)
                    }
                }
                return results
            }.value
        } onCancel: { runner.cancel() }
    }

    private func copyCommands(_ request: CommandRequest) async {
        let results = if let commandPreview, commandPreview.request == request { commandPreview.results }
            else { await readCommands(request) }
        guard !Task.isCancelled, request.tools === context.tools else { return }
        let commands = request.plans.compactMap { plan -> String? in
            guard !plan.items.isEmpty, let commands = try? results[plan.input]?.get() else { return nil }
            let title = plan.input.lastPathComponent
            return "# " + title + "\n\n" + CommandPreview(title: title, commands: commands).copyText
        }.joined(separator: "\n\n")
        guard !commands.isEmpty else { export.error = localized("No valid commands to copy."); return }
        NSPasteboard.copy(commands)
    }
    private func previewEntries(_ plans: [(URL, Result<ExportPlan, Error>)], commands: Bool, results: CommandResults? = nil, settingsError: Error?) -> some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            if let error = settingsError {
                Text(error.localizedDescription).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if commands, context.tools == nil {
                Text(localized("Check the tool paths in Settings.")).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if export.selected.isEmpty {
                Text(localized("No files selected.")).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(plans, id: \.0) { url, result in
                    VStack(alignment: .leading, spacing: 6) {
                        switch result {
                        case .success(let plan):
                            if commands {
                                switch results?[url] {
                                case .success(let values): CommandPreview(title: url.lastPathComponent, commands: values)
                                case .failure(let error):
                                    Text(url.lastPathComponent).font(.caption.bold())
                                    let cancelled = error is CancellationError
                                    Text(cancelled ? localized("Reading cancelled") : error.localizedDescription)
                                        .font(.caption).foregroundStyle(cancelled ? Color.secondary : .red).textSelection(.enabled)
                                case nil:
                                    Text(url.lastPathComponent).font(.caption.bold())
                                    DelayedActivity(active: true) { visible in
                                        if visible { ProgressView(localized("Reading command metadata…")).controlSize(.small) }
                                        else { Color.clear.frame(height: 16) }
                                    }
                                }
                            } else {
                                Text(url.lastPathComponent).font(.caption.bold())
                                ForEach(plan.outputs, id: \.self) { Text($0.path).font(.caption.monospaced()).textSelection(.enabled) }
                            }
                            ForEach(plan.skipped, id: \.self) { message in
                                Text(message).font(.caption).foregroundStyle(plan.warnings.contains(message) ? Color.orange : .secondary)
                            }
                        case .failure(let error):
                            Text(url.lastPathComponent).font(.caption.bold())
                            let status = export.items.first { $0.url == url }?.status
                            Text(error.localizedDescription).font(.caption)
                                .foregroundStyle(status == .pending || status == .reading ? Color.secondary : .red).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
    }
}
