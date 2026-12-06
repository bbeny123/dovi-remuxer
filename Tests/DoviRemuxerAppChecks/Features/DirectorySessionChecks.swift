import AppKit
import SwiftUI
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkDirectorySession(context: RemuxModel, root: URL) async throws {
        let configuration = context.configuration, directories = context.directories, remux = context.remux
        defer { context.configuration = configuration; context.directories = directories; context.remux = remux }
        context.configuration.rememberOutputDirectory = false
        context.configuration.createSubfolder = true
        context.configuration.storage = StoragePreferences()
        let inheritedWorking = root.appendingPathComponent("default-working", isDirectory: true)
        context.configuration.tempDirectories = [inheritedWorking.path]
        context.directories = DirectorySession(configuration: context.configuration)
        context.remux = RemuxWorkspace(configuration: context.configuration, directories: context.directories.remux)
        let export = ExportModel(configuration: context.configuration), hybrid = HybridModel(configuration: context.configuration)
        let queue = JobQueue()
        let host = NSHostingView(rootView: AppView(model: context, queue: queue, section: .constant(.remux), export: export, hybrid: hybrid))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        try await waitUntil { export.queue === queue }
        try expect(try context.remux.tempPath.isEmpty && export.tempPath.isEmpty && hybrid.tempPath.isEmpty
                   && context.directories.remux.workingDirectory.path == inheritedWorking.path,
                   "The configured working directory is inherited without populating the session override")
        try expect(context.remux.createSubfolder && export.createSubfolder && hybrid.createSubfolder,
                   "Subfolder starts from the app default in every output workspace")
        context.remux.createSubfolder = false
        try expect(!export.createSubfolder && !hybrid.createSubfolder,
                   "Remux changes the shared Subfolder selection immediately")
        export.createSubfolder = true
        try expect(context.remux.createSubfolder && hybrid.createSubfolder,
                   "Export changes the same session Subfolder selection")
        hybrid.createSubfolder = false
        try expect(!context.remux.createSubfolder && !export.createSubfolder && context.configuration.createSubfolder,
                   "Hybrid shares Subfolder without changing the saved startup default")
        let source = root.appendingPathComponent("A.2024.mkv")
        hybrid.load(base: source, donor: nil, context: context, detect: false)
        try expect(!hybrid.createSubfolder && !hybrid.resolvedOptions().remux.createSubfolder,
                   "Changing Hybrid Base preserves the session Subfolder selection in resolved options")
        hybrid.options.output = .hevc
        try expect(try !hybrid.plan.get().options.remux.createSubfolder && !hybrid.generatePlan.get().options.remux.createSubfolder,
                   "Hybrid and Generate plans capture the shared Subfolder selection")
        let output = root.appendingPathComponent("shared-output").path, working = root.appendingPathComponent("shared-working").path
        context.remux.outputPath = output; context.remux.tempPath = working
        try expect(export.outputPath == output && hybrid.outputPath == output && context.directories.info.outputPath == output
                   && export.tempPath == working && hybrid.tempPath == working && context.directories.info.workingPath == working,
                   "One session path edit immediately reaches Remux, Export, Hybrid and Info")
        context.configuration.storage.export.output = false
        try expect(!export.directories.sharing.output, "Detaching Output applies immediately in the session")
        try expect(export.outputPath == output && export.tempPath == working, "Detaching only Output preserves both current paths")
        let local = root.appendingPathComponent("export-only").path
        export.outputPath = local; context.remux.outputPath = output + "-changed"
        try expect(export.outputPath == local && hybrid.outputPath == output + "-changed", "Detached Output remains independent while the other tabs share edits")
        export.createSubfolder = true
        try expect(context.remux.createSubfolder && hybrid.createSubfolder,
                   "Subfolder remains shared even when a workspace uses an independent output directory")
        context.configuration.storage.export.working = false
        try expect(!export.directories.sharing.working, "Detaching Working applies immediately in the session")
        export.tempPath = working + "-private"; context.remux.tempPath = working + "-changed"
        try expect(export.tempPath == working + "-private" && hybrid.tempPath == working + "-changed", "Working can be detached independently of Output")
        context.configuration.storage.export.output = true; context.configuration.storage.export.working = true
        try expect(export.outputPath == context.remux.outputPath && export.tempPath == context.remux.tempPath,
                   "Rejoining Output and Working in the same update immediately restores both shared paths")
        export.tempPath = ""
        try expect(try context.remux.tempPath.isEmpty && hybrid.directories.workingDirectory.path == inheritedWorking.path,
                   "Clearing the shared override restores the configured working directory")
        var detachedConfig = context.configuration
        detachedConfig.storage.export.workingDirectory = root.appendingPathComponent("independent-default").path
        let detached = DirectorySession(configuration: detachedConfig).export
        detachedConfig.storage.export.working = false
        detached.apply(detachedConfig.storage.export)
        try expect(try detached.workingDirectory == inheritedWorking, "Detaching preserves the effective shared directory")
        detached.workingPath = ""
        try expect(try detached.workingDirectory.path == detachedConfig.storage.export.workingDirectory,
                   "Clearing after detachment restores the independent default")
        context.remux.tempPath = working

        export.options.kinds = [.png]; export.createSubfolder = false
        export.automaticPictures = false; export.pictureTimes = "0"
        let options = try export.resolvedOptions()
        let plan = try ExportPlan(input: source, asset: nil, options: options)
        guard let tools = context.tools else { throw DoviRemuxerError("Tools are required for directory checks") }
        let task = try plan.task(tools: tools, service: context.rpuServiceFor(tools, temp: options.tempDirectory))
        let jobs = try queue.enqueue([task], tools: tools)
        context.remux.outputPath = output + "-after-enqueue"; context.remux.tempPath = working + "-after-enqueue"
        hybrid.createSubfolder = true
        try await waitUntil { jobs.allSatisfy { !$0.status.active && $0.status != .waiting } }
        try expect(jobs[0].status == .done && jobs[0].task.temp == options.tempDirectory
                   && plan.outputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
                   && !options.createSubfolder && export.createSubfolder
                   && !FileManager.default.fileExists(atPath: context.remux.outputPath),
                   "A real queued PNG export keeps captured paths and Subfolder selection after session edits")
        print("PASS: shared paths and Subfolder, directory detachment, rejoining and immutable queued output paths")
    }
}
