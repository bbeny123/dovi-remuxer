import SwiftUI
import DoviRemuxerCore

struct InfoResultsView: View {
    @Bindable var info: InfoModel
    @Bindable var context: RemuxModel
    let queue: JobQueue
    let availability: [URL: RPUAvailability]
    // Results read again after an edit usually return before their absence would be noticed.
    @State private var heldReport = HeldValue<(texts: [String], titles: [String], compares: Bool)>()
    @State private var heldCuts = HeldValue<(results: [InfoCuts], shift: Int, titles: [String])>()
    @State private var heldLevels = HeldValue<[[Int: RPUComparisonLevel]]>()
    @State private var heldPlots = HeldValue<(images: [NSImage?], caption: String, sources: [URL])>()
    private var titles: [String] { info.analysisInputs.enumerated().map { "\($0.offset == 0 ? "A" : "B") · \($0.element.lastPathComponent)" } }
    private var frameTitles: [String] {
        info.analysisInputs.enumerated().map { side, url in
            let frame = info.frameIndex.addingReportingOverflow(side == 0 ? 0 : info.resolvedShift ?? 0)
            return localized("\(side == 0 ? "A" : "B") · Frame \(frame.overflow ? localized("out of range") : String(frame.partialValue)) · \(url.lastPathComponent)")
        }
    }
    @ViewBuilder var body: some View {
        switch info.tab {
        case .information: report
        case .plots: plots
        case .cuts: cuts
        case .levels: levels
        default: EmptyView()
        }
    }
    @ViewBuilder private var levels: some View {
        let current = info.analysisInputs.compactMap { info.levelExports[$0] }
        let exports = heldLevels(current.isEmpty || current.count != info.analysisInputs.count ? nil : current, for: info.analysisInputs) ?? []
        if exports.isEmpty {
            VStack(spacing: 6) {
                // The other tabs show their controls here.
                Color.clear.frame(height: 28)
                placeholder(localized("Read levels"), symbol: "tablecells", action: .levels)
            }
        } else {
            let selector = HStack(spacing: 3) {
                ForEach(RPUComparisonLevel.numbers, id: \.self) { number in
                    let files = exports.compactMap { $0[number] }
                    Button { info.selectedLevel = number } label: {
                        HStack(spacing: 2) {
                            Text("L\(number)")
                            if files.count == 2 {
                                switch files[0].match(files[1]) {
                                case .same: Text("✓").foregroundStyle(.green).accessibilityLabel(localized("Matches reference"))
                                case .different: Text("≠").foregroundStyle(.orange).accessibilityLabel(localized("Differs from reference"))
                                case .absent: Text("—").foregroundStyle(.secondary).accessibilityLabel(localized("Absent from both RPUs"))
                                }
                            }
                        }.lineLimit(1).minimumScaleFactor(0.85)
                        .frame(minWidth: 30, maxWidth: 39, minHeight: 24)
                        .background(info.selectedLevel == number ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityAddTraits(info.selectedLevel == number ? .isSelected : [])
                }
            }.font(.callout).controlSize(.small).frame(height: 28)
            let files = exports.compactMap { $0[info.selectedLevel] }
            LevelDiff(files: files, level: info.selectedLevel, titles: titles, context: context, selector: selector) {
                info.levelExports = [:]
                info.perform(.levels, context: context, queue: queue)
            }
        }
    }

    private var report: some View {
        let frame = info.showingFrame
        let current = frame ? info.frameReports.map { $0 ?? localized("No matching frame in this source.") } : info.reports
        let shown = heldReport(current.isEmpty ? nil : (current, frame ? frameTitles : titles, !frame || !info.frameReports.contains(nil)),
                               for: "\(frame) \(info.comparisonSources)")
        let texts = shown?.texts ?? []
        return VStack(spacing: 6) {
            if texts.isEmpty {
                reportControls.frame(height: 28).frame(maxWidth: .infinity, alignment: .leading)
                if frame {
                    placeholder(localized("Read RPU frame"), symbol: "doc.text.magnifyingglass", action: .frame)
                } else {
                    placeholder(localized("Read source report"), symbol: "doc.text.magnifyingglass", action: .report)
                }
            } else {
                TextDiffView(texts: texts, preferences: context.textDisplay, titles: shown?.titles ?? [], appearance: context.configuration.diff,
                             compares: shown?.compares ?? true) {
                    reportControls
                }
            }
        }
    }

    private var reportControls: some View {
        HStack(spacing: 8) {
            extractionControls
            frameControls
            if info.showingFrame {
                Text("·").foregroundStyle(.tertiary).accessibilityHidden(true)
                Button(localized("Back to report")) {
                    info.showingFrame = false
                    info.refresh(context: context, queue: queue)
                }.fixedSize()
            }
        }
    }

    private var frameControls: some View {
        let cannotRead = info.analysisInputs.isEmpty || context.tools == nil
            || info.extractionSources.contains { availability[$0] == .noDV }
        let count = info.referenceFrameCount(context: context) ?? 0
        return HStack(spacing: 8) {
            Text(localized("Frame")).foregroundStyle(.secondary)
            AnalysisTextField("1000", value: $info.frameIndex).frame(width: 64)
                .accessibilityLabel(localized("RPU frame"))
            Button {
                guard count > 0 else { return }
                info.frameIndex = Int.random(in: 0..<count)
                readFrame()
            } label: { Image(systemName: "dice") }
                .buttonStyle(.plain).iconHover().disabled(cannotRead || count == 0).steadyDisabled(info.busy)
                .accessibilityLabel(localized("Random frame")).help(localized("Random frame"))
            Button(localized("Read")) { readFrame() }
                .disabled(cannotRead).steadyDisabled(info.busy)
        }.fixedSize()
    }

    private func readFrame() {
        info.showingFrame = true
        run(.frame)
    }

    private var cuts: some View {
        // SwiftUI can retain menu closures while committing Shift clears the current results.
        let shown = heldCuts(info.cutResults.isEmpty ? nil : (info.cutResults, info.resolvedShift ?? 0, titles), for: info.comparisonSources)
        let results = shown?.results ?? [], shift = shown?.shift ?? 0
        return VStack(spacing: 6) {
            if results.isEmpty {
                HStack { extractionControls; Spacer() }.frame(height: 28)
                placeholder(localized("Read scene cuts"), symbol: "scissors", action: .cuts)
            } else {
                let texts = results.enumerated().map { side, result in
                    result.cuts.frames.map { frame in
                        let value = frame.subtractingReportingOverflow(side == 1 ? shift : 0)
                        return value.overflow ? localized("Out of range") : String(value.partialValue)
                    }.joined(separator: "\n")
                }
                TextDiffView(texts: texts, preferences: context.textDisplay, titles: shown?.titles ?? [], appearance: context.configuration.diff) {
                    HStack(spacing: 8) {
                        extractionControls
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Text(localized("Export")).foregroundStyle(.secondary)
                                cutExportMenus(results)
                            }.fixedSize()
                            Menu(localized("Export")) { cutExportMenus(results) }
                                .fixedSize()
                        }
                    }
                }
            }
        }
    }

