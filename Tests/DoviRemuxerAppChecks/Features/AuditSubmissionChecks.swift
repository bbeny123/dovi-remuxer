import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubmissionChanges(context configured: RemuxModel, root: URL) async throws {
        let fm = FileManager.default, fixture = root.appendingPathComponent("A.2024.mkv")
        for exporting in [false, true] {
            let mutations = ["unchanged", "selection", "replacement", "output", "working", "subfolder", "tools", "same-tools", "rpu"] + (exporting ? [] : ["sidecars", "identification"])
            for mutation in mutations {
                let directory = root.appendingPathComponent("submission-\(exporting)-\(mutation)")
                let late = mutation == "identification"
                let (context, gate) = try gatedAuditContext(configured, tool: late ? "mkvmerge" : "ffprobe", root: directory, pauseAt: late ? 1 : 2)
                defer { gate.release() }
                context.configuration.tempDirectory = directory.appendingPathComponent("work").path
                context.configuration.storage.outputDirectory = directory.appendingPathComponent("output").path
                context.configuration.rememberOutputDirectory = false
                context.configuration.remux.rpu.enabled = false; context.configuration.remux.useDetectedL5 = false
                context.configuration.remux.keepAttachments = false
                context.directories = DirectorySession(configuration: context.configuration)
                context.remux = RemuxWorkspace(configuration: context.configuration, directories: context.directories.remux)
                let exports = ExportModel(configuration: context.configuration, directories: context.directories.export)
                exports.options.kinds = [.png]; exports.automaticPictures = false; exports.pictureTimes = "0"
                let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
                for source in [a, b] { try fm.copyItem(at: fixture, to: source) }
                // Warm B before adding A: every newly added source now joins the FIFO.
                context.session.add([b]); context.synchronizeRemuxInputs(); exports.synchronizeSources(context)
                context.detectRemuxSource(b)
                try await waitUntil { !context.busy }
                exports.analyze([b], context: context)
                try await waitUntil { !exports.busy }
                context.session.add([a]); context.session.makeReference(a)
                context.synchronizeRemuxInputs(); exports.synchronizeSources(context)
                try expect(context.remux.items[1].status == .ready && exports.items[1].status == .ready,
                           "The unselected second source is already ready in both workspaces")
                context.remux.items[0].selected = true; context.remux.items[1].selected = false
                let queue = JobQueue()
                let attempt: Task<Void, Error>?
                if exporting { exports.submit(context: context, queue: queue); attempt = nil }
                else { attempt = Task { try await context.enqueueRemux(queue: queue) } }
                try await waitUntil { fm.fileExists(atPath: gate.entered.path) }
                switch mutation {
                case "selection":
                    if exporting { context.remux.items[1].selected = true }
                    else { exports.items[1].selected = true }
                case "replacement": context.session.remove([a]); context.session.add([a])
                case "output":
                    if exporting { context.remux.outputPath = directory.appendingPathComponent("changed-output").path }
                    else { exports.outputPath = directory.appendingPathComponent("changed-output").path }
                case "working":
                    if exporting { context.remux.tempPath = directory.appendingPathComponent("changed-work").path }
                    else { exports.tempPath = directory.appendingPathComponent("changed-work").path }
                case "subfolder":
                    if exporting { context.remux.createSubfolder.toggle() }
                    else { exports.createSubfolder.toggle() }
                case "tools": context.tools = configured.tools
                case "same-tools": context.tools = try Tools(configuration: context.configuration)
                case "rpu": context.configuration.findRPUAtSource.toggle()
                case "sidecars": context.configuration.copyExternalSRT.toggle()
                case "identification": exports.items[0].selected = false
                default: break
                }
                gate.release()
                let result = await attempt?.result ?? .success(())
                try await waitUntil { !context.busy && !exports.busy }
                if mutation == "unchanged" {
                    if case .failure(let error) = result { throw error }
                    try await waitUntil { !queue.hasWork }
                    try expect(exports.error == nil && queue.jobs.count == 1 && queue.jobs[0].status == .done,
                               "Unchanged \(exporting ? "Export" : "Remux") preflight queues and completes exactly the selected source: \(exports.error ?? queue.jobs.first?.error ?? exports.status)")
                } else {
                    let message: String?
                    if exporting { message = exports.error }
                    else if case .failure(let error) = result { message = error.localizedDescription }
                    else { message = nil }
                    try expect(queue.jobs.isEmpty && message == "Inputs or settings changed. Run again.",
                               "\(exporting ? "Export" : "Remux") rejects \(mutation) drift before queueing")
                    if mutation == "same-tools" {
                        let item = exporting ? exports.items[0].asset : context.remux.items[0].asset
                        try expect(item == nil, "An obsolete metadata read cannot populate the next Run's source cache")
                    }
                    if mutation == "output" || mutation == "same-tools" {
                        if exporting { exports.submit(context: context, queue: queue) }
                        else { try await context.enqueueRemux(queue: queue) }
                        try await waitUntil { !context.busy && !exports.busy && !queue.hasWork }
                        try expect(queue.jobs.count == 1 && queue.jobs[0].status == .done,
                                   "Explicit Run accepts current settings and reads any missing metadata")
                    }
                }
            }
        }
        print("✓ Remux/Export Run preflight rejects changed inclusions, selection, paths and processing settings.")
    }
}
