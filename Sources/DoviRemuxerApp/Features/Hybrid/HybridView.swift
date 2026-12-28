import SwiftUI
import DoviRemuxerCore

struct HybridView: View {
    @Bindable var hybrid: HybridModel
    let context: RemuxModel
    let queue: JobQueue
    // A preview read again after an edit usually ends before the change would be noticed.
    @State private var heldPreview = HeldValue<(preview: HybridPreview?, generation: GeneratePrepared?)>()
    @State private var heldStates = HeldValue<[URL: RPUAvailability]>()
    @State private var heldStatuses = HeldValue<[WorkingFileKind: WorkingFileStatus]>()
    @State private var l5Review: (inspection: L5Inspection, analysis: Bool)?
    var body: some View {
        let availability = hybrid.rpuAvailabilityRequest(context)
        let requests = availability?.scope.sources ?? []
        let currentStates = hybrid.visibleRPUAvailability(availability, queue: queue)
        let states = heldStates(currentStates.isEmpty ? nil : currentStates) ?? [:]
        let sources = [hybrid.base, hybrid.donor], recipe = sources.map { $0?.path ?? "" } + [hybrid.operation.rawValue]
        let shown = heldPreview(hybrid.prepared == nil && hybrid.generationPrepared == nil ? nil : (hybrid.prepared, hybrid.generationPrepared), for: recipe)
        let statuses = heldStatuses(hybrid.workingFolder == nil ? nil : hybrid.workingStatuses, for: recipe) ?? hybrid.workingStatuses
        let planning = hybrid.displayPlanning
        let allocations = planning.allocations
        let kinds = hybrid.workingKinds
        let workingDirectory = try? hybrid.directories.workingDirectory
        let outputDirectory = try? planning.files.get().first?.deletingLastPathComponent()
        VStack(spacing: 0) {
            HStack {
                source(localized("Base"), url: hybrid.base, side: 0, request: requests.first { $0.source == hybrid.base }, state: hybrid.base.flatMap { states[$0] })
                VStack(spacing: 8) {
                    Button { hybrid.swap(context) } label: { Image(systemName: "arrow.left.arrow.right").frame(width: 24, height: 20) }
                        .iconHover().disabled(!hybrid.canSwap)
                        .accessibilityLabel(localized("Swap Base and Donor")).help(localized("Swap Base and Donor"))
                    Button { hybrid.extractRPU(context: context, queue: queue) } label: { Image(systemName: "tray.and.arrow.down").frame(width: 24, height: 20) }
                        .iconHover().disabled(!states.values.contains(.missing)).steadyDisabled(hybrid.busy)
                        .accessibilityLabel(localized("Extract RPUs"))
                        .help(localized("Extract missing RPU for Base and Donor. Auto sync and Generate may need the full RPU even in Sample mode."))
                }.buttonStyle(.plain).font(.title3)
                source(localized("Donor"), url: hybrid.donor, side: 1, request: requests.first { $0.source == hybrid.donor }, state: hybrid.donor.flatMap { states[$0] })
            }.padding(.horizontal, 16).padding(.vertical, 12).steadyDisabled(!hybrid.canEditSources)
            HStack(spacing: 0) {
                ScrollView { VStack(alignment: .leading, spacing: 16) {
                    operation
                    // Recipe controls also locate downstream checkpoints that need no analysis tools.
                    if hybrid.operation.generates { HybridGenerateOptionsView(hybrid: hybrid, context: context, inspectL5: inspectL5) }
                    if hybrid.donorRPUTimingNeeded {
                        donorTiming(forTracks: false, shown: shown)
                        Divider()
                    }
                    RPUFixView(options: $hybrid.options.fix, prepared: shown?.preview,
                               baseRPUAvailable: hybrid.baseRPUAvailable, donorRPUAvailable: hybrid.donorRPUAvailable,
                               chooseJSON: { hybrid.chooseJSON(l5: $0) }, saveJSON: { hybrid.saveJSON($0, name: $1) }, inspectL5: { inspectL5(false) }, detectL5: { hybrid.detectL5(analysis: false, context: context) }, detectL5Disabled: hybrid.base == nil || hybrid.detecting, detectingL5: hybrid.analyzing, inspectL5Disabled: hybrid.base == nil, l5Error: hybrid.l5Error(analysis: false), resolvedL5: shown?.generation?.outputL5, resolvedL5Source: shown?.generation?.outputL5Source,
                               resolvedL5Warning: shown?.generation?.outputL5Warning,
                               generationL6: shown?.generation?.l6,
                               sourceCount: shown?.generation?.l6NeedsL1 == true ? 0 : [hybrid.base, hybrid.donor].compactMap { $0 }.count,
                               showsP7: hybrid.outputRPUVideo?.dvProfile == 7 || shown?.preview?.summary.profile == 7,
                               p7Layer: hybrid.outputRPUVideo?.enhancementLayer ?? shown?.preview?.summary.enhancementLayer).disabled(hybrid.rpuSource == nil)
                }.padding([.horizontal, .bottom], 20).padding(.top, 8).steadyDisabled(hybrid.busy) }.frame(width: 340)
                Divider()
                ScrollView { VStack(alignment: .leading, spacing: 16) {
                    output(shown)
                    if [.mkv, .mp4].contains(hybrid.resolvedOutput) {
                        DisclosureGroup(isExpanded: $hybrid.tracksExpanded) {
                            if hybrid.tracksExpanded { HybridTracksView(hybrid: hybrid, session: context.session).padding(.top, 8) }
                        } label: {
                            HStack(spacing: 6) {
                                Button { hybrid.tracksExpanded.toggle() } label: { Text(localized("Tracks")).font(.headline) }
                                    .buttonStyle(.plain).textHover()
                                HybridOutputResetButton(hybrid: hybrid, section: .tracks)
                                if let warning = hybrid.donorFPSWarning {
                                    WarningIcon(text: warning)
                                }
                                Spacer(minLength: 0)
                                if hybrid.donorTimingNeeded && !hybrid.donorRPUTimingNeeded {
                                    donorTiming(forTracks: true, shown: shown).fixedSize(horizontal: true, vertical: false)
                                }
                                if hybrid.hasDonorTracks {
                                    if hybrid.donorTimingNeeded && !hybrid.donorRPUTimingNeeded {
                                        Text("·").foregroundStyle(.tertiary).accessibilityHidden(true).padding(.horizontal, 4)
                                    }
                                    Toggle(localized("Show Donor"), isOn: $hybrid.showDonor).fixedSize()
                                        .help(localized("Show Donor audio, subtitles and attachments. Turning this off preserves your selections but excludes them from output."))
                                }
                            }.frame(minHeight: 24)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(localized("Output naming")).font(.headline)
                        HybridOutputResetButton(hybrid: hybrid, section: .naming)
                        Spacer(minLength: 0)
                        Toggle(localized("Subfolder"), isOn: $hybrid.createSubfolder).fixedSize()
                        InfoTip(text: localized("Creates a subfolder under the base directory, named after the title or episode (e.g. S01E01).\n\nShared for this session across Remux, Export and Hybrid.")).fixedSize()
                    }.frame(minHeight: 24)
                    OutputLocationView(options: $hybrid.options.remux, outputPath: $hybrid.outputPath, tempPath: $hybrid.tempPath,
                        chooseDirectory: { hybrid.chooseDirectory(temp: $0) }, outputDirectory: outputDirectory, workingDirectory: workingDirectory,
                        derivedName: derivedName(planning), allocations: allocations)
                    if let base = hybrid.base, !kinds.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(localized("Working files")).font(.headline)
                                HybridOutputResetButton(hybrid: hybrid, section: .workingFiles)
                                Spacer(minLength: 0)
                            }.frame(minHeight: 20)
                            WorkingFilesView(options: $hybrid.options.remux.workingFiles, kinds: kinds,
                                             locations: [(base, outputDirectory)],
                                             temp: workingDirectory,
                                             statuses: statuses, allocations: allocations)
                        }
                    }
                    DisclosureSection(localized("Output files")) {
                        if hybrid.base != nil {
                            switch planning.files {
                            case .success(let files): ForEach(files, id: \.self) { Text($0.path).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            case .failure(let error): Text(error.localizedDescription).font(.caption).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    DisclosureSection(localized("Commands")) {
                        if let error = planning.validationError {
                            Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(localized("The log shows the exact dovi_tool and muxing commands once RPU is prepared. Select Extract RPUs to preview metadata first."))
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.padding([.horizontal, .bottom], 20).padding(.top, 8).steadyDisabled(hybrid.busy) }.frame(minWidth: 610, idealWidth: 740)
            }
        }.onAppear { hybrid.inherit(context) }
        .task(id: availability) { await hybrid.refreshRPUAvailability(availability, context: context) }
        .task(id: hybrid.refreshIdentity(context)) {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            await hybrid.refresh(context: context)
        }
        .task(id: hybrid.options.remux.filename) {
            // Retry if an invalid destination prevented the initial preview.
            guard hybrid.lastAutomaticKey == nil else { return }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            if hybrid.lastAutomaticKey == nil { await hybrid.refresh(context: context) }
        }
        .task(id: context.exportedFELLayersRevision) {
            if !hybrid.folderChanged, hybrid.workingKinds.contains(.felLayers) { await hybrid.refreshWorkingFiles(context: context) }
        }
        .onChange(of: hybrid.busy) { if !hybrid.busy { Task { await hybrid.refresh(context: context) } } }
        .onChange(of: hybrid.analyzing) { if !hybrid.analyzing { Task { await hybrid.refresh(context: context) } } }
        .contentShape(Rectangle()).dropDestination(for: URL.self) { urls, _ in hybrid.drop(urls, context: context) }
        .sheet(isPresented: Binding(get: { l5Review != nil }, set: { if !$0 { l5Review = nil } })) {
            if let review = l5Review {
                L5InspectionView(inspection: review.inspection, context: context) { area in
                    if hybrid.base == review.inspection.video { hybrid.setL5(area, analysis: review.analysis) }
                    l5Review = nil
                }
            }
        }
    }
    private func inspectL5(_ analysis: Bool) {
        guard let base = hybrid.base else { return }
        guard InfoModel.videoTypes.contains(base.pathExtension.lowercased()) else {
            hybrid.error = localized("L5 inspection requires a video source."); return
        }
        do {
            let inspection = L5Inspection(video: base, temp: try hybrid.directories.workingDirectory,
                result: hybrid.l5Detection, detectionStamp: hybrid.l5DetectionStamp)
            l5Review = (inspection, analysis)
        } catch { hybrid.error = error.localizedDescription }
    }
    private func source(_ title: String, url: URL?, side: Int, request: RPUExtractionRequest?, state: RPUAvailability?) -> some View {
        AnalysisSourceField(title: title, url: url, session: context.session, types: side == 0 ? HybridModel.inputTypes : HybridPlan.donorTypes,
                            choose: { hybrid.choose(side: side, context: context) }, set: { value in
                                if side == 0 { hybrid.setBase(value, context: context) }
                                else { hybrid.setDonor(value, context: context) }
                            },
                            dropInputs: { hybrid.drop($0, context: context, asDonor: side == 1) },
                            automatic: side == 0 ? hybrid.baseChoice.isAutomatic : nil,
                            useAutomatic: { hybrid.useAutomaticBase(context) },
                            rpuState: state, sampleFrames: request?.sample?.frames,
                            extractRPU: hybrid.busy ? nil : { hybrid.extractRPU(side: side, context: context, queue: queue) },
                            unavailable: url == nil ? (side == 0 ? hybrid.donor : hybrid.base) : nil,
                            issue: url.flatMap { hybrid.sourceIssues[$0] },
                            metadataStatus: url.flatMap { context.analysis.reads[$0]?.status },
                            retryMetadata: hybrid.busy ? nil : { if let url { hybrid.detect(context, source: url) } })
    }
    private var operation: some View {
        let selectorMinimumWidth: CGFloat = 200
        return VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text(localized("RPU source")).font(.headline).frame(width: 75, height: 24, alignment: .leading)
                    SegmentedPicker(title: localized("RPU source"), selection: Binding(get: { hybrid.rpuSource }, set: { hybrid.setRPUSource($0) }),
                                    labels: \.title, disabled: HybridRPUSource.allCases.filter {
                                        $0 == .donor && !hybrid.donorRPUAvailable || $0 == .base && !hybrid.baseRPUAvailable
                                    })
                        .frame(minWidth: selectorMinimumWidth, maxWidth: .infinity)
                }
                if let source = hybrid.rpuSource, source != .base {
                    HStack(spacing: 8) {
                        Text(localized("Method")).frame(width: 75, height: 24, alignment: .leading)
                        SegmentedPicker(title: localized("Method"), selection: Binding(get: { Optional(hybrid.operation.method) }, set: {
                            if let method = $0 { hybrid.setMethod(method) }
                        }), labels: \.title, disabled: hybrid.baseRPUState == .absent ? [.transfer] : [])
                            .frame(minWidth: selectorMinimumWidth, maxWidth: .infinity)
                    }
                    if hybrid.operation.method == .transfer {
                        if source == .donor {
                            HStack(spacing: 8) {
                                Text(localized("Levels")).frame(width: 75, height: 24, alignment: .leading)
                                HStack(spacing: 4) {
                                    PopUpPicker(title: localized("Levels"), selection: Binding(get: { hybrid.levelPreset }, set: { hybrid.setLevelPreset($0) }), labels: \.title, values: Array(HybridLevelPreset.allCases))
                                    InfoTip(text: hybrid.levelPreset == .generated
                                        ? localized("Includes L1/L2 from generated analysis while preserving Base reconstruction metadata. Particularly useful with a FEL Base.")
                                        : localized("Without L1/L2 transfer, Base and Donor must have compatible L1/L2. Compare them in Plots; similar plots alone do not prove full RPU compatibility."))
                                        .frame(width: 24, height: 24)
                                }.frame(minWidth: selectorMinimumWidth, maxWidth: .infinity).frame(height: 24)
                            }
                        }
                        HStack(spacing: 8) {
                            Color.clear.frame(width: 75, height: 24)
                            Group {
                                if source == .donor && hybrid.levelPreset == .custom {
                                    AnalysisTextField(localized("Levels"), text: $hybrid.levelsText)
                                } else {
                                    Text(source == .generate ? HybridOptions.generatedLevels.map(String.init).joined(separator: ", ") : hybrid.levelsText)
                                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                                        .padding(.leading, 12).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.frame(minWidth: selectorMinimumWidth, maxWidth: .infinity).frame(height: 24)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
    }
    private func donorTiming(forTracks: Bool, shown: (preview: HybridPreview?, generation: GeneratePrepared?)?) -> some View {
        let shift = shown?.generation?.donorShift ?? hybrid.detectedShift ?? shown?.preview?.automaticShift
        let placeholder = shift.map { localized("Auto: \($0)") } ?? localized("Auto")
        let purpose = forTracks
            ? localized("Aligns Donor audio, subtitles and chapters with Base.")
            : localized("Aligns Donor RPU metadata with Base. The same shift also applies to selected Donor audio, subtitles and chapters.")
        return HStack(spacing: forTracks ? 6 : 8) {
            Text(localized("Donor shift")).font(.headline).fixedSize()
                .frame(width: forTracks ? nil : 75, alignment: .leading)
            AnalysisTextField(placeholder, text: Binding(get: { hybrid.shiftText }, set: { hybrid.setShiftText($0, session: context.session) }))
                .frame(width: 80).accessibilityLabel(localized("Donor shift in frames"))
            InfoTip(text: purpose + "\n\n" + localized("Base frame N matches Donor frame N + shift. Leave blank for Auto or enter 0 when aligned.\n\nDetect needs full Base RPU. It uses existing full Donor RPU or a short sample. Full detect and Generate with Donor cuts extract full Donor RPU if needed."), warning: hybrid.shiftWarning).frame(width: forTracks ? 20 : 12, height: 24)
                .padding(.leading, forTracks ? 0 : -2)
            if !forTracks { Spacer(minLength: 0) }
            Menu {
                Button(localized("Full detect")) { hybrid.calculateShift(full: true, context: context, queue: queue) }
            } label: {
                Text(localized("Detect"))
            } primaryAction: {
                hybrid.calculateShift(full: hybrid.donorRPUTimingNeeded && !hybrid.operation.generates, context: context, queue: queue)
            }.fixedSize().steadyDisabled(hybrid.analyzing)
        }
    }
    private func output(_ shown: (preview: HybridPreview?, generation: GeneratePrepared?)?) -> some View {
        let prepared = shown?.preview
        let showFPS = hybrid.base != nil && (hybrid.asset?.tracks.video?.frameRate.flatMap({ try? MediaTime.fps($0) }) == nil || !hybrid.options.fps.isEmpty)
        let baseProfile = prepared?.baseProfile ?? shown?.generation?.summary?.profile ?? hybrid.asset?.tracks.video?.dvProfile
        let replacesFEL = hybrid.operation.method == .replace && hybrid.rpuSource != nil && hybrid.rpuSource != .base && baseProfile == 7
        let donorProfile = hybrid.donorAsset?.tracks.video?.dvProfile
        let removesEL = hybrid.resolvedOutput != .rpu && (prepared?.losesEL == true
            || prepared == nil && baseProfile == 7 && hybrid.rpuSource != nil && hybrid.options.fix.convertP7.converts(hybrid.outputRPUVideo)
            || prepared == nil && replacesFEL && (hybrid.rpuSource == .generate || donorProfile != nil && donorProfile != 7))
        let reviewEL = hybrid.resolvedOutput != .rpu && replacesFEL && !removesEL
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(localized("Output")).font(.headline)
                SegmentedPicker(title: localized("Type"), selection: Binding(get: { Optional(hybrid.options.output) }, set: {
                    if let output = $0 { hybrid.options.output = output }
                }), labels: \.title).fixedSize()
                Spacer(minLength: 0)
                if !hybrid.operation.generates {
                    SampleControl(seconds: $hybrid.options.remux.sampleSeconds, sampleLength: $hybrid.sampleLength,
                        tip: localized("The preview estimates the frame count. Video samples may end early to preserve frame order. Auto sync may need the full RPU.")).fixedSize()
                }
            }.frame(minHeight: 24)
            if removesEL || reviewEL || prepared != nil || showFPS {
                HStack(spacing: 8) {
                    if removesEL {
                        Label(localized("EL will be removed"), systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.orange).lineLimit(1)
                            .fastHelp(localized("Base is Profile 7, but the output RPU uses a different profile. Video output keeps the base layer and removes the enhancement layer (FEL/MEL)."))
                    } else if reviewEL {
                        Label(localized("Check EL compatibility"), systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.orange).lineLimit(1)
                            .fastHelp(localized("Replacing with Profile 8 removes EL (FEL/MEL). Profile 7 can preserve EL, but its reconstruction metadata must match Base. Transfer levels keeps Base reconstruction metadata."))
                    } else if let prepared {
                        Text(prepared.profileName + " · " + hybrid.outputFrameCount(prepared.frames))
                            .font(.headline).foregroundStyle(.purple)
                    } else {
                        Text(localized("Output RPU metadata is not available yet.")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if showFPS {
                        HStack(spacing: 6) {
                            Text(localized("FPS"))
                            AnalysisTextField("23.976", text: $hybrid.options.fps).frame(width: 90).accessibilityLabel(localized("FPS"))
                                .disabled(hybrid.operation.generates && hybrid.selectedProRes != nil)
                            InfoTip(text: localized("Used for frame timing, synchronization and output timestamps. Leave blank to use detected source FPS, or 23.976 (24000/1001) when unavailable. Accepts decimals or fractions, such as 25 or 24000/1001."))
                        }.fixedSize()
                    }
                }.frame(minHeight: 24)
            }
        }
    }
    private func derivedName(_ planning: HybridModel.DisplayPlanning) -> String? {
        guard ![.mkv, .mp4].contains(hybrid.resolvedOutput) else { return nil }
        return try? planning.files.get().first?.lastPathComponent
    }
}