    private func cutExportMenus(_ results: [InfoCuts]) -> some View {
        ForEach(Array(results.enumerated()), id: \.offset) { side, result in
            Menu(localized("\(side == 0 ? "A" : "B") · \(result.cuts.frames.count) cuts")) {
                Text(String(format: "FPS: %.3f", result.fps))
                Button(localized("TXT · original frame numbers")) { info.exportCuts(result, edl: false) }
                Button(localized("EDL · original frame numbers")) { info.exportCuts(result, edl: true) }
            }.fixedSize()
        }
    }

    private var plots: some View {
        let shown = heldPlots(info.plots.isEmpty ? nil : (info.plotImages, info.plotCaption, info.analysisInputs), for: info.comparisonSources)
        let plots = shown?.images ?? [], sources = shown?.sources ?? [], side = info.visiblePlot
        return VStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    ZStack(alignment: .leading) {
                        if !info.isComparison { plotTrimming.hidden().accessibilityHidden(true) }
                        plotActions
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    plotSelector
                    ZStack(alignment: .trailing) {
                        plotActions.hidden().accessibilityHidden(true)
                        if !info.isComparison { plotTrimming }
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }.fixedSize(horizontal: false, vertical: true).frame(minHeight: 28)
                VStack(spacing: 8) {
                    HStack { plotActions; Spacer(); if !info.isComparison { plotTrimming } }.frame(minHeight: 28)
                    plotSelector.frame(maxWidth: .infinity)
                }
            }
            if plots.indices.contains(side), sources.indices.contains(side) {
                if plots.count > 1 {
                    Button { info.visiblePlot = 1 - info.visiblePlot } label: {
                        plot(plots[side], side: side).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(localized("Click to switch A / B")).accessibilityLabel(localized("Switch plot A / B"))
                } else {
                    plot(plots[side], side: side)
                }
                HStack { Text("\(side == 0 ? "A" : "B") · \(sources[side].lastPathComponent)").fontWeight(.semibold); Text(shown?.caption ?? "").foregroundStyle(.secondary); Spacer() }.font(.caption)
            } else { placeholder(localized("Plot RPU metadata"), symbol: "chart.xyaxis.line", action: .plots) }
        }
    }
    private func plot(_ image: NSImage?, side: Int) -> some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                ContentUnavailableView {
                    Label(localized("\(side == 0 ? "A" : "B"): no \(info.plotType.title) \(info.plotTarget) nits"), systemImage: "chart.xyaxis.line")
                } description: {
                    if info.plots.count > 1 { Text(localized("Click to return to the other plot")) }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var plotActions: some View {
        HStack(spacing: 8) {
            extractionControls
            if !info.isComparison, info.analysisInputs.count > 1, !info.usesSourceList {
                InfoShiftControl(info: info, session: context.session)
            }
        }.fixedSize()
    }
    private var plotTrimming: some View {
        FrameTrimControl(help: localized("Skip this many frames at both the start and end of the plot. 0 shows the full aligned range. Source RPU is unchanged."), issue: info.plotTrimError) {
            AnalysisTextField("100", value: $info.plotTrim).accessibilityLabel(localized("Plot trim"))
        }
    }
    private var plotSelector: some View {
        PlotPicker(info: info).frame(width: 190).fixedSize()
    }
    private func placeholder(_ title: String, symbol: String, action: InfoAction) -> some View {
        let hasSource = !info.analysisInputs.isEmpty
        let requiresRPU = action != .report || info.isComparison
        let withoutRPU = requiresRPU ? info.extractionSources.filter { availability[$0] == .noDV } : []
        if !withoutRPU.isEmpty {
            return AnalysisPlaceholder(title: localized("No RPU in this source"), symbol: symbol,
                                       detail: info.extractionSources.count > 1 ? withoutRPU.map(\.lastPathComponent).joined(separator: "\n") : nil)
        }
        if hasSource, context.tools == nil {
            return AnalysisPlaceholder(title: localized("Tools unavailable"), symbol: "wrench.and.screwdriver",
                                       detail: localized("Check the tool paths in Settings."))
        }
        let waiting = info.extractionSources.contains { availability[$0] == .extracting || availability[$0] == .queued }
        let needsRPU = requiresRPU && info.extractionSources.contains { availability[$0] == .missing }
        let button: String
        if !hasSource { button = localized("Add sources…") }
        else if info.error != nil && !info.isComparison { button = localized("Retry") }
        else if needsRPU { button = info.extractionSources.count > 1 ? localized("Extract RPUs") : localized("Extract RPU") }
        else {
            switch action {
            case .report: button = localized("Read report")
            case .frame: button = localized("Read frame")
            case .cuts: button = localized("Read cuts")
            case .plots: button = localized("Plot RPU")
            default: button = title
            }
        }
        let automatic = hasSource && !needsRPU && info.automaticReadPending(context: context)
        return AnalysisPlaceholder(title: info.busy ? localized("Loading…") : waiting ? localized("Waiting for RPU extraction…") : title,
                                   symbol: symbol, detail: info.error ?? (hasSource ? nil : localized("Drop videos, HEVC or RPU.")), busy: info.busy || waiting || automatic, loadingOnly: true, actionTitle: button, action: {
            if !hasSource { info.chooseComparisonInputs(context.session) }
            else if needsRPU { info.extractRPU(context: context, queue: queue) }
            else { run(action) }
        })
    }
    @ViewBuilder private var extractionControls: some View {
        if info.usesSourceList || info.isComparison {
            InfoExtractionControls(info: info, context: context, queue: queue, availability: availability)
        }
        InfoFPSControl(info: info)
    }
    private func run(_ action: InfoAction) {
        if info.isComparison, info.previewFiles == nil { info.prepareComparison(context: context, queue: queue) }
        else { info.perform(action, context: context, queue: queue) }
    }
}

struct InfoShiftControl: View {
    @Bindable var info: InfoModel
    let session: SourceSession
    var fieldWidth: CGFloat = 85

