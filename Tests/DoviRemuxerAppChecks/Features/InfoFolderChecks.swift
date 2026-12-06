import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkInfoFolders(root: URL, a: URL, b: URL) async throws {
        let folder = root.appendingPathComponent("one")
        let direct = folder.appendingPathComponent("Only.2024.mkv")
        let nested = folder.appendingPathComponent("child/Nested.mkv")
        var shallow = Configuration(); shallow.subfolders = false
        for tab in [InfoTab.information, .plots, .cuts, .check] {
            let info = InfoModel(), session = SourceSession(configuration: shallow)
            info.tab = tab; info.setInputs([a], session: session)
            try expect(info.acceptDrop([folder, a], session: session), "Info accepts folders alongside existing files")
            try await waitUntil { !info.scanning }
            try expect(info.error == nil && info.comparisonSources == [a, direct], "A shallow Info scan adds direct inputs without duplication: \(info.comparisonSources.map(\.lastPathComponent)); \(info.error ?? "no error")")
            session.recursive = true
            try expect(info.acceptDrop([folder], session: session), "Info accepts recursive folder scans")
            try await waitUntil { !info.scanning }
            try expect(Set(info.comparisonSources) == Set([a, direct, nested]), "All multi-source Info tabs respect the common subfolder setting")
            info.clearSources(session); info.setInputs([a], session: session)
            try expect(info.acceptDrop([folder], session: session), "Folder scan can be cancelled")
            info.cancel()
            try await waitUntil { !info.scanning }
            try expect(info.comparisonSources == [a] && info.error == nil && info.status.contains("cancelled"),
                       "Cancelling discovery leaves the previous sources untouched")
        }
        let info = InfoModel(), session = SourceSession(configuration: shallow)
        let field = AnalysisSourceField(title: "A", url: nil, session: session, types: InfoModel.types,
            choose: {}, set: { _ in }, dropInputs: { info.acceptDrop($0, session: session) })
        try expect(field.acceptDrop([folder]), "Compact Info fields route folder drops to asynchronous discovery")
        try await waitUntil { !info.scanning }
        try expect(info.comparisonSources == [direct], "Compact-field folder drops use the shared scan setting")
        info.tab = .l5
        info.clearSources(session)
        try expect(info.acceptDrop([folder], session: session), "L5 accepts folders into the shared input list")
        try await waitUntil { !info.scanning }
        try expect(session.inputs == [direct] && info.captureSource == direct,
                   "L5 selects the first video after importing a folder")
        let rpu = root.appendingPathComponent("capture-source.bin")
        try Data().write(to: rpu)
        let fresh = InfoModel()
        session.clear(types: InfoModel.types)
        session.add([rpu, a]); fresh.inherit(session)
        try expect(fresh.captureSource == a, "L5 inherits a video and skips standalone RPU as an image source")
        fresh.setCaptureInput(b, session: session)
        session.add([a]); fresh.inherit(session)
        try expect(fresh.captureSource == b, "Other workspace inputs do not replace the chosen L5 video")
        fresh.tab = .l5
        try expect(fresh.acceptDrop([folder], session: session), "More Info sources can be added after choosing L5")
        fresh.tab = .information
        try await waitUntil { !fresh.scanning }
        try expect(fresh.captureSource == direct, "An explicit L5 folder drop selects its first video even if the user switches tabs during discovery")
        let shared = SourceSession(configuration: shallow), analysis = InfoModel()
        try expect(analysis.acceptDrop([a, b], session: shared) && analysis.analysisReference == a && analysis.analysisSelected == b, "An empty Info drop chooses first reference and second active")
        try expect(analysis.acceptDrop([a], session: shared) && analysis.analysisInputs == [a], "Dropping the reference as active opens single preview")
        try expect(analysis.acceptDrop([b], session: shared, side: 0) && shared.inputs == [b, a], "Drop on A updates the shared reference order")
        analysis.setCaptureInput(a, session: shared)
        try expect(analysis.acceptDrop([folder], session: shared), "Report accepts a folder before switching to L5")
        analysis.tab = .l5
        try await waitUntil { !analysis.scanning }
        try expect(analysis.analysisSelected == direct && analysis.captureSource == a,
                   "A Report folder drop selects the imported preview without replacing the manual L5 source after a tab switch")
        let donorOnly = SourceSession(), donorInfo = InfoModel()
        donorOnly.setDonor(a); donorInfo.inherit(donorOnly, detect: false)
        try expect(donorOnly.inputs.isEmpty && donorInfo.analysisReference == a && donorInfo.analysisInputs == [a],
                   "An independent donor is an active Info source without entering ordinary inputs")
        donorOnly.add([b]); donorInfo.inherit(donorOnly, detect: false)
        try expect(donorInfo.analysisReference == b, "The shared reference takes precedence over an independent donor")
        donorOnly.remove([b]); donorInfo.inherit(donorOnly, detect: false)
        try expect(donorInfo.comparisonSources == [a] && donorInfo.analysisInputs == [a], "Removing the ordinary source restores donor-only analysis")
        let pair = InfoModel(comparison: true)
        try expect(pair.acceptDrop([a, b], session: shared) && pair.comparisonBase == a && pair.comparisonReference == a && pair.comparedSource == b, "Private RPU Compare chooses the initial pair")
        try expect(pair.acceptDrop([direct], session: shared) && pair.comparedSource == direct && pair.comparisonReference == a && shared.inputs == [b, a, direct], "Compare drop selects newly added source without changing either reference or shared list")
        pair.clearSources(shared)
        let nestedOnly = root.appendingPathComponent("only-nested")
        try expect(pair.acceptDrop([nestedOnly], session: shared), "RPU Compare scans with the global Subfolders setting")
        try await waitUntil { !pair.scanning }
        try expect(shared.recursive && pair.comparisonSources == [nestedOnly.appendingPathComponent("child/Nested.mkv")]
                   && shared.inputs == [b, a, direct], "RPU Compare enables global Subfolders on a nested match and keeps its sources private")
        try await checkInfoScanSelection(folder: folder, imported: direct, a: a, b: b, configuration: shallow)
        print("PASS: asynchronous Info folder scans, global recursion, cancellation, compact drops and stable L5 inheritance")
    }

    @MainActor private static func checkInfoScanSelection(folder: URL, imported: URL, a: URL, b: URL,
                                                         configuration: Configuration) async throws {
        for scenario in ["reference", "reference reselect", "active", "l5", "compare", "compare reselect", "compare reference", "compare base"] {
            let session = SourceSession(configuration: configuration), info = InfoModel(comparison: scenario.hasPrefix("compare"))
            info.setInputs([a, b], session: session)
            if info.isComparison { info.selectComparisonSource(b) }
            if scenario == "l5" { info.tab = .l5; info.setCaptureInput(a, session: session) }
            try expect(info.acceptDrop([folder], session: session, side: scenario.hasPrefix("reference") ? 0 : nil),
                       "Info starts a real folder scan: " + scenario)
            switch scenario {
            case "reference": info.setAnalysisReference(b, session: session)
            case "reference reselect": info.setAnalysisReference(a, session: session)
            case "active": info.selectAnalysisSource(a)
            case "l5": info.setCaptureInput(b, session: session); info.setCaptureInput(a, session: session)
            case "compare": info.selectComparisonSource(a); info.selectComparisonSource(b)
            case "compare reselect": info.selectComparisonSource(b)
            case "compare reference": info.selectComparisonSource(a, asReference: true)
            case "compare base": info.setComparisonBase(a)
            default: break
            }
            let reference = info.analysisReference, selected = info.analysisSelected
            let compared = info.comparedSource, capture = info.captureSource
            try await waitUntil { !info.scanning }
            try expect(info.comparisonSources.contains(imported) && info.analysisReference == reference
                       && info.analysisSelected == selected && info.comparedSource == compared && info.captureSource == capture,
                       "Folder import preserves later source choices: " + scenario)
            if scenario == "reference" { try expect(session.inputs.first == b, "The older A scan cannot reorder the newer shared reference") }
            if scenario.hasPrefix("compare") { try expect(session.inputs.isEmpty, "Private comparison discovery remains isolated") }
        }
        for comparison in [false, true] {
            let session = SourceSession(configuration: configuration), info = InfoModel(comparison: comparison)
            info.setInputs([a], session: session)
            try expect(info.acceptDrop([folder], session: session), "Single-source Info starts folder discovery")
            if comparison { info.selectComparisonSource(a) } else { info.selectAnalysisSource(a) }
            try await waitUntil { !info.scanning }
            try expect(info.comparisonSources.contains(imported) && info.analysisInputs == [a],
                       "Adding a pair cannot replace a newer single-source preview")

            info.setInputs([imported], session: session)
            session.recursive = true
            try expect(info.acceptDrop([folder], session: session), "Start discovery before removing an existing file in that folder")
            info.removeComparisonInput(imported, session: session)
            try await waitUntil { !info.scanning }
            try expect(!info.comparisonSources.contains(imported)
                       && info.comparisonSources.contains(folder.appendingPathComponent("child/Nested.mkv")),
                       "Discovery adds new files without restoring a removed source")
        }
        let session = SourceSession(configuration: configuration), info = InfoModel(comparison: true)
        info.setInputs([a, b], session: session)
        try expect(info.acceptDrop([folder], session: session), "Compare starts folder discovery before a read completes")
        info.comparedSource = b
        try await waitUntil { !info.scanning }
        try expect(info.comparedSource == imported, "Publishing an earlier comparison read does not supersede a later folder drop")
        let shared = SourceSession(configuration: configuration), analysis = InfoModel()
        analysis.setInputs([a, b], session: shared)
        try expect(analysis.acceptDrop([folder], session: shared, side: 0), "Info starts an A-field scan before a shared removal")
        shared.remove([a])
        try await waitUntil { !analysis.scanning }
        try expect(shared.inputs == [b, imported] && analysis.analysisReference == b,
                   "A shared source removal takes precedence over an older reference-field scan")
        analysis.tab = .l5; analysis.setCaptureInput(a, session: shared)
        try expect(analysis.acceptDrop([folder, a], session: shared), "L5 starts discovery before its manual source is removed")
        shared.remove([a])
        try await waitUntil { !analysis.scanning }
        try expect(shared.inputs.contains(a) && analysis.captureSource == b && analysis.captureChoice.isAutomatic,
                   "Re-importing a removed video does not resurrect its retired manual L5 choice")
    }
}
