import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkDeferredInheritedSources(context configured: RemuxModel, root: URL) async throws {
        try await concurrently([false, true]) { exporting in
            for cancelled in [false, true] {
                let directory = root.appendingPathComponent("inherit-late-\(exporting)-\(cancelled)")
                let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
                defer { gate.release() }
                let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
                for source in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
                let export = ExportModel(configuration: context.configuration)
                if exporting { export.add([a], context: context) }
                else { context.dropInputs([a]) }
                try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }

                context.session.add([b])
                if exporting { export.inherit(context) }
                else { context.inheritRemuxInputs() }
                if cancelled {
                    if exporting { export.cancel() } else { context.cancel() }
                }
                gate.release()
                try await waitUntil { exporting ? !export.busy : !context.busy }
                if exporting { export.inherit(context, deferredOnly: true) }
                else { context.inheritRemuxInputs(deferredOnly: true) }
                try await waitUntil { exporting ? !export.busy : !context.busy }
                let first = exporting ? export.items.first { $0.url == a }?.asset : context.remux.items.first { $0.url == a }?.asset
                let second = exporting ? export.items.first { $0.url == b }?.asset : context.remux.items.first { $0.url == b }?.asset
                try expect(second?.url == b, "The active workspace analyzes a source inherited during another read")
                try expect((first == nil) == cancelled, "Deferred inheritance does not retry the cancelled original batch")
                if exporting { export.inherit(context, deferredOnly: true) }
                else { context.inheritRemuxInputs(deferredOnly: true) }
                try expect(exporting ? !export.busy : !context.busy, "An idle callback does not restart completed or cancelled reads")
            }
            try await checkInheritedCacheReuse(context: configured, root: root, exporting: exporting)
        }
        try await checkHybridInheritedSources(context: configured, root: root)
        try await checkHybridInheritedIdentity(context: configured, root: root)
        try await checkHybridDonorReferenceDuringAnalysis(context: configured, root: root)
    }

    @MainActor private static func checkInheritedCacheReuse(context configured: RemuxModel, root: URL, exporting: Bool) async throws {
        let directory = root.appendingPathComponent("inherit-cache-\(exporting)")
        let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv"), c = directory.appendingPathComponent("C.mkv")
        for source in [a, b, c] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
        let export = ExportModel(configuration: context.configuration)
        if exporting { export.add([a], context: context) } else { context.dropInputs([a]) }
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        context.session.add([b, c])
        if exporting { export.inherit(context) } else { context.inheritRemuxInputs() }
        gate.release()
        try await waitUntil { exporting ? !export.busy : !context.busy }
        guard let tools = context.tools else { throw DoviRemuxerError("Missing inheritance tools") }
        let temp = try exporting ? export.directories.workingDirectory : context.remux.directories.workingDirectory
        let inspector = context.inspectorFor(tools, temp: temp)
        _ = try await Task.detached { try inspector.inspect(c, runner: ToolRunner(timeout: 20)) }.value
        if exporting { export.inherit(context, deferredOnly: true) } else { context.inheritRemuxInputs(deferredOnly: true) }
        try await waitUntil { exporting ? !export.busy : !context.busy }
        let missing = exporting ? export.items.first { $0.url == b }?.status : context.remux.items.first { $0.url == b }?.status
        let cached = exporting ? export.items.first { $0.url == c }?.asset : context.remux.items.first { $0.url == c }?.asset
        try expect(missing == .ready && cached?.url == c, "Inheritance reads missing metadata while reusing cached sources")
        try expect(!context.logs.contains { $0.level == .command && $0.tool == "ffprobe" && $0.source == c }, "Cached metadata starts no ffprobe")
        if exporting { export.inherit(context, deferredOnly: true) } else { context.inheritRemuxInputs(deferredOnly: true) }
        try expect(exporting ? !export.busy : !context.busy, "An idle callback does not repeat completed metadata")
    }

    @MainActor private static func checkHybridInheritedSources(context configured: RemuxModel, root: URL) async throws {
        try await concurrently([false, true]) { changed in
            let directory = root.appendingPathComponent("inherit-hybrid-\(changed)")
            let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
            defer { gate.release() }
            let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
            for source in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
            let hybrid = HybridModel(configuration: context.configuration)
            context.session.add([a])
            hybrid.inherit(context)
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            if changed { context.session.add([b]); context.session.makeReference(b); hybrid.synchronizeSources(context) }
            hybrid.runner?.cancel()
            gate.release()
            try await waitUntil { !hybrid.busy }
            hybrid.inherit(context, deferredOnly: true)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.base == (changed ? b : a) && hybrid.asset?.url == (changed ? b : nil),
                       "Hybrid analyzes a newly inherited automatic Base without retrying its unchanged cancelled Base")
            hybrid.inherit(context, deferredOnly: true)
            try expect(!hybrid.busy, "Hybrid consumes inherited changes once")
        }
        let context = modelCopy(configured), hybrid = HybridModel(configuration: configured.configuration)
        let source = root.appendingPathComponent("A.2024.mkv")
        context.session.add([source])
        hybrid.inherit(context, deferredOnly: true)
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.asset?.url == source, "A background folder scan supplies metadata to an already visible empty Hybrid workspace")
    }

    @MainActor private static func checkHybridDonorReferenceDuringAnalysis(context configured: RemuxModel, root: URL) async throws {
        let directory = root.appendingPathComponent("inherit-hybrid-donor-reference")
        let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
        defer { gate.release() }
        let base = directory.appendingPathComponent("Base.mkv"), donor = directory.appendingPathComponent("Donor.mkv")
        for source in [base, donor] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
        context.session.add([base, donor]); context.session.setDonor(donor)
        let hybrid = HybridModel(configuration: context.configuration), info = InfoModel()
        hybrid.inherit(context)
        try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
        info.inherit(context.session)
        info.setAnalysisReference(donor, session: context.session)
        hybrid.synchronizeSources(context)
        gate.release()
        try await waitUntil { !hybrid.busy }
        try expect(hybrid.base == base && hybrid.asset?.url == base && hybrid.donorAsset?.url == donor && context.lightRunners.isEmpty,
                   "Promoting Donor in Info during analysis keeps the distinct Hybrid pair and publishes its valid metadata")
    }

    @MainActor private static func checkHybridInheritedIdentity(context configured: RemuxModel, root: URL) async throws {
        try await concurrently([false, true]) { automatic in
            let directory = root.appendingPathComponent("inherit-hybrid-identity-\(automatic)")
            let (context, gate) = try gatedModel(configured, tool: "ffprobe", root: directory)
            defer { gate.release() }
            let a = directory.appendingPathComponent("A.mkv"), b = directory.appendingPathComponent("B.mkv")
            for source in [a, b] { try FileManager.default.copyItem(at: root.appendingPathComponent("A.2024.mkv"), to: source) }
            let hybrid = HybridModel(configuration: context.configuration)
            hybrid.load(base: a, donor: nil, context: context)
            try await waitUntil { FileManager.default.fileExists(atPath: gate.entered.path) }
            context.session.remove([a]); context.session.add([a])
            hybrid.synchronizeSources(context)
            hybrid.runner?.cancel(); gate.release()
            try await waitUntil { !hybrid.busy }
            if !automatic {
                guard let tools = context.tools else { throw DoviRemuxerError("Missing inheritance tools") }
                let inspector = context.inspectorFor(tools, temp: try hybrid.directories.workingDirectory)
                _ = try await Task.detached { try inspector.inspect(a, runner: ToolRunner(timeout: 20)) }.value
            }
            hybrid.inherit(context, deferredOnly: true)
            try await waitUntil { !hybrid.busy }
            try expect(hybrid.asset?.url == a, "A re-added Hybrid Base uses a new read or valid cached metadata after its old read was cancelled")
            context.session.add([b]); context.session.makeReference(b)
            hybrid.inherit(context, deferredOnly: true)
            try expect(hybrid.base == a && !hybrid.busy, "Replacing a source identity preserves manual Hybrid Base selection")
        }
    }
}