    var body: some View {
        HStack(spacing: 6) {
            Text(localized("Shift")).foregroundStyle(.secondary)
            AnalysisTextField(info.analysisInputs.last.map(info.analysisShiftPlaceholder) ?? localized("Auto"),
                text: Binding(get: { info.shift }, set: { info.setShift($0, session: session) })).frame(width: fieldWidth)
                .accessibilityLabel(localized("Shift B relative to A"))
                .help(localized("Leave blank to align scene cuts automatically. 0 means no shift. +24 means frame 1000 in A matches frame 1024 in B."))
            if let source = info.analysisInputs.last {
                let error = info.analysisShiftError(source)
                if let issue = error ?? info.analysisShiftWarning(source) {
                    WarningIcon(text: issue, color: error == nil ? Color.orange : .red)
                }
            }
        }
    }
}

private struct LevelDiff<Selector: View>: View {
    let files: [RPUComparisonLevel]
    let level: Int
    let titles: [String]
    let context: RemuxModel
    let selector: Selector
    let retry: () -> Void
    @State private var loaded: (files: [RPUComparisonLevel], level: Int, titles: [String], result: Result<[String], Error>)?
    @State private var held = HeldValue<(files: [RPUComparisonLevel], level: Int, titles: [String], result: Result<[String], Error>)>()

