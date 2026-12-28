import SwiftUI
import DoviRemuxerCore

struct RPUComparisonView: View {
    @Bindable var info: InfoModel
    @Bindable var context: RemuxModel
    let queue: JobQueue
    private var displayedSources: [URL] {
        guard let base = info.comparisonBase else { return info.comparisonSources }
        return [base] + info.comparisonSources.filter { $0 != base }
    }

    var body: some View {
        let request = info.rpuAvailabilityRequest(context)
        let availability = info.visibleRPUAvailability(request, queue: queue)
        VStack(spacing: 12) {
            comparisonHeader
            comparisonColumns(availability)
        }
        .padding(16)
        .onAppear { info.inherit(context.session) }
        .task(id: request) { await info.refreshRPUAvailability(request, context: context) }
        .task(id: info.automaticReadTrigger(context)) {
            try? await Task.sleep(for: .milliseconds(40))
            // The task can be cancelled after the sleep ends. A cancelled refresh would block the next one.
            guard !Task.isCancelled else { return }
            info.refresh(context: context, queue: queue)
        }
        .onChange(of: info.scanning) { if !info.scanning { info.refresh(context: context, queue: queue) } }
        .onChange(of: info.busy) { if !info.busy { info.refresh(context: context, queue: queue) } }
        .dropDestination(for: URL.self) { urls, _ in info.acceptDrop(urls, session: context.session) }
    }

