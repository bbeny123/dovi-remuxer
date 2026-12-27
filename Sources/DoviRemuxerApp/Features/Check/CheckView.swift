import SwiftUI
import DoviRemuxerCore

struct CheckView: View {
    @Bindable var info: InfoModel
    @Bindable var context: RemuxModel
    let queue: JobQueue
    private var check: CheckModel { info.check }
    var body: some View {
        let request = info.rpuAvailabilityRequest(context)
        let availability = availability(info.visibleRPUAvailability(request, queue: queue))
        RememberingHSplitView(size: info.sourceColumnSize, limits: 320...400, otherMinimum: 480) {
            ZStack(alignment: .top) {
                if info.comparisonSources.isEmpty {
                    AnalysisPlaceholder(title: info.scanning ? localized("Reading sources…") : localized("Add files or folders"), symbol: "folder.badge.plus",
                        detail: localized("Drop videos, HEVC or RPU."), busy: info.scanning,
                        actionTitle: localized("Add…"), action: { info.chooseComparisonInputs(context.session) })
                }
                VStack(spacing: 10) {
                    AnalysisSourcesHeader(count: info.comparisonSources.count) {
                        SourceClearButton(disabled: info.comparisonSources.isEmpty) { info.clearSources(context.session) }
                        SourceAddButton(sources: context.session.availableHistory(excluding: info.comparisonSources, types: InfoModel.types),
                                        browse: { info.chooseComparisonInputs(context.session) },
                                        choose: { _ = info.acceptDrop([$0], session: context.session) })
                            .steadyDisabled(info.scanning)
                        batchRPUAction(availability)
                    }
                    if !info.comparisonSources.isEmpty {
                        ScrollView {
                            LazyVStack(spacing: 8) { ForEach(info.comparisonSources, id: \.self) { source in card(source, state: availability[source]) } }
                        }
                    }
                }
            }.padding(.trailing, 10).frame(minWidth: 320, idealWidth: 350, maxWidth: 400, maxHeight: .infinity)
        } detail: {
            details(availability).padding(.leading, 10).frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { refresh() }
        .onChange(of: check.selected) { refresh() }
        .task(id: request) { await info.refreshRPUAvailability(request, context: context) }
    }
    private func refresh() {
        check.refresh(info.comparisonSources, context: context)
    }
    private func outcome(_ source: URL) -> CheckOutcome? { check.outcomes[source] ?? check.staleOutcomes[source] }
    private func card(_ source: URL, state: RPUAvailability?) -> some View {
        let selected = check.selected == source
        func select() { check.selected = source }
        let assessment: CheckAssessment? = if case .report(let report) = outcome(source) { report.assessment } else { nil }
        let status: CheckStatus? = if case .failure = outcome(source) { .error } else { assessment?.status }
        let rechecking = check.activeSource == source || check.queuedRPUCheck(source)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                SourceSelectionButton(selected: selected, select: select) {
                    Text(source.lastPathComponent).font(.callout.weight(.semibold)).lineLimit(2)
                        .truncationMode(.middle).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.help(source.path)
                HybridDonorBadge(source: source, session: context.session)
                if case .failure(let error) = outcome(source) {
                    Button { check.retry(source, context: context) } label: { CheckStatusBadge(status: .error, retry: true) }
                        .buttonStyle(.plain).buttonHover().disabled(context.tools == nil).steadyDisabled(check.busy)
                        .help(error.localizedDescription + "\n" + localized("Retry checks for this source"))
                        .accessibilityLabel(localized("Retry check for \(source.lastPathComponent)"))
                } else if !rechecking, status == .ok || status == .skipped, let status {
                    CheckStatusBadge(status: status)
                }
                rpuBadge(source, state: state)
                Button { info.removeComparisonInput(source, session: context.session) } label: { Image(systemName: "xmark").offset(y: -1).frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.plain).iconHover(.secondary).help(localized("Remove source")).accessibilityLabel(localized("Remove \(source.lastPathComponent)"))
            }
            if case .report(let report) = outcome(source) {
                let duration = report.duration.map { Duration.seconds($0).formatted(.time(pattern: .hourMinuteSecond)) } ?? ""
                Text([report.displaySize, duration, report.video, report.cm, report.audio].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.primary.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
            }
            if let assessment {
                if assessment.hasIssues {
                    CheckSummary(assessment: assessment, allIssues: true)
                }
            } else if case .failure = outcome(source) {
                EmptyView()
            } else {
                HStack(spacing: 5) {
                    if check.activeSource == source { Image(systemName: "clock").frame(width: 12) }
                    Text(check.activeSource == source ? localized("Checking…") : localized("Waiting for analysis"))
                }.font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if let status, status != .skipped {
                RoundedRectangle(cornerRadius: 2).fill(status.color).frame(width: 3).padding(.vertical, 6)
            }
        }
        .contentShape(Rectangle()).onTapGesture(perform: select)
    }
    @ViewBuilder private func details(_ availability: [URL: RPUAvailability]) -> some View {
        if let source = check.selected {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    Text(source.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle).help(source.path)
                    Spacer(minLength: 8)
                    if case .report(let report) = outcome(source) {
                        Text(check.busy && check.outcomes[source] == nil ? localized("Updating checks…") : localized("Last checked \(report.checkedAt.formatted(date: .abbreviated, time: .standard))"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                }.frame(height: 28)
                if case .report(let report) = outcome(source) {
                    if check.busy && report.options != context.configuration.checkOptions {
                        Text(localized("Updating checks…")).font(.caption).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(CheckGroup.allCases.filter { context.configuration.check.enabled($0) }, id: \.self) { group in
                                section(group, findings: report.findings.filter { $0.rule.group == group }, source: source, report: report, state: availability[source])
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if case .failure(let error) = outcome(source) {
                    ContentUnavailableView {
                        Label(localized("Could not check source"), systemImage: "exclamationmark.triangle")
                    } description: { Text(error.localizedDescription).textSelection(.enabled) }
                    actions: { Button(localized("Retry")) { check.retry(source, context: context) }.disabled(context.tools == nil).steadyDisabled(check.busy) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    AnalysisPlaceholder(title: check.busy ? localized("Checking…") : localized("Waiting for analysis"), symbol: "checkmark.shield",
                                        detail: context.tools == nil ? localized("Check the tool paths in Settings.") : check.error,
                                        busy: check.busy)
                }
            }
        } else {
            AnalysisPlaceholder(title: localized("Add source"), symbol: "checkmark.shield",
                                detail: localized("Drop videos, HEVC or RPU."), busy: false,
                                actionTitle: localized("Add…"), action: { info.chooseComparisonInputs(context.session) })
        }
    }
    private func availability(_ rpuStates: [URL: RPUAvailability]) -> [URL: RPUAvailability] {
        var result = rpuStates
        for (source, outcome) in check.outcomes {
            if case .report(let report) = outcome, report.noRPU { result[source] = .noDV }
        }
        return result
    }
    @ViewBuilder private func batchRPUAction(_ states: [URL: RPUAvailability]) -> some View {
        let missing = info.comparisonSources.filter { states[$0] == .missing }
        let existing = info.comparisonSources.filter { states[$0] == .available && check.needsRPUCheck($0) && !check.checkingRPU($0) && !check.queuedRPUCheck($0) }
        let all = missing + existing
        let checksExistingOnly = !existing.isEmpty && missing.isEmpty
        let title = checksExistingOnly
            ? (all.count == 1 ? localized("Check RPU (\(all.count))") : localized("Check RPUs (\(all.count))"))
            : (all.count == 1 ? localized("RPU (\(all.count))") : localized("RPUs (\(all.count))"))
        let symbol = existing.isEmpty ? "tray.and.arrow.down" : "arrow.triangle.2.circlepath"
        Group {
            if !missing.isEmpty && !existing.isEmpty {
                Menu {
                    Button(localized("Check existing (\(existing.count))")) { check.perform(existing, context: context) }
                    Button(localized("Extract missing & check all (\(all.count))")) { check.extractRPU(all, context: context, queue: queue) }
                } label: { RPUActionLabel(title: title, symbol: symbol).padding(.trailing, -2) }
                primaryAction: { check.extractRPU(all, context: context, queue: queue) }
            } else if checksExistingOnly {
                Button(title) { check.extractRPU(all, context: context, queue: queue) }
            } else {
                RPUExtractionButton(count: missing.count) { check.extractRPU(all, context: context, queue: queue) }
            }
        }.disabled(all.isEmpty || context.tools == nil).fixedSize()
            .help(localized("Extract missing full RPU and complete pending RPU checks. Existing RPU is checked without extraction."))
    }
    /// The source card uses the same badges as other tabs.
    @ViewBuilder private func rpuBadge(_ source: URL, state: RPUAvailability?) -> some View {
        if check.checkingRPU(source) {
            RPUBadgeLabel(title: localized("Checking…"), symbol: nil, color: .cyan, background: .cyan.opacity(0.10)).fixedSize()
        } else if check.queuedRPUCheck(source) {
            RPUBadgeLabel(title: localized("Queued"), symbol: "clock", color: .secondary, background: .secondary.opacity(0.10)).fixedSize()
        } else if state == .available, check.needsRPUCheck(source) {
            checkRPUButton(source) {
                RPUBadgeLabel(title: localized("Check RPU"), symbol: "arrow.triangle.2.circlepath", color: .primary, background: .primary.opacity(0.10))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).buttonHover().fixedSize()
        } else {
            RPUAvailabilityBadge(state: state, extract: { check.extractRPU([source], context: context, queue: queue) })
        }
    }
    private func checkRPUButton(_ source: URL, @ViewBuilder label: () -> some View) -> some View {
        Button(action: { check.perform([source], context: context) }, label: label).disabled(context.tools == nil)
            .help(localized("Complete pending checks of the existing full RPU, without extracting it again."))
    }
    @ViewBuilder private func rpuAction(_ source: URL, state: RPUAvailability?) -> some View {
        if check.checkingRPU(source) || check.queuedRPUCheck(source) {
            Button {} label: {
                HStack(spacing: 5) {
                    if check.checkingRPU(source) { ProgressView().controlSize(.mini).frame(width: 12, height: 12) }
                    else { Image(systemName: "clock").frame(width: 12) }
                    Text(check.checkingRPU(source) ? localized("Checking…") : localized("Queued"))
                }
            }.controlSize(.small).font(.callout).disabled(true).fixedSize()
        } else if state == .available && check.needsRPUCheck(source) {
            checkRPUButton(source) { RPUActionLabel(title: localized("Check RPU"), symbol: "arrow.triangle.2.circlepath") }
                .controlSize(.small).font(.callout)
        } else if state == .missing {
            Button { check.extractRPU([source], context: context, queue: queue) } label: { RPUActionLabel(title: "RPU") }
                .controlSize(.small).disabled(context.tools == nil)
                .help(localized("Extract full RPU for this source and complete its RPU checks."))
        } else if state == .queued || state == .extracting {
            RPUAvailabilityBadge(state: state)
        }
    }
    @ViewBuilder private func section(_ group: CheckGroup, findings: [CheckFinding], source: URL, report: CheckReport, state: RPUAvailability?) -> some View {
        let expanded = Binding(get: { !check.collapsedGroups.contains(group) }, set: {
            if $0 { check.collapsedGroups.remove(group) } else { check.collapsedGroups.insert(group) }
        })
        if let notice = sectionNotice(group, source: source, report: report, state: state) {
            HStack {
                Text(group.title).font(.headline)
                Spacer(minLength: 8)
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }.frame(height: 22).padding(10).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        } else { DisclosureGroup(isExpanded: expanded) {
            if expanded.wrappedValue {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 0) {
                    ForEach(findings) { finding in
                        GridRow(alignment: .center) {
                            Image(systemName: finding.status.symbol).foregroundStyle(finding.status.color)
                                .help(finding.status.title).accessibilityLabel(finding.status.title)
                                .padding(.vertical, 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(finding.rule.title).fontWeight(.medium).fixedSize(horizontal: true, vertical: false)
                                if let file = finding.file {
                                    Text(file.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle).help(file.path).frame(maxWidth: 200, alignment: .leading)
                                }
                            }.padding(.vertical, 6)
                            Text(finding.detail).textSelection(.enabled).multilineTextAlignment(.trailing)
                                .foregroundStyle(finding.status == .skipped ? .tertiary : .secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing).padding(.vertical, 6)
                                .gridCellAnchor(.trailing)
                        }
                        if finding.id != findings.last?.id { Divider().gridCellColumns(3) }
                    }
                }.font(.callout).padding(.top, 4)
            }
        } label: {
            HStack {
                Button(group.title) { expanded.wrappedValue.toggle() }.buttonStyle(.plain).textHover()
                    .accessibilityLabel(localized("Check section: \(group.title)"))
                if group == .subtitles {
                    Button { check.refreshSubtitles(source, context: context) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).iconHover(.secondary)
                        .disabled(report.externalSubtitles == nil).steadyDisabled(check.busy)
                        .help(localized("Refresh subtitles")).accessibilityLabel(localized("Refresh subtitles"))
                }
                Spacer(minLength: 0).contentShape(Rectangle()).onTapGesture { expanded.wrappedValue.toggle() }
                CheckSummary(assessment: CheckAssessment(findings, rpuUnchecked: group == .rpu && report.rpuUnchecked))
                if group == .rpu { rpuAction(source, state: state) }

            }.font(.headline).frame(height: 22).padding(.trailing, -4)
        }.padding(10).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        }
    }
    private func sectionNotice(_ group: CheckGroup, source: URL, report: CheckReport, state: RPUAvailability?) -> String? {
        if group == .rpu {
            return report.noRPU || state == .noDV ? localized("No RPU in this source") : nil
        }
        if group == .subtitles {
            return ["mkv", "mp4"].contains(source.pathExtension.lowercased()) ? nil : localized("Requires MKV / MP4")
        }
        guard ["bin", "rpu", "hevc"].contains(source.pathExtension.lowercased()) else { return nil }
        return group == .audio ? localized("No container tracks") : localized("Requires MKV / MP4")
    }
}