    var body: some View {
        // The previous level stays while the next one is read.
        let shown = held(loaded?.files == files ? loaded : nil)
        let empty = files.allSatisfy { $0.file.size == 0 }
        Group {
            if !empty, let shown, case .success(let texts) = shown.result {
                TextDiffView(texts: texts, preferences: context.textDisplay, titles: shown.titles,
                             appearance: context.configuration.diff, level: shown.level) { selector }
            } else {
                VStack(spacing: 6) {
                    selector.frame(maxWidth: .infinity, alignment: .leading)
                    if empty {
                        AnalysisPlaceholder(title: localized("No data for this level"), symbol: "tablecells")
                    } else if case .failure(let error)? = shown?.result {
                        AnalysisPlaceholder(title: error.localizedDescription, symbol: "exclamationmark.triangle", actionTitle: localized("Retry"), action: retry)
                    } else {
                        AnalysisPlaceholder(title: localized("Preparing text…"), symbol: "tablecells", busy: true, loadingOnly: true)
                    }
                }
            }
        }
        .task(id: files) {
            let result: Result<[String], Error>
            do { result = .success(try await Self.read(files)) } catch { result = .failure(error) }
            if !Task.isCancelled { loaded = (files, level, titles, result) }
        }
    }

    @concurrent private static func read(_ files: [RPUComparisonLevel]) async throws -> [String] {
        try files.map { try Task.checkCancellation(); return try $0.text() }
    }
}
