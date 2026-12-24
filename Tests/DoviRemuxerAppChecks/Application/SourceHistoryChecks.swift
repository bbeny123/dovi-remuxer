import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSourceHistory(context: RemuxModel, sources: [URL], extra: URL) async throws {
        try await checkSourceControls(context: context, sources: sources)
        try checkDiscardedTemporarySource(root: extra.deletingLastPathComponent(), source: sources[0])
        let local = RemuxModel(), queue = JobQueue(), navigation = CheckNavigation()
        try checkAuxiliaryNavigation()
        try await checkQueueCounter(queue, context: context, source: sources[0])
        let configuration = context.configuration
        local.configuration = configuration; local.tools = context.tools
        local.remux = RemuxWorkspace(configuration: configuration)
        let info = InfoModel(configuration: configuration), comparison = InfoModel(configuration: configuration, comparison: true)
        let export = ExportModel(configuration: configuration), hybrid = HybridModel(configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: AppView(model: local, queue: queue,
            section: Binding(get: { navigation.section }, set: { navigation.section = $0 }), info: info, comparison: comparison,
            export: export, hybrid: hybrid))
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await waitUntil { NSApp.isActive && window.isKeyWindow }
        window.contentView?.layoutSubtreeIfNeeded()
        // SwiftUI drops onChange actions for good after a few changes of one value in the same display frame.
        // Leave a frame between steps, as they come much faster here than from a user.
        func waitForSharedSources(line: UInt = #line, _ condition: () -> Bool) async throws {
            do {
                try await waitUntil(line: line) {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return condition()
                }
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                let sessionNames = local.session.inputs.map(\.lastPathComponent)
                let exportNames = export.items.map { $0.url.lastPathComponent }
                let infoNames = info.comparisonSources.map(\.lastPathComponent)
            throw DoviRemuxerError("\(error.localizedDescription) Session: \(sessionNames); Export: \(exportNames); Info: \(infoNames); Hybrid Base: \(hybrid.base?.lastPathComponent ?? "–"); Session Donor: \(local.session.donor?.lastPathComponent ?? "–")")
            }
        }

        try expect(local.dropInputs(Array(sources.prefix(2))), "Initial Remux sources are accepted")
        try await waitForSharedSources { !local.busy && export.items.count == 2 && info.comparisonSources.count == 2 }
        local.remux.items[0].filename = "Manual output"
        local.remux.items[1].selected = false
        export.items[1].selected = false
        local.session.register(sources[2])
        try expect(local.session.availableHistory(excluding: local.session.inputs, types: Batch.inputExtensions).contains { $0.url == sources[2] },
                   "An unloaded historical source is offered")
        try expect(local.dropInputs([sources[2]]), "History appends to Remux")
        try await waitForSharedSources { !local.busy && export.items.count == 3 && info.comparisonSources.count == 3 }
        try expect(local.session.inputs == sources && local.remux.items.map(\.url) == sources && export.items.map(\.url) == sources,
                   "Active and inactive views follow the same ordered list")
        try expect(local.remux.items[0].filename == "Manual output" && !local.remux.items[1].selected && !export.items[1].selected,
                   "History preserves each module's per-source drafts and checked states")
        let alias = sources[1].deletingLastPathComponent().appendingPathComponent("alias.mp4")
        local.session.add([alias])
        try expect(local.session.inputs == sources, "A symlink cannot duplicate an existing source")
        try expect(local.session.availableHistory(excluding: [alias], types: ["mp4", "ts"]).map(\.url) == [sources[2]],
                   "Input history hides unsupported types and excludes a loaded source even through its symlink")
        try expect(export.add([extra], context: local), "Export appends to the shared list")
        try await waitForSharedSources { !export.busy && !local.busy && local.remux.items.count == 4 && info.comparisonSources.count == 4 }
        try expect(local.session.inputs == sources + [extra], "Export adds at the end without publishing a replacement list")

        try expect(hybrid.base == sources[0] && info.captureSource == sources[0],
                   "Hybrid and L5 initially use the first eligible source")
        info.setAnalysisReference(sources[1], session: local.session)
        try await waitForSharedSources { hybrid.base == sources[1] && info.captureSource == sources[1] }
        try expect(local.session.inputs == [sources[1], sources[0], sources[2], extra] && export.items.first?.url == sources[1],
                   "Changing the Info reference reorders all shared views and automatic selections")
        hybrid.load(base: sources[0], donor: nil, context: local, detect: false)
        info.setCaptureInput(sources[0], session: local.session)
        local.session.makeReference(sources[2])
        try await waitForSharedSources { info.analysisReference == sources[2] && export.items.first?.url == sources[2] }
        try expect(hybrid.base == sources[0] && info.captureSource == sources[0],
                   "Manual choices stay pinned when another view changes the reference")
        info.removeComparisonInput(sources[0], session: local.session)
        try await waitForSharedSources { hybrid.base == sources[2] && info.captureSource == sources[2] }
        try expect(hybrid.baseChoice.isAutomatic && info.captureChoice.isAutomatic
                   && !local.remux.items.contains { $0.url == sources[0] } && !export.items.contains { $0.url == sources[0] },
                   "Removing a pinned source resets Auto and removes that source everywhere")
        local.session.add([sources[0]])
        try await waitForSharedSources { local.remux.items.count == 4 }
        try expect(info.captureChoice.isAutomatic, "Re-adding a removed source does not restore an old pin")
        hybrid.load(base: sources[1], donor: nil, context: local, detect: false); hybrid.useAutomaticBase(local)
        info.setCaptureInput(sources[1], session: local.session); info.useAutomaticCapture(local.session)
        try expect(hybrid.base == sources[2] && info.captureSource == sources[2], "Each single-source view can explicitly return to Auto")

        let donor = sources[0].deletingLastPathComponent().appendingPathComponent("isolated-donor.bin")
        defer { try? FileManager.default.removeItem(at: donor) }
        try Data("donor fixture".utf8).write(to: donor)
        hybrid.setDonor(donor, context: local, detect: false)
        try await waitForSharedSources { info.comparisonSources.contains(donor) }
        try expect(!local.session.inputs.contains(donor) && !export.items.contains { $0.url == donor } && hybrid.donor == donor,
                   "A separate donor appears only as an Info role, outside the shared input list")
        local.session.add([donor])
        try await waitForSharedSources { export.items.contains { $0.url == donor } }
        try expect(info.comparisonSources.filter { $0 == donor }.count == 1, "A donor that is also a shared source has one Info row")
        local.session.setDonor(nil)
        try await waitForSharedSources { hybrid.donor == nil }
        try expect(info.comparisonSources.contains(donor), "Removing only the donor role preserves an ordinary shared source")
        hybrid.setDonor(donor, context: local, detect: false)
        info.removeComparisonInput(donor, session: local.session)
        try await waitForSharedSources { hybrid.donor == nil && !info.comparisonSources.contains(donor) }
        try expect(local.session.donor == nil && !local.session.inputs.contains(donor), "Removing a source clears both its shared entry and donor assignment")

        comparison.setInputs([sources[1], donor], session: local.session)
        comparison.comparisonReference = donor
        comparison.setComparisonShift("12", source: donor)
        let shared = local.session.inputs
        info.removeComparisonInput(sources[1], session: local.session)
        try await waitForSharedSources { !export.items.contains { $0.url == sources[1] } }
        try expect(comparison.comparisonSources == [sources[1], donor] && comparison.comparisonReference == donor,
                   "Removing a shared source cannot alter RPU Compare's independent list or reference")
        comparison.removeComparisonInput(donor, session: local.session)
        try expect(local.session.inputs == shared.filter { $0 != sources[1] } && !local.session.inputs.contains(donor),
                   "RPU Compare removal never removes or adds main-session inputs")
        try expect(local.session.manualShift(sources[1], donor) == nil, "Comparison shifts never leak into the main session")

        local.session.add([donor])
        try await waitForSharedSources { export.items.contains { $0.url == donor } && info.comparisonSources.contains(donor) }
        // The intermediate Info update must be reconciled even when the session list matches the previous render.
        info.removeComparisonInput(donor, session: local.session)
        local.session.add([donor])
        try await waitForSharedSources { info.comparisonSources.contains(donor) }
        local.remux.clear()
        try expect(local.session.inputs == [donor], "Remux Clear removes only Remux-supported types from the session")
        try await waitForSharedSources {
            export.items.map(\.url) == [donor] && info.comparisonSources == [donor] && hybrid.base == donor && info.captureSource == nil
        }
        let missing = extra.deletingLastPathComponent().appendingPathComponent("offline.mkv")
        local.session.add([missing])
        try await waitForSharedSources { local.remux.items.contains { $0.url == missing } }
        try expect(local.session.inputs.contains(missing), "A missing ordinary source remains visible instead of silently disappearing")
        try expect(local.logs.allSatisfy { $0.level != .command || $0.stage == LogStage.metadata },
                   "Source synchronization shares metadata analysis without extracting or processing RPU")
        try await checkNavigationControls(window: window, navigation: navigation, queue: queue)
        print("PASS: authoritative sources, additive history, canonical deduplication, cross-view removal, Auto/manual choices, donor roles and isolated comparison")
    }

    @MainActor private static func checkDiscardedTemporarySource(root: URL, source: URL) throws {
        let working = root.appendingPathComponent("source-cleanup")
        let folder = TemporaryStorage.namespace(working).appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: working) }
        let file = folder.appendingPathComponent("generated.hevc")
        try Data([1]).write(to: file)
        let session = SourceSession()
        session.add([source, file]); session.setDonor(file)
        session.sourceInclusion(file).selected = false
        try FileManager.default.removeItem(at: file)
        session.discardMissingTemporarySources(in: working)
        try expect(session.inputs == [source] && session.donor == nil && !session.history.contains { $0.url == file },
                   "Cleaned temporary sources lose shared entries, donor roles and history without removing ordinary inputs")
        try Data([2]).write(to: file)
        session.add([file])
        try expect(session.sourceInclusion(file).selected, "Recreated temporary sources start selected instead of retaining a removed source's exclusion")
    }
}
