import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSharedAnalysis(context configured: RemuxModel, root: URL) async throws {
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("shared-analysis"))
        defer { gate.release(); context.analysis.cancel() }
        let sources = ["A.2024.mkv", "B.2023.mp4", "C.2022.ts"].map { root.appendingPathComponent($0) }
        context.session.add(sources)
        let export = ExportModel(configuration: context.configuration)
        let hybrid = HybridModel(configuration: context.configuration)
        let info = InfoModel(configuration: context.configuration)
        info.inherit(context.session)
        context.analysis.synchronize(context, preferred: info.analysisInputs, loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.synchronizeRemuxInputs(); context.remux.items[2].selected = false
        context.inheritRemuxInputs(); export.inherit(context); hybrid.inherit(context)
        try await waitUntil { context.remux.items.first?.status == .reading && export.items.first?.status == .reading && hybrid.busy }
        try expect(context.analysis.busy, "Shared metadata keeps running while another workspace attaches")
        try expect(context.canRun && export.canRun(tools: context.tools), "Run remains available while shared metadata is loading")
        try expect(context.dropInputs([sources[1]]), "Adding sources remains available during shared metadata reading")
        gate.release()
        try await waitUntil {
            !context.busy && !export.busy && !hybrid.busy && !context.analysis.busy
                && context.analysis.reads.count == 3 && textReports(context) == 2
        }
        try expect(context.remux.items.allSatisfy { $0.status == .ready } && export.items.allSatisfy { $0.status == .ready }
                   && hybrid.asset != nil && hybrid.detectionAllowed, "All workspaces receive the shared result")
        try expect(probes(context) == 3, "Attaching workspaces runs one ffprobe per source")
        let count = context.logs.filter { $0.level == .command }.count
        context.inheritRemuxInputs(); export.inherit(context); hybrid.inherit(context)
        try await waitUntil { !context.busy && !export.busy && !hybrid.busy }
        try expect(context.logs.filter { $0.level == .command }.count == count, "Revisiting workspaces reuses the same metadata")
        context.analysis.synchronize(context, preferred: info.analysisInputs, loadAllReports: true)
        try await waitUntil { textReports(context) == 3 && !context.analysis.busy }
        try expect(probes(context) == 3, "Loading remaining reports does not repeat the basic analysis")
        context.analysis.synchronize(context, preferred: [sources[2], sources[0]], loadAllReports: false)
        let inspector = context.inspectorFor(context.tools!, temp: root)
        _ = try await Task.detached { try inspector.fullText(sources[2], runner: ToolRunner()) }.value
        try expect(textReports(context) == 3, "Prefetched text reports are in the shared RAM cache")
        do {
            let previous = ProcessInfo.processInfo.environment["DOVI_REMUXER_CONFIG"]
            setenv("DOVI_REMUXER_CONFIG", root.appendingPathComponent("shared-analysis-settings.json").path, 1)
            defer { if let previous { setenv("DOVI_REMUXER_CONFIG", previous, 1) } else { unsetenv("DOVI_REMUXER_CONFIG") } }
            let commandCount = context.logs.filter { $0.level == .command }.count
            context.configuration.diff.bold.toggle()
            await context.saveSettings()
            context.analysis.synchronize(context, preferred: info.analysisInputs, loadAllReports: true)
            try await waitUntil { !context.analysis.busy }
            try expect(try context.error == nil && Configuration.load().diff == context.configuration.diff
                       && context.logs.filter { $0.level == .command }.count == commandCount,
                       "Saving display settings with unchanged tools keeps source metadata and reports")

            var edited = try Configuration.load()
            edited.diff.bold.toggle()
            try edited.save()
            await context.reloadSettings()
            context.analysis.synchronize(context, preferred: info.analysisInputs, loadAllReports: true)
            try await waitUntil { !context.analysis.busy }
            try expect(context.settingsError == nil && context.configuration.diff == edited.diff
                       && context.logs.filter { $0.level == .command }.count == commandCount,
                       "Reloading display settings with unchanged tools keeps source metadata and reports")
        }
        let subtitle = root.appendingPathComponent("A.2024.en.srt")
        try "1\n00:00:00,000 --> 00:00:00,300\nNearby subtitle\n\n".write(to: subtitle, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: subtitle) }
        try expect(context.dropInputs([sources[0]]), "An explicit source refresh is accepted")
        try await waitUntil { !context.busy && !context.analysis.busy }
        try expect(context.remux.items[0].tracks.contains { $0.source == subtitle } && probes(context) == 3,
                   "Refreshing discovers new nearby SRT while reusing the video metadata")
        try await checkSharedAnalysisQueue(context: configured, root: root, sources: sources)
        try await checkSharedSourceDrops(context: configured, root: root, sources: sources)
        try await checkSharedReportAppend(context: configured, root: root, sources: sources)
        try await checkSharedReportSourceChange(context: configured, root: root, sources: sources)
        try await checkCancelledReadAfterReplacement(context: configured, root: root, sources: sources)
        try await checkSharedAnalysisCancellation(context: configured, root: root, source: sources[0])
        try await checkSharedReport(context: configured, root: root, source: sources[0])
        try await checkRunDuringSharedAnalysis(context: configured, root: root, source: sources[0])
        try await checkCancelRunDuringSharedAnalysis(context: configured, root: root, source: sources[0])
        try await checkSharedAnalysisFailure(context: configured, root: root, fixture: sources[0])
        print("PASS: shared in-flight metadata, workspace state, cached revisits and two-report prefetch")
    }

    @MainActor private static func checkSharedAnalysisQueue(context configured: RemuxModel, root: URL, sources: [URL]) async throws {
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("shared-fifo"))
        defer { gate.release(); context.analysis.cancel() }
        let hybrid = HybridModel(configuration: context.configuration), export = ExportModel(configuration: context.configuration)
        // A workspace requests metadata before AppView synchronizes the shared worker.
        hybrid.load(base: sources[0], donor: nil, context: context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.analysis.synchronize(context, preferred: [sources[0]], loadAllReports: false)
        hybrid.load(base: sources[1], donor: nil, context: context)
        try await waitUntil { hybrid.base == sources[1] }
        context.analysis.synchronize(context, preferred: [sources[1]], loadAllReports: false)
        context.session.add([sources[2]])
        context.analysis.synchronize(context, preferred: [sources[2]], loadAllReports: false)
        context.inheritRemuxInputs(); export.inherit(context)
        try expect(context.remux.items.map(\.url) == sources && export.items.map(\.url) == sources,
                   "Inputs are visible in every shared workspace before their queued analysis starts")
        try expect(probes(context) == 1 && sources.dropFirst().allSatisfy { context.analysis.reads[$0]?.status == .pending },
                   "Adding and selecting more inputs queues metadata instead of starting concurrent reads")
        context.session.makeReference(sources[2])
        context.analysis.synchronize(context, preferred: [sources[2]], loadAllReports: false)
        gate.release()
        try await waitUntil { !context.analysis.busy && !hybrid.busy && !context.busy && !export.busy && textReports(context) == 3 }
        let order = context.logs.filter { $0.level == .command && $0.message.contains("-show_streams") }.compactMap { event in
            sources.first { event.message.contains($0.lastPathComponent) }
        }
        try expect(order == sources, "Metadata preserves insertion order even when the shared reference changes")
        try expect(context.remux.items.allSatisfy { $0.status == .ready } && export.items.allSatisfy { $0.status == .ready },
                   "All queued results reach attached workspace lists")
        try expect(textReports(context) == 3, "Earlier requested reports survive changes to the preferred input")

        let (removedContext, removedGate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("shared-queue-removal"))
        defer { removedGate.release(); removedContext.analysis.cancel() }
        removedContext.session.add(sources)
        let removalExport = ExportModel(configuration: removedContext.configuration)
        removalExport.inherit(removedContext)
        removedContext.analysis.synchronize(removedContext, preferred: [], loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: removedGate.entered.path) && removalExport.items.first?.status == .reading }
        var attached = false
        let removedRead = Task {
            attached = true
            return try await removedContext.analysis.read(sources[1], context: removedContext)
        }
        try await waitUntil { attached }
        removalExport.remove(sources[0]); removalExport.remove(sources[1])
        removedContext.analysis.synchronize(removedContext, preferred: [], loadAllReports: false)
        removedGate.release()
        do { _ = try await removedRead.value; throw DoviRemuxerError("Removed metadata request completed successfully") }
        catch is CancellationError { }
        try await waitUntil { !removedContext.analysis.busy && !removalExport.busy }
        try expect(probes(removedContext) == 2 && sources.prefix(2).allSatisfy { removedContext.analysis.reads[$0] == nil }
                   && removalExport.items.map(\.url) == [sources[2]] && removalExport.items.first?.status == .ready,
                   "Removing active and queued Export sources cancels their requests and continues with the remaining input")
        print("PASS: FIFO source analysis, immediate lists, retained report requests and queued-source removal")
    }

    @MainActor private static func checkSharedSourceDrops(context configured: RemuxModel, root: URL, sources: [URL]) async throws {
        for exporting in [false, true] {
            let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("shared-drops-\(exporting)"))
            defer { gate.release(); context.analysis.cancel() }
            let export = ExportModel(configuration: context.configuration)
            func add(_ source: URL) -> Bool {
                exporting ? export.add([source], context: context) : context.dropInputs([source])
            }
            try expect(add(sources[0]), "The initial drop starts source discovery")
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            for source in sources.dropFirst() {
                try expect(add(source), "A further drop is accepted during metadata analysis")
                try await waitUntil {
                    context.session.inputs.contains(source) && context.analysis.reads[source]?.status == .pending
                }
            }
            context.inheritRemuxInputs(); export.inherit(context)
            try expect(context.remux.items.map(\.url) == sources && export.items.map(\.url) == sources && probes(context) == 1,
                       "Real Remux/Export drops publish new cards before their metadata is read")
            try expect(context.remux.items.last?.status == .pending && export.items.last?.status == .pending,
                       "Workspace cards mirror the shared Queued status")
            gate.release()
            try await waitUntil { !context.busy && !export.busy && !context.analysis.busy }
            let order = context.logs.filter { $0.level == .command && $0.message.contains("-show_streams") }.compactMap { event in
                sources.first { event.message.contains($0.lastPathComponent) }
            }
            try expect(order == sources && context.remux.items.allSatisfy { $0.status == .ready }
                       && export.items.allSatisfy { $0.status == .ready },
                       "Repeated real drops append to one FIFO and all workspace consumers finish")

            let extra = root.appendingPathComponent("Shared append \(exporting).mkv")
            try FileManager.default.copyItem(at: sources[0], to: extra)
            let sidecar = sources[0].deletingPathExtension().appendingPathExtension("de.srt")
            try "1\n00:00:00,000 --> 00:00:00,300\nNew nearby subtitle\n".write(to: sidecar, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: sidecar) }
            context.session.register(sources[0])
            let history = context.session.history.map(\.url)
            try expect(add(extra), "A file can be added after the initial analysis")
            try await waitUntil { !context.busy && !export.busy && !context.analysis.busy }
            let previous = context.remux.items.first { $0.url == sources[0] }
            try expect(previous?.tracks.contains { $0.source == sidecar } == false
                       && context.analysis.reads[extra]?.status == .ready && probes(context) == sources.count + 1,
                       "Appending another file keeps the completed metadata of earlier sources")
            try expect(context.session.history.map(\.url) == [extra] + history,
                       "Appending a file preserves the earlier source history order")
        }
        print("PASS: Remux and Export accept successive drops during analysis and show queued cards immediately")
    }

    @MainActor private static func checkSharedReportAppend(context configured: RemuxModel, root: URL, sources: [URL]) async throws {
        let (context, gate) = try gatedAuditContext(configured, tool: "mediainfo", root: root.appendingPathComponent("shared-report-append"))
        defer { gate.release(); context.analysis.cancel() }
        context.session.add([sources[0]])
        context.analysis.synchronize(context, preferred: [sources[0]], loadAllReports: false)
        try await waitUntil { context.analysis.reporting == sources[0] && FileManager.default.fileExists(atPath: gate.entered.path) }
        context.session.add([sources[1]])
        context.analysis.synchronize(context, preferred: [sources[1]], loadAllReports: false)
        try expect(context.analysis.reporting == sources[0] && context.analysis.reads[sources[1]]?.status == .pending,
                   "A newly added source waits while the current text report finishes")
        gate.release()
        try await waitUntil { !context.analysis.busy && textReports(context) == 2 }
        let inspector = context.inspectorFor(context.tools!, temp: root)
        for source in sources.prefix(2) {
            _ = try await Task.detached { try inspector.fullText(source, runner: ToolRunner()) }.value
        }
        try expect(probes(context) == 2 && textReports(context) == 2, "Both reports finish once and remain available in RAM")
        print("PASS: appending inputs preserves the running text report and caches both results")
    }

    @MainActor private static func checkSharedReportSourceChange(context configured: RemuxModel, root: URL, sources: [URL]) async throws {
        let manager = FileManager.default
        for removing in [false, true] {
            let directory = root.appendingPathComponent("shared-report-source-change-\(removing)")
            let (context, gate) = try gatedAuditContext(configured, tool: "mediainfo", root: directory)
            defer { gate.release(); context.analysis.cancel() }
            let source = directory.appendingPathComponent("Movie.mkv")
            try manager.copyItem(at: sources[0], to: source)
            context.session.add([source, sources[1]])
            context.analysis.synchronize(context, preferred: [source], loadAllReports: false)
            try await waitUntil { context.analysis.reporting == source && manager.fileExists(atPath: gate.entered.path) }
            if removing {
                try manager.removeItem(at: source)
            } else {
                try Data(contentsOf: sources[0]).write(to: source, options: .atomic)
            }
            let currentStamp = try? FileStamp(source)
            gate.release()
            try await waitUntil { !context.analysis.busy && context.analysis.reads[sources[1]]?.status == .ready }
            try expect(context.analysis.reads[source]?.status == (removing ? .failed : .ready)
                       && context.analysis.reads[source]?.stamp == currentStamp,
                       "Report prefetch keeps moving and replaces stale metadata after deletion or replacement")
            if !removing {
                try Data(contentsOf: sources[0]).write(to: source, options: .atomic)
                let replacement = try FileStamp(source)
                context.analysis.synchronize(context, preferred: [source], loadAllReports: false)
                try await waitUntil { context.analysis.reads[source]?.stamp == replacement && !context.analysis.busy }
                try expect(context.analysis.reads[source]?.status == .ready,
                           "Synchronizing reloads a replaced source after its earlier analysis completed")
            }
        }
        print("PASS: replacing or deleting a source during report prefetch does not block the analysis queue")
    }

    @MainActor private static func probes(_ context: RemuxModel) -> Int {
        context.logs.filter { $0.level == .command && $0.message.contains("-show_streams") }.count
    }
    @MainActor private static func textReports(_ context: RemuxModel) -> Int {
        guard let executable = context.tools?.paths["mediainfo"] else { return 0 }
        return context.logs.filter { $0.level == .command && $0.message.contains(executable.path) && !$0.message.contains("--Output=JSON") }.count
    }
    @MainActor private static func checkSharedReport(context configured: RemuxModel, root: URL, source: URL) async throws {
        let (context, gate) = try gatedAuditContext(configured, tool: "mediainfo", root: root.appendingPathComponent("shared-report"))
        defer { gate.release(); context.analysis.cancel() }
        context.session.add([source])
        let info = InfoModel(configuration: context.configuration)
        info.inherit(context.session)
        context.analysis.synchronize(context, preferred: [source], loadAllReports: false)
        try await waitUntil { context.analysis.reporting == source && FileManager.default.fileExists(atPath: gate.entered.path) }
        info.perform(.report, context: context, queue: JobQueue())
        try await waitUntil { info.busy }
        gate.release()
        try await waitUntil { !info.busy && !context.analysis.busy }
        try expect(info.reports.first?.isEmpty == false && textReports(context) == 1,
                   "Info joins a prefetched report without another MediaInfo process")
    }
    @MainActor private static func checkSharedAnalysisCancellation(context configured: RemuxModel, root: URL, source: URL) async throws {
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: root.appendingPathComponent("shared-cancellation"))
        defer { gate.release(); context.analysis.cancel() }
        let queued = root.appendingPathComponent("B.2023.mp4")
        context.session.add([source, queued])
        context.analysis.synchronize(context, preferred: [source], loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.cancelLightOperations()
        try await waitUntil { !context.analysis.busy }
        try expect(context.analysis.reads[source]?.status == .failed && context.analysis.reads[queued]?.status == .failed,
                   "Cancellation exposes retryable states for both active and queued sources")
        let count = probes(context)
        context.analysis.synchronize(context, preferred: [source], loadAllReports: false)
        await Task.yield()
        try expect(probes(context) == count, "Changing workspace does not restart cancelled metadata")
        gate.release()
        context.analysis.retry(source, context: context)
        try await waitUntil { context.analysis.reads[source]?.status == .ready && !context.analysis.busy }
        try expect(probes(context) == count + 1 && context.analysis.reads[queued]?.status == .failed,
                   "Retry starts exactly one read without reviving the rest of the cancelled queue")
    }

    @MainActor private static func checkCancelledReadAfterReplacement(context configured: RemuxModel, root: URL, sources: [URL]) async throws {
        let directory = root.appendingPathComponent("shared-cancel-replaced")
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
        defer { gate.release(); context.analysis.cancel() }
        let source = directory.appendingPathComponent("Movie.mkv")
        try FileManager.default.copyItem(at: sources[0], to: source)
        context.session.add([sources[0], source])
        context.analysis.synchronize(context, preferred: [], loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        try Data(contentsOf: sources[0]).write(to: source, options: .atomic)

        var attached = false, cancelled = false
        let read = Task {
            attached = true
            do { _ = try await context.analysis.read(source, context: context) }
            catch is CancellationError { cancelled = true }
        }
        defer { read.cancel() }
        try await waitUntil { attached }
        read.cancel()
        try await waitUntil { cancelled }
        try expect(context.analysis.reads[sources[0]]?.status == .reading,
                   "A cancelled consumer exits without stopping the preceding shared read")
        gate.release()
        try await waitUntil { !context.analysis.busy }
        let metadata = try await context.analysis.read(source, context: context)
        try expect(metadata.stamp == FileStamp(source), "The replacement can still be read after cancellation")
        print("PASS: cancelling a metadata waiter for a replaced file leaves shared analysis responsive")
    }

    @MainActor private static func checkRunDuringSharedAnalysis(context configured: RemuxModel, root: URL, source: URL) async throws {
        for exporting in [false, true] {
            let directory = root.appendingPathComponent("shared-run-\(exporting)")
            let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
            defer { gate.release(); context.analysis.cancel() }
            let queue = JobQueue(), export = ExportModel(configuration: context.configuration)
            context.remux.outputPath = directory.appendingPathComponent("output").path
            export.outputPath = directory.appendingPathComponent("output").path
            export.options.kinds = [.mp3]; export.options.audioLanguages.all = true
            context.session.add([source])
            if exporting { export.inherit(context) } else { context.inheritRemuxInputs() }
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            try expect(exporting ? export.canRun(tools: context.tools) : context.canRun, "Run is available during metadata loading")
            let submission = Task {
                if exporting { export.submit(context: context, queue: queue) }
                else { try await context.enqueueRemux(queue: queue) }
            }
            try await waitUntil { exporting ? export.submitting : context.preparingSubmission }
            try expect(queue.jobs.isEmpty, "Run waits for the existing metadata read")
            gate.release()
            try await submission.value
            try await waitUntil { !context.busy && !export.busy }
            try expect(queue.jobs.count == 1 && probes(context) == 1,
                       "One Run queues the prepared job without a second ffprobe")
        }
    }

    @MainActor private static func checkCancelRunDuringSharedAnalysis(context configured: RemuxModel, root: URL, source: URL) async throws {
        for exporting in [false, true] {
            let directory = root.appendingPathComponent("cancel-shared-run-\(exporting)")
            let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
            defer { gate.release(); context.analysis.cancel() }
            let queue = JobQueue(), export = ExportModel(configuration: context.configuration)
            context.remux.outputPath = directory.appendingPathComponent("output").path
            export.outputPath = directory.appendingPathComponent("output").path
            export.options.kinds = [.mp3]; export.options.audioLanguages.all = true
            context.session.add([source])
            context.synchronizeRemuxInputs()
            export.synchronizeSources(context)
            context.analysis.synchronize(context, preferred: [], loadAllReports: false)
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            let submission = Task {
                if exporting { export.submit(context: context, queue: queue) }
                else { try await context.enqueueRemux(queue: queue) }
            }
            defer { submission.cancel() }
            try await waitUntil {
                exporting ? export.submitting && export.items.first?.status == .reading
                    : context.preparingSubmission && context.remux.items.first?.status == .reading
            }
            if exporting { export.cancel() } else { context.cancel() }
            try await waitUntil { exporting ? !export.submitting : !context.preparingSubmission }
            try expect(context.analysis.reads[source]?.status == .reading && queue.jobs.isEmpty,
                       "Scoped cancellation frees Run before the shared metadata reader finishes")
            gate.release()
            do { try await submission.value; try expect(exporting, "Cancelled Remux submission must report cancellation") }
            catch is CancellationError { try expect(!exporting, "Cancelled Export leaves its own submission task") }
            try await waitUntil { context.analysis.reads[source]?.status == .ready }
            try expect(probes(context) == 1 && queue.jobs.isEmpty,
                       "Cancelling Run preserves the original read for other workspaces without queuing an output")
        }
    }

    @MainActor private static func checkSharedAnalysisFailure(context configured: RemuxModel, root: URL, fixture: URL) async throws {
        let directory = root.appendingPathComponent("shared-failure")
        let (context, gate) = try gatedAuditContext(configured, tool: "ffprobe", root: directory)
        defer { gate.release(); context.analysis.cancel() }
        let source = directory.appendingPathComponent("Recover.mkv")
        try Data("Invalid movie".utf8).write(to: source)
        context.session.add([source])
        let export = ExportModel(configuration: context.configuration), hybrid = HybridModel(configuration: context.configuration)
        context.analysis.synchronize(context, preferred: [], loadAllReports: false)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.inheritRemuxInputs(); export.inherit(context); hybrid.inherit(context)
        try await waitUntil { context.busy && export.busy && hybrid.busy }
        gate.release()
        try await waitUntil { !context.busy && !export.busy && !hybrid.busy && !context.analysis.busy }
        try expect(context.remux.items[0].status == .failed && export.items[0].status == .failed && !hybrid.sourceIssues.isEmpty,
                   "A shared tool failure reaches every workspace")
        context.inheritRemuxInputs(); export.inherit(context); hybrid.inherit(context)
        try expect(!context.busy && !export.busy && !hybrid.busy && probes(context) == 1,
                   "Revisiting a failed source waits for an explicit retry")
        try Data(contentsOf: fixture).write(to: source, options: .atomic)
        context.analysis.retry(source, context: context)
        context.inheritRemuxInputs(); export.inherit(context)
        try expect(context.remux.items[0].status == .pending && export.items[0].status == .pending
                   && context.remux.items[0].error == nil && export.items[0].error == nil,
                   "Retrying shared analysis immediately replaces stale errors with queued states in every list")
        try await waitUntil { context.analysis.reads[source]?.status == .ready && !context.analysis.busy }
        context.inheritRemuxInputs(); export.inherit(context); hybrid.inherit(context)
        try await waitUntil { !context.busy && !export.busy && !hybrid.busy }
        try expect(context.remux.items[0].asset != nil && export.items[0].asset != nil && hybrid.asset != nil && probes(context) == 2,
                   "Retrying a repaired source updates all workspaces with one new read")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 2)], ofItemAtPath: source.path)
        let updatedStamp = try FileStamp(source)
        context.analysis.synchronize(context, preferred: [], loadAllReports: false)
        try await waitUntil { context.analysis.reads[source]?.stamp == updatedStamp && context.analysis.reads[source]?.status == .ready && !context.analysis.busy }
        try expect(probes(context) == 3, "A changed source is reanalyzed when shared inputs synchronize")
    }
}
