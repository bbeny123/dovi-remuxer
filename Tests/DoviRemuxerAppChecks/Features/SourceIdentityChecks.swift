import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkReplacedBatchSources(context configured: RemuxModel, root: URL) async throws {
        for exporting in [false, true] {
            // Remux reads whole batches only by inheriting them.
            for inherit in exporting ? [false, true] : [true] {
                for replaceBeforeRead in [false, true] {
                    let directory = root.appendingPathComponent("batch-identity-\(exporting)-\(inherit)-\(replaceBeforeRead)")
                    let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
                    defer { gate.release() }
                    let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
                    for source in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
                    let export = ExportModel(configuration: context.configuration)
                    context.session.add([a, b])
                    context.synchronizeRemuxInputs(); export.synchronizeSources(context)
                    let original = context.session.sourceInclusion(b)
                    if inherit {
                        if exporting { export.inherit(context) } else { context.inheritRemuxInputs() }
                    } else {
                        export.analyzeSelected(context: context)
                    }
                    if !replaceBeforeRead { try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) } }

                    context.session.remove([b]); context.session.add([b])
                    context.synchronizeRemuxInputs(); export.synchronizeSources(context)
                    let replacement = context.session.sourceInclusion(b)
                    replacement.selected = replaceBeforeRead
                    try expect(replacement !== original, "Re-adding a source creates a new inclusion")
                    if replaceBeforeRead { try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) } }
                    gate.release()
                    try await waitUntil { exporting ? !export.busy : !context.busy }
                    let loaded = exporting ? export.items.first { $0.url == b }?.asset : context.remux.items.first { $0.url == b }?.asset
                    try expect(loaded == nil, "An old analysis batch cannot adopt a re-added source, even before its Task starts")

                    if exporting { export.inherit(context, deferredOnly: true) }
                    else { context.inheritRemuxInputs(deferredOnly: true) }
                    try await waitUntil { exporting ? !export.busy : !context.busy }
                    let inherited = exporting ? export.items.first { $0.url == b }?.asset : context.remux.items.first { $0.url == b }?.asset
                    try expect(inherited?.url == b && replacement.selected == replaceBeforeRead,
                               "A replacement gets its own deferred read without changing inclusion")
                }
            }
        }
        for exporting in [false, true] {
            let directory = root.appendingPathComponent("batch-removal-\(exporting)")
            let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
            defer { gate.release() }
            let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
            for source in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
            let export = ExportModel(configuration: context.configuration)
            context.session.add([a, b])
            context.synchronizeRemuxInputs(); export.synchronizeSources(context)
            if exporting { export.inherit(context) } else { context.inheritRemuxInputs() }
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            context.session.remove([a])
            context.synchronizeRemuxInputs(); export.synchronizeSources(context)
            gate.release()
            try await waitUntil { exporting ? !export.busy : !context.busy }
            let status = exporting ? export.items.first?.status : context.remux.items.first?.status
            try expect(status == .ready, "Removing the source being read leaves the rest of its batch running")
        }
        try await checkReplacedFolderSources(context: configured, root: root)
        print("✓ Metadata batches and folder refreshes preserve replacement source identities.")
    }

    @MainActor private static func checkReplacedFolderSources(context configured: RemuxModel, root: URL) async throws {
        for exporting in [false, true] {
            let directory = root.appendingPathComponent("folder-identity-\(exporting)")
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("nested"), withIntermediateDirectories: true)
            let a = directory.appendingPathComponent("A.mkv")
            let b = directory.appendingPathComponent("nested/B.mkv"), c = directory.appendingPathComponent("nested/C.mkv")
            for source in [a, b, c] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
            let context = modelCopy(configured), export = ExportModel(configuration: configured.configuration)
            context.session.recursive = true
            if exporting { export.add([directory], context: context) }
            else { context.dropInputs([directory]) }
            try await waitUntil { exporting ? !export.busy : !context.busy }
            try expect(Set(context.session.inputs) == Set([a, b, c]), "Recursive discovery includes both nested sources")

            if exporting { export.add([directory], context: context) }
            else { context.dropInputs([directory]) }
            // Replace B after launch, before the asynchronous scan can publish its results.
            context.session.remove([a, b]); context.session.add([b])
            context.synchronizeRemuxInputs(); export.synchronizeSources(context)
            let replacement = context.session.sourceInclusion(b)
            try await waitUntil { exporting ? !export.busy : !context.busy }
            let loaded = exporting ? export.items.first { $0.url == b }?.asset : context.remux.items.first { $0.url == b }?.asset
            try expect(Set(context.session.inputs) == Set([b, c]) && context.session.sourceInclusion(b) === replacement && replacement.selected && loaded == nil,
                       "A stale scan never resurrects a removed source or analyzes its replacement")
            if exporting { export.inherit(context, deferredOnly: true) }
            else { context.inheritRemuxInputs(deferredOnly: true) }
            try await waitUntil { exporting ? !export.busy : !context.busy }
            let inherited = exporting ? export.items.first { $0.url == b }?.asset : context.remux.items.first { $0.url == b }?.asset
            try expect(inherited?.url == b, "The replacement remains available to its own deferred analysis")
        }
    }
}
