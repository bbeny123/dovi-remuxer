import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkFolderDiscovery(context: RemuxModel, root: URL, a: URL, interactive: Bool = true) async throws {
        let nested = root.appendingPathComponent("only-nested")
        let video = nested.appendingPathComponent("child/Nested.mkv")
        let direct = root.appendingPathComponent("one/Only.2024.mkv")
        context.remux.clear()
        context.session.recursive = false
        let export = ExportModel(configuration: context.configuration), navigation = CheckNavigation()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AppView(model: context, queue: JobQueue(),
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), export: export))
        window.makeKeyAndOrderFront(nil)
        try expect(context.dropInputs([nested]), "Remux accepts a nested-only folder")
        try await waitUntil { !context.busy }
        try expect(context.error == nil && context.session.recursive && context.remux.items.map(\.url) == [video] && context.remux.items[0].expanded,
                   "An empty Remux list finds the nested video and enables shared Subfolders")
        if interactive { try await pressControl("Subfolders", in: window) }
        else { context.session.recursive = false }
        try await waitUntil { !context.session.recursive }
        try expect(!context.busy && context.remux.items.map(\.url) == [video], "Turning off Subfolders starts no scan and keeps the nested source")
        context.remux.items[0].title = "Manual title"; context.remux.items[0].selected = false
        try await drop(context, [nested])
        try expect(!context.session.recursive && context.remux.items.map(\.url) == [video], "Dropping the folder again without Subfolders removes nothing")
        context.session.recursive = true
        try expect(!context.busy, "Turning on Subfolders waits for the next drop")
        try await drop(context, [nested])
        try expect(context.remux.items.map(\.url) == [video] && context.remux.items[0].title == "Manual title" && !context.remux.items[0].selected,
                   "Dropping a known folder keeps its cards, edits and inclusion without duplicates")
        let added = nested.appendingPathComponent("child/Later.mkv")
        try FileManager.default.copyItem(at: video, to: added)
        try await drop(context, [a])
        try expect(context.remux.items.map(\.url) == [video, a], "A later drop does not scan earlier folders again")
        try await drop(context, [nested])
        try expect(context.remux.items.map(\.url) == [video, a, added], "Dropping the folder again adds only its new file")
        try FileManager.default.removeItem(at: added)
        context.session.recursive = false
        context.remux.clear()
        try expect(context.dropInputs([a]), "Initial Remux file accepted")
        try await waitUntil { !context.busy }
        try expect(context.dropInputs([nested]), "Nested folder accepted alongside an existing Remux file")
        try await waitUntil { !context.busy }
        try expect(!context.session.recursive && context.remux.items.map(\.url) == [a], "An existing Remux list does not trigger automatic recursion")
        context.remux.clear()
        try expect(context.dropInputs([direct.deletingLastPathComponent()]), "Shallow folder accepted")
        try await waitUntil { !context.busy }
        try expect(!context.session.recursive && context.remux.items.map(\.url) == [direct], "A matching direct file avoids recursion")

        context.remux.clear()
        navigation.section = .export
        try await waitUntil { !export.busy && export.items.isEmpty }
        export.clear()
        try expect(export.add([nested], context: context), "Export accepts a nested-only folder")
        try await waitUntil { !export.busy }
        try expect(export.error == nil && context.session.recursive && export.items.map(\.url) == [video], "Empty Export automatically searches subfolders")
        if interactive { try await pressControl("Subfolders", in: window) }
        else { context.session.recursive = false }
        try await waitUntil { !context.session.recursive }
        try expect(!export.busy && export.items.map(\.url) == [video], "Export keeps its sources when Subfolders is turned off")
        export.clear()
        try expect(export.add([a], context: context), "Initial Export file accepted")
        try await waitUntil { !export.busy }
        try expect(export.add([nested], context: context), "Additional Export folder accepted")
        try await waitUntil { !export.busy }
        try expect(!context.session.recursive && export.items.map(\.url) == [a], "An existing Export list does not trigger fallback")

        for tab in [InfoTab.information, .plots, .cuts, .check, .l5] {
            let info = InfoModel(), session = SourceSession()
            info.tab = tab
            session.recursive = false
            try expect(info.acceptDrop([nested], session: session), "Empty Info accepts a folder")
            try await waitUntil { !info.scanning }
            try expect(info.error == nil && session.recursive && info.comparisonSources == [video], "All multi-source Info tabs automatically import nested inputs into an empty list")
            info.clearSources(session); session.recursive = false; info.setInputs([a], session: session)
            try expect(info.acceptDrop([nested], session: session), "Existing Info accepts a folder")
            try await waitUntil { !info.scanning }
            try expect(!session.recursive && info.comparisonSources == [a], "Existing Info sources prevent automatic recursion")
        }
        var noFallback = context.configuration
        noFallback.subfolders = false
        noFallback.searchSubfoldersIfEmpty = false
        let manual = auditContext(context); manual.session = SourceSession(configuration: noFallback)
        try expect(manual.dropInputs([nested]), "Remux accepts a folder with automatic discovery off")
        try await waitUntil { !manual.busy }
        try expect(!manual.session.recursive && manual.remux.items.isEmpty, "The configured fallback switch prevents recursive Remux discovery")
        let manualExport = ExportModel(configuration: noFallback)
        try expect(manualExport.add([nested], context: manual), "Export accepts a folder with automatic discovery off")
        try await waitUntil { !manualExport.busy }
        try expect(!manual.session.recursive && manualExport.items.isEmpty, "Export respects the same fallback setting")
        let manualInfo = InfoModel(configuration: noFallback)
        try expect(manualInfo.acceptDrop([nested], session: manual.session), "Info accepts a folder with automatic discovery off")
        try await waitUntil { !manualInfo.scanning }
        try expect(!manual.session.recursive && manualInfo.comparisonSources.isEmpty, "Info respects the same fallback setting")
        try await checkSingleSourceFolders(root: root, a: a)
        try await checkFolderRecursionChanges(root: root)
        try await checkWatcherFolderScope(context: context, root: root, source: a)
        print("PASS: global Subfolders across workspaces, direct-file fast path, existing lists and manual toolbar overrides")
    }

    @MainActor private static func checkFolderRecursionChanges(root: URL) async throws {
        let nested = root.appendingPathComponent("only-nested")
        let video = nested.appendingPathComponent("child/Nested.mkv")
        let context = await readyModel()
        let export = ExportModel(configuration: context.configuration)
        context.session.recursive = false
        try expect(context.dropInputs([nested]) && export.add([nested], context: context),
                   "Remux and Export can discover the same nested folder concurrently")
        context.session.recursive = true; context.session.recursive = false
        try await waitUntil { !context.busy && !export.busy }
        try expect(!context.session.recursive && context.remux.items.contains { $0.url == video }
                   && export.items.contains { $0.url == video },
                   "Both late scans import their results without undoing a newer shared Subfolders choice")

        for comparison in [false, true] {
            let session = SourceSession(), info = InfoModel(comparison: comparison)
            session.recursive = false
            try expect(info.acceptDrop([nested], session: session), "Info starts recursive fallback discovery")
            session.recursive = true; session.recursive = false
            try await waitUntil { !info.scanning }
            try expect(info.comparisonSources == [video] && !session.recursive,
                       "Info and private Compare preserve the newer global Subfolders choice while importing")
        }

        let folder = root.appendingPathComponent("nested-subtitles")
        let srt = folder.appendingPathComponent("child/Subtitle.srt")
        try FileManager.default.createDirectory(at: srt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "1\n00:00:01,000 --> 00:00:02,000\nSubtitle\n".write(to: srt, atomically: true, encoding: .utf8)
        let subtitles = SubtitleModel()
        try expect(subtitles.acceptDrop([folder], session: context.session), "Subtitles starts recursive fallback discovery")
        context.session.recursive = true; context.session.recursive = false
        try await waitUntil { !subtitles.scanning && !subtitles.anyLoading && !subtitles.busy }
        try expect(subtitles.inputs == [srt] && !context.session.recursive,
                   "Subtitle discovery preserves the newer global Subfolders choice")
    }

    @MainActor private static func checkSingleSourceFolders(root: URL, a: URL) async throws {
        let nested = root.appendingPathComponent("only-nested")
        let video = nested.appendingPathComponent("child/Nested.mkv")
        let folder = root.appendingPathComponent("one"), direct = folder.appendingPathComponent("Only.2024.mkv")
        let child = folder.appendingPathComponent("child/Nested.mkv")
        do {
            let name = "Hybrid"
            let context = await readyModel()
            let hybrid = HybridModel(configuration: context.configuration)
            let drop: ([URL]) -> Bool = { urls in
                hybrid.drop(urls, context: context, detect: false)
            }
            let busy = { hybrid.busy }
            let source = { hybrid.base }
            context.session.recursive = false
            try expect(drop([nested]), name + " accepts a folder with only nested inputs")
            try await waitUntil { !busy() }
            try expect(context.session.recursive && context.session.inputs == [video] && source() == video,
                       name + " imports nested inputs and automatically selects the first matching source")
            context.session.clear(types: InfoModel.types); context.session.recursive = false
            try expect(drop([folder]), name + " accepts a shallow folder")
            try await waitUntil { !busy() }
            try expect(!context.session.recursive && context.session.inputs == [direct] && source() == direct,
                       name + " uses shallow discovery when direct inputs exist")
            hybrid.load(base: a, donor: nil, context: context, detect: false)
            try expect(drop([nested]), name + " accepts folders with an existing manual source")
            try await waitUntil { !busy() }
            try expect(!context.session.recursive && source() == a && !context.session.inputs.contains(video),
                       name + " preserves manual selection and does not enable recursion for an existing list")
            context.session.recursive = true
            try expect(drop([folder]), name + " accepts recursive import")
            try await waitUntil { !busy() }
            let imported = context.session.inputs
            let selected = child
            try expect(imported == [direct, a, child] && source() == selected && hybrid.donor == nil,
                       name + " imports all files; both select the first dropped source locally and preserve the donor")
            try expect(drop([folder]), name + " accepts repeated import")
            try await waitUntil { !busy() }
            try expect(context.session.inputs == imported, name + " deduplicates without reordering shared inputs")
            try expect(drop([root.appendingPathComponent("many")]), name + " accepts a cancellable scan")
            hybrid.cancel(context: context)
            try await waitUntil { !busy() }
            try expect(context.session.inputs == imported && source() == selected && context.lightRunners.isEmpty,
                       name + " cancels import without partial additions or a stuck reading operation")
            try expect(context.logs.allSatisfy { $0.level != .command }, name + " scans folders without reading media metadata for every file")
            let accepted = hybrid.drop([folder], context: context)
            try expect(accepted, name + " accepts normal folder import with metadata detection")
            try await waitUntil { !busy() && !context.analysis.busy }
            let asset = hybrid.asset
            try expect(asset?.url == selected && context.lightRunners.isEmpty,
                       name + " completes metadata detection for its selected input after the scan without getting stuck busy")
        }
        let context = RemuxModel(), hybrid = HybridModel(configuration: context.configuration)
        let b = root.appendingPathComponent("B.2023.mp4"), c = root.appendingPathComponent("C.2022.ts")
        try expect(hybrid.drop([c, c, a, b], context: context, detect: false), "Hybrid accepts a multi-file drop with a duplicate")
        try expect(context.session.inputs == [c, a, b] && hybrid.base == c && hybrid.donor == nil && context.session.infoInputs == [c, a, b],
                   "Distinct batch files enter the shared list in drop order; the first source becomes the input without changing the donor")
        hybrid.setDonor(direct, context: context, detect: false)
        try expect(context.session.inputs == [c, a, b] && context.session.infoInputs == [c, a, b, direct],
                   "Adding only a donor leaves ordinary inputs intact and makes the extra donor visible in Info")
        hybrid.setDonor(nil, context: context, detect: false)
        try expect(context.session.inputs == [c, a, b] && context.session.infoInputs == [c, a, b],
                   "Removing the donor role preserves every source imported as part of the batch")
        let ignored = root.appendingPathComponent("ignored-donor.bin")
        try Data().write(to: ignored)
        try expect(hybrid.drop([direct, ignored], context: context, asDonor: true, detect: false), "Donor accepts its own multi-file drop")
        try expect(hybrid.donor == direct && !context.session.inputs.contains(direct) && !context.session.history.contains(where: { $0.url == ignored }), "Only the first donor is used; remaining files do not enter sources or history")
        let mixed = root.appendingPathComponent("mixed-donor")
        try FileManager.default.createDirectory(at: mixed, withIntermediateDirectories: true)
        let movie = mixed.appendingPathComponent("A.mov"), validDonor = mixed.appendingPathComponent("B.bin")
        try Data().write(to: movie); try Data().write(to: validDonor)
        try expect(hybrid.drop([movie, validDonor], context: context, asDonor: true, detect: false), "Donor drops filter unsupported MOV before selecting a source")
        try expect(hybrid.donor == validDonor && !context.session.history.contains(where: { $0.url == movie }), "Only the first supported donor enters history")
        try expect(hybrid.drop([mixed], context: context, asDonor: true, detect: false), "Donor accepts a mixed folder")
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.error == nil && hybrid.donor == validDonor, "A MOV preceding a supported donor cannot hide it during folder discovery")
        try expect(!hybrid.drop([movie], context: context, asDonor: true, detect: false), "A MOV-only donor drop is rejected without changing sources")
        let movContext = RemuxModel(), movHybrid = HybridModel(configuration: context.configuration)
        movHybrid.load(base: movie, donor: validDonor, context: movContext, detect: false)
        try expect(!movHybrid.canSwap, "A Generate-only MOV cannot swap into the Donor role")
        movHybrid.swap(movContext, detect: false)
        try expect(movHybrid.base == movie && movHybrid.donor == validDonor && movHybrid.error == nil, "An unavailable swap preserves the valid Generate pair")
        hybrid.setDonor(direct, context: context, detect: false)
        hybrid.swap(context, detect: false)
        try expect(hybrid.base == direct && hybrid.donor == c && context.session.inputs == [c, a, b, direct], "Swap appends a donor-only source, keeps the old input and preserves reference order")
        try expect(hybrid.drop([c], context: context, detect: false) && hybrid.base == c && hybrid.donor == direct, "Selecting the opposite field swaps the pair")
        context.synchronizeRemuxInputs()
        let export = ExportModel(configuration: context.configuration); export.synchronizeSources(context)
        context.remux.items[0].selected = false
        try expect(export.items.first(where: { $0.url == c })?.selected == false, "Remux inclusion is immediately shared with Export")
        export.items.first(where: { $0.url == c })!.selected = true
        try expect(context.remux.items[0].selected, "Export inclusion is immediately shared with Remux")
        let watcher = WatcherModel(configuration: context.configuration)
        try expect(watcher.acceptDrop([a, b]) && watcher.folderPath == a.deletingLastPathComponent().path && !watcher.running, "Watcher file drop chooses the containing folder without starting")
        watcher.running = true
        try expect(!watcher.acceptDrop([direct.deletingLastPathComponent()]), "Running Watcher rejects folder replacement")
        try await checkHybridScanSelection(root: root, base: a, donor: b, scanned: direct)
        try checkHybridAutomaticBase(base: a, donor: b, alternate: c)
        print("PASS: Hybrid/Generate folder imports, local batch selection, donor-only roles, shared order, deduplication and cancellation")
    }

    @MainActor private static func checkHybridAutomaticBase(base: URL, donor: URL, alternate: URL) throws {
        let context = RemuxModel(), hybrid = HybridModel(configuration: context.configuration), info = InfoModel()
        context.session.add([base, donor, alternate]); context.session.setDonor(donor)
        hybrid.synchronizeSources(context)
        info.inherit(context.session, detect: false)
        info.setAnalysisReference(donor, session: context.session)
        hybrid.synchronizeSources(context)
        try expect(context.session.inputs.first == donor && hybrid.base == base && hybrid.donor == donor,
                   "Making Donor the Info reference preserves a distinct automatic Hybrid Base")

        hybrid.load(base: alternate, donor: donor, context: context, detect: false)
        info.setAnalysisReference(base, session: context.session)
        hybrid.synchronizeSources(context)
        try expect(hybrid.base == alternate && !hybrid.baseChoice.isAutomatic,
                   "Shared reference changes preserve a manually selected Hybrid Base")
        hybrid.useAutomaticBase(context)
        info.setAnalysisReference(donor, session: context.session)
        hybrid.synchronizeSources(context)
        try expect(hybrid.base == base && hybrid.baseChoice.isAutomatic, "Auto selects the first eligible source after the Donor")
        context.session.remove([base]); hybrid.synchronizeSources(context)
        try expect(hybrid.base == alternate, "Removing automatic Base selects the next source other than Donor")
        context.session.remove([alternate]); hybrid.synchronizeSources(context)
        try expect(hybrid.base == nil && hybrid.donor == donor && context.session.inputs == [donor],
                   "A Donor-only shared list leaves automatic Base empty and preserves the Donor")

        context.session.add([base])
        hybrid.load(base: alternate, donor: donor, context: context, detect: false)
        context.session.remove([alternate]); hybrid.synchronizeSources(context)
        try expect(hybrid.baseChoice.isAutomatic && hybrid.base == base,
                   "Removing a manual Base restores Auto and excludes a leading Donor in the same resolution")
    }

    @MainActor private static func checkHybridScanSelection(root: URL, base: URL, donor: URL, scanned: URL) async throws {
        for scenario in ["new donor", "removed donor", "donor collision", "empty base collision", "donor scan superseded",
                         "donor reselected", "base collision", "noncolliding base", "manual base"] {
            let context = RemuxModel(), hybrid = HybridModel(configuration: context.configuration)
            context.session.recursive = false
            if scenario != "empty base collision" { context.session.add([base]) }
            context.session.setDonor(donor)
            hybrid.synchronizeSources(context)
            if scenario == "manual base" { hybrid.load(base: base, donor: donor, context: context, detect: false) }
            let asDonor = ["donor scan superseded", "donor reselected", "base collision", "noncolliding base", "manual base"].contains(scenario)
            try expect(hybrid.drop([scanned.deletingLastPathComponent()], context: context, asDonor: asDonor, detect: false),
                       "Hybrid starts a real folder scan: " + scenario)
            switch scenario {
            case "new donor", "donor scan superseded": context.session.setDonor(root.appendingPathComponent("C.2022.ts"))
            case "removed donor": context.session.remove([donor])
            case "donor collision", "empty base collision": context.session.setDonor(scanned)
            case "donor reselected":
                context.session.setDonor(scanned); context.session.setDonor(donor)
            case "base collision", "manual base": context.session.makeReference(scanned)
            case "noncolliding base": context.session.makeReference(root.appendingPathComponent("C.2022.ts"))
            default: break
            }
            let latestDonor = context.session.donor
            hybrid.synchronizeSources(context)
            try await waitUntil { !hybrid.busy }
            hybrid.synchronizeSources(context)
            let expectedDonor = ["noncolliding base", "manual base"].contains(scenario) ? scanned : latestDonor
            try expect(context.session.donor == expectedDonor && hybrid.donor == expectedDonor && context.lightRunners.isEmpty,
                       "Folder completion preserves newer role choices: " + scenario)
            if scenario == "empty base collision" {
                try expect(context.session.inputs.isEmpty && hybrid.base == nil, "A newer Donor cannot also become automatic Base")
            } else if !asDonor {
                try expect(context.session.inputs.contains(scanned) && hybrid.base == (scenario == "donor collision" ? base : scanned),
                           "Base scan imports its files without swapping a newer Donor: " + scenario)
            } else if scenario == "base collision" {
                try expect(hybrid.base == scanned, "A Donor scan cannot swap away the newer shared Base")
            } else if scenario == "noncolliding base" {
                try expect(hybrid.base == root.appendingPathComponent("C.2022.ts"), "An unrelated newer Base does not discard the requested Donor")
            } else if scenario == "manual base" {
                try expect(hybrid.base == base, "Shared reference changes preserve a manually chosen Base and the requested Donor")
            }
        }
        for removingBase in [false, true] {
            let context = RemuxModel(), hybrid = HybridModel(configuration: context.configuration)
            let folder = scanned.deletingLastPathComponent(), nested = folder.appendingPathComponent("child/Nested.mkv")
            context.session.recursive = true
            context.session.add(removingBase ? [scanned, base] : [donor, base])
            hybrid.synchronizeSources(context)
            try expect(hybrid.drop([folder], context: context, detect: false), "Start discovery before changing the shared Base")
            if removingBase { context.session.remove([scanned]) }
            else { context.session.makeReference(base) }
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.base == base && hybrid.baseChoice.isAutomatic
                       && context.session.inputs.contains(nested) && context.session.inputs.contains(scanned) == !removingBase,
                       "Older folder discovery respects a later Base removal or reference change")
        }
    }
}