    private func comparisonColumns(_ availability: [URL: RPUAvailability]) -> some View {
        let comparedSource = info.analysisInputs.dropFirst().first
        let reference = info.comparisonReference.flatMap { source in
            availability[source] == .available ? info.loadedComparisonItem(source) : nil
        }
        return RememberingHSplitView(size: info.sourceColumnSize, limits: 355...440, otherMinimum: 520) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(localized("Sources")).font(.title3.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    SourceClearButton(disabled: info.comparisonSources.isEmpty) { info.clearSources(context.session) }
                    SourceAddButton(sources: context.session.availableHistory(excluding: info.comparisonSources, types: InfoModel.types),
                                    browse: { info.chooseComparisonInputs(context.session) },
                                    choose: { _ = info.acceptDrop([$0], session: context.session) })
                        .steadyDisabled(info.scanning)
                    if info.originals {
                        InfoExtractionControls(info: info, context: context, queue: queue, availability: availability, aboveList: true)
                            .disabled(info.processing)
                    } else {
                        Button(localized("Process RPUs")) { info.processRPUs(context: context, queue: queue) }
                            .disabled(info.processing || info.comparisonSources.isEmpty || context.tools == nil)
                            .help(context.tools == nil ? localized("Check the tool paths in Settings.")
                                  : localized("Extract missing RPU and prepare all sources: shift, normalization, injection and checksums. Jobs run sequentially."))
                    }
                }.font(.callout).controlSize(.small).frame(height: 28)
                injectControls.disabled(info.originals)
                if info.comparisonSources.isEmpty {
                    AnalysisPlaceholder(title: info.scanning ? localized("Reading sources…") : localized("Add files or folders"), symbol: "folder.badge.plus",
                        detail: localized("Drop videos, HEVC or RPU."), busy: info.scanning,
                        actionTitle: localized("Add…"), action: { info.chooseComparisonInputs(context.session) })
                        .padding(.bottom, 36) // Offsets the inject controls, to align with the results placeholder.
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(displayedSources, id: \.self) { source in
                                sourceRow(source, state: availability[source], reference: reference, isCompared: source == comparedSource)
                            }
                        }
                    }
                }
            }
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } detail: {
            InfoResultsView(info: info, context: context, queue: queue, availability: availability)
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var comparisonHeader: some View {
        Picker(localized("RPU Compare tab"), selection: $info.tab) {
            ForEach([InfoTab.levels, .information, .plots, .cuts], id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.large)
        .font(.system(size: 14, weight: .medium))
        .frame(width: 370).frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            HStack(spacing: 8) {
                Toggle(localized("Original RPU"), isOn: $info.originals).toggleStyle(.checkbox)
                    .help(localized("Show original RPU without shift, injection, trimming or normalization. Checksums also use the originals."))
                Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                FrameTrimControl(help: localized("Remove this many frames from both ends of normalized RPU copies. Applies to their reports, plots, cuts and levels. Original RPU is unchanged.")) {
                    AnalysisTextField("100", value: $info.comparisonTrim).accessibilityLabel(localized("RPU comparison trim"))
                }.disabled(info.originals)
            }.fixedSize().font(.callout).controlSize(.small)
        }
        .overlay(alignment: .trailing) {
            SampleControl(seconds: $info.sampleSeconds, sampleLength: $info.sampleLength,
                          tip: localized("Limit RPU extraction, reports, frames, plots, cuts and levels to the selected duration from the start."))
                .fixedSize().font(.callout).controlSize(.small)
        }
    }
    private var injectControls: some View {
        HStack(spacing: 6) {
            Button(localized("Inject"), systemImage: info.allComparisonInjected ? "checkmark.square.fill" : "square") {
                info.toggleAllComparisonInject()
            }.disabled(info.comparisonSources.count < 2)
                .help(localized("Select or deselect Inject for all sources except the working base."))
                .accessibilityValue(info.allComparisonInjected ? localized("All selected") : localized("Not all selected"))
            Picker(localized("Inject"), selection: $info.injectPreset) {
                ForEach(RPUInjectPreset.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().fixedSize()
                .help(localized("CM 4.0 uses levels 1, 2, 3, 8, 9 and 10. CM 2.9 uses 1 and 2. Both can include L4."))
            if info.injectPreset == .custom {
                AnalysisTextField("1,2,3,8,9,10", text: $info.customInjectLevels).frame(minWidth: 90, maxWidth: .infinity)
                    .accessibilityLabel(localized("Custom injection levels"))
                    .help(localized("Supported levels are 1, 2, 3, 4, 8, 9, 10, 11, 254 and 255."))
            } else {
                Toggle(isOn: $info.injectL4) {
                    Text(localized("+ L4")).inlineFont(.caption1)
                }.toggleStyle(.checkbox).fixedSize()
            }
            InfoTip(text: localized("Compares copies aligned to the Base, trimmed and normalized for L5/L6.\n\nInject transfers selected levels into a separate Base copy for each source. Missing blocks keep Base metadata. L2/L8/L10 replace matching targets. Matching checksums confirm identical processed copies."))
            if info.injectPreset != .custom { Spacer(minLength: 0) }
        }.controlSize(.small).font(.callout).frame(minHeight: 24)
    }
    private func sourceRow(_ source: URL, state: RPUAvailability?, reference: RPUComparisonItem?, isCompared: Bool) -> some View {
        let isBase = source == info.comparisonBase
        let isReference = source == info.comparisonReference
        let rpuAvailable = state == .available
        let badgeWidth: CGFloat = 52
        let item = info.loadedComparisonItem(source)
        let showsControls = !isBase && !info.originals
        let status: (title: String, detail: String, color: Color)?
        if rpuAvailable, let item, let reference {
            if info.tab == .levels, let error = info.levelErrors[source] {
                status = (localized("Error"), error, .red)
            } else if isReference { status = (localized("Ref"), localized("Comparison reference"), .accentColor) }
            else if info.tab == .levels {
                let number = info.selectedLevel
                let prefix = "L\(number) · "
                if let a = info.levelExports[reference.source]?[number], let b = info.levelExports[source]?[number] {
                    switch a.match(b) {
                    case .same: status = (localized("Match"), prefix + localized("Matches reference"), .green)
                    case .different: status = (localized("Diff"), prefix + localized("Differs from reference"), .orange)
                    case .absent: status = (localized("N/A"), prefix + localized("Absent from both RPUs"), .secondary)
                    }
                } else { status = nil }
            } else if item.checksum == reference.checksum { status = (localized("Match"), localized("Matches reference"), .green) }
            else { status = (localized("Diff"), localized("Differs from reference"), .orange) }
        } else { status = nil }
        let badges = HStack(spacing: 8) {
            if let item, let status {
                let scope = info.originals ? localized("Original RPU") : item.injected
                    ? localized("Processed RPU after injection into Base")
                    : localized("Processed RPU after synchronization, trimming and L5/L6 normalization")
                SourceBadge(status.title, color: status.color, width: badgeWidth)
                    .fastHelp("\(status.detail)\n\(scope)\nRPU SHA-256: \(item.checksum)") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(status.detail)
                            Text(scope).foregroundStyle(.secondary)
                            Text("RPU SHA-256").font(.caption).foregroundStyle(.secondary)
                            Text(item.checksum).font(.caption.monospaced()).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .contextMenu {
                        Button(localized("Copy SHA-256")) {
                            NSPasteboard.copy(item.checksum)
                        }
                    }
            } else {
                if isReference {
                    SourceBadge(localized("Ref"), color: .accentColor, width: rpuAvailable ? badgeWidth : nil)
                        .fastHelp(rpuAvailable ? localized("Comparison reference · RPU available, waiting for comparison")
                                  : localized("Comparison reference"))
                }
                if !isReference || !rpuAvailable {
                    RPUAvailabilityBadge(state: state, sampleSeconds: info.sampleSeconds,
                                         extract: { info.extractRPU([source], context: context, queue: queue) }, width: badgeWidth)
                }
            }
        }
        func select() {
            info.selectComparisonSource(source)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { info.selectComparisonSource(source, asReference: true) } label: {
                    Image(systemName: isReference ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16)).frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(isReference ? Color.accentColor : .secondary)
                .accessibilityLabel(localized("Comparison reference: \(source.lastPathComponent)"))
                .accessibilityValue(isReference ? localized("Selected") : localized("Not selected"))
                .help(localized("Checksum reference and left side of the diff. Changing it does not change the working base, shifts or prepared RPU. Click another source card to select the right side."))
                Group {
                    if isReference {
                        Text(source.lastPathComponent)
                    } else {
                        SourceSelectionButton(selected: isCompared, select: select) {
                            Text(source.lastPathComponent).frame(maxWidth: .infinity, alignment: .leading)
                        }.textHover()
                            .accessibilityValue(isCompared ? localized("Selected") : localized("Not selected"))
                    }
                }
                .font(.callout.weight(.semibold)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading).foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading).help(source.path)
                HStack(spacing: 3) {
                    badges
                    HStack(spacing: 0) {
                        Button { if !isBase { info.setComparisonBase(source) } } label: {
                            Image(systemName: isBase ? "pin.fill" : "pin")
                                .font(.callout)
                                .offset(x: 1.5)
                                .frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).iconHover(isBase && !info.originals ? .accentColor : .secondary).disabled(info.originals)
                        .accessibilityLabel(localized("Working base: \(source.lastPathComponent)"))
                        .accessibilityValue(isBase ? localized("Selected") : localized("Not selected"))
                        .help(isBase ? localized("Working Base for synchronization and injection. Pinned at the top of this list.")
                              : localized("Set as Base for synchronization and injection. Saved manual shifts for this Base are restored; other shifts use Auto. The comparison reference and right preview stay selected."))
                        Button { info.removeComparisonInput(source, session: context.session) } label: {
                            // Center the visible X with the adjacent badge.
                            Image(systemName: "xmark").offset(y: -1).frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).iconHover(.secondary).help(localized("Remove source"))
                        .accessibilityLabel(localized("Remove \(source.lastPathComponent)"))
                    }
                }.fixedSize()
            }
            if showsControls {
                HStack(spacing: 6) {
                    Toggle(isOn: Binding(get: { info.comparisonInject.contains(source) }, set: { enabled in
                        if enabled { info.comparisonInject.insert(source) } else { info.comparisonInject.remove(source) }
                    })) {
                        Text(localized("Inject")).inlineFont(.caption1)
                    }.toggleStyle(.checkbox).fixedSize().accessibilityLabel(localized("Inject \(source.lastPathComponent)"))
                    Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(localized("Shift")).inlineFont(.caption1).foregroundStyle(.secondary)
                    AnalysisTextField(localized("Auto"), text: Binding(get: { info.comparisonShifts[source] ?? "" }, set: { info.setComparisonShift($0, source: source) }))
                        .controlSize(.small).frame(width: 64).accessibilityLabel(localized("Shift \(source.lastPathComponent)"))
                        .help(localized("Leave blank to align scene cuts automatically. 0 means no shift. +24 means base frame 1000 matches source frame 1024."))
                    if let item, (info.comparisonShifts[source] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.right").font(.caption2).accessibilityHidden(true)
                            HStack(spacing: 0) {
                                Text(verbatim: item.shift < 0 ? "−" : "+").inlineFont(.caption1).offset(y: -1)
                                Text(verbatim: String(item.shift.magnitude)).inlineFont(.caption1)
                            }
                        }.foregroundStyle(.secondary).fixedSize()
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: item.shift.formatted(.number.sign(strategy: .always()))))
                    }
                }.font(.caption).contentShape(Rectangle())
                    .onTapGesture { } // Keep control labels from selecting the card.
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(source == info.comparedSource ? Color.accentColor.opacity(0.13) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if let status {
                RoundedRectangle(cornerRadius: 2).fill(status.color).frame(width: 3).padding(.vertical, 6)
            }
        }
        .contentShape(Rectangle()).onTapGesture(perform: select)
    }
}
