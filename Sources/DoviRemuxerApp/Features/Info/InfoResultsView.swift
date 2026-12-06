import SwiftUI
import DoviRemuxerCore

struct InfoResultsView: View {
    @Bindable var info: InfoModel
    @Bindable var context: RemuxModel
    let queue: JobQueue
    let availability: [URL: RPUAvailability]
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
        default: EmptyView()
        }
    }
    private var report: some View {
        let frame = info.showingFrame
        let texts = frame ? info.frameReports.map { $0 ?? localized("No matching frame in this source.") } : info.reports
        return VStack(spacing: 6) {
            if texts.isEmpty {
                reportControls.frame(height: 28).frame(maxWidth: .infinity, alignment: .leading)
                if frame {
                    placeholder(localized("Read RPU frame"), symbol: "doc.text.magnifyingglass", action: .frame)
                } else {
                    placeholder(localized("Read source report"), symbol: "doc.text.magnifyingglass", action: .report)
                }
            } else {
                TextDiffView(texts: texts, preferences: context.textDisplay, titles: frame ? frameTitles : titles, appearance: context.configuration.diff,
                             compares: !frame || !info.frameReports.contains(nil)) {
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
        let cannotRead = info.busy || info.analysisInputs.isEmpty || context.tools == nil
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
                .buttonStyle(.plain).iconHover().disabled(cannotRead || count == 0)
                .accessibilityLabel(localized("Random frame")).help(localized("Random frame"))
            Button(localized("Read")) { readFrame() }
                .disabled(cannotRead)
        }.fixedSize()
    }

    private func readFrame() {
        info.showingFrame = true
        run(.frame)
    }

    private var cuts: some View {
        // SwiftUI can retain menu closures while committing Shift clears the current results.
        let results = info.cutResults
        let shift = info.resolvedShift ?? 0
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
                TextDiffView(texts: texts, preferences: context.textDisplay, titles: titles, appearance: context.configuration.diff) {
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
        let plots = info.plots, sources = info.analysisInputs, side = info.visiblePlot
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
                HStack { Text("\(side == 0 ? "A" : "B") · \(sources[side].lastPathComponent)").fontWeight(.semibold); Text(info.plotCaption).foregroundStyle(.secondary); Spacer() }.font(.caption)
            } else { placeholder(localized("Plot RPU metadata"), symbol: "chart.xyaxis.line", action: .plots) }
        }
    }
    private func plot(_ file: URL?, side: Int) -> some View {
        Group {
            if let file, let image = NSImage(contentsOf: file) {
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
        let needsAnalysis = !info.detectionAllowed && (info.isComparison || !needsRPU)
        let button: String
        if !hasSource { button = localized("Add sources…") }
        else if info.error != nil && !info.isComparison { button = localized("Retry") }
        else if needsAnalysis { button = info.isComparison ? localized("Process RPUs") : localized("Retry") }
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
        let automatic = hasSource && !needsRPU && !needsAnalysis && info.automaticReadPending(context: context)
        return AnalysisPlaceholder(title: info.busy ? localized("Loading…") : waiting ? localized("Waiting for RPU extraction…") : title,
                                   symbol: symbol, detail: info.error, busy: info.busy || waiting || automatic, loadingOnly: true, actionTitle: button, action: {
            if !hasSource { info.chooseComparisonInputs(context.session) }
            else if needsAnalysis { info.detect(context: context, queue: queue) }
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
        if info.isComparison, info.previewFiles == nil { info.detect(context: context, queue: queue) }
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
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(error == nil ? Color.orange : .red)
                        .fastHelp(issue).accessibilityLabel(issue)
                }
            }
        }
    }
}
