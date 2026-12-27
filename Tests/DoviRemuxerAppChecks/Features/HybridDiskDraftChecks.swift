import Foundation
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkHybridDiskDraft(configuration: Configuration, root: URL) throws {
        let directory = root.appendingPathComponent("hybrid-disk-draft"), fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Base.mkv"), output = directory.appendingPathComponent("output")
        // Sparse input provides realistic sizes without generating or copying large media.
        fm.createFile(atPath: source.path, contents: nil)
        let handle = try FileHandle(forWritingTo: source)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 60_000_000_000)
        var configuration = configuration
        configuration.tempDirectories = []
        configuration.storage.hybrid.workingDirectory = ""
        let hybrid = HybridModel(configuration: configuration)
        hybrid.base = source; hybrid.outputPath = output.path; hybrid.tempPath = directory.path
        hybrid.setOperation(.generateInject); hybrid.options.output = .mp4
        hybrid.options.fix.l5Mode = .keep; hybrid.createSubfolder = false
        var video = Track(source: source, index: 0, kind: .video, codec: "hevc")
        video.dvProfile = 7; video.width = 3840; video.height = 2160; video.frameRate = "24000/1001"
        hybrid.asset = MediaAsset(url: source, tracks: [video], duration: 7200)
        for (operation, conversion, matchesFEL) in [(HybridOperation.generateTransfer, P7Conversion.off, true), (.generateTransfer, .mel, true),
                                                    (.generateTransfer, .all, false), (.generateInject, .off, false)] {
            hybrid.setOperation(operation); hybrid.options.fix.convertP7 = conversion
            for reconstructs in [true, false] {
                hybrid.generationOptions.reconstructFEL = reconstructs
                try expect((hybrid.felInputWarning == nil) == (reconstructs == matchesFEL), "FEL input \(reconstructs) with \(operation) and \(conversion) warns only when it differs from the output")
            }
        }
        hybrid.options.fix.convertP7 = .off; hybrid.generationOptions.reconstructFEL = true
        var locations = WorkingFiles()
        for kind in WorkingFileKind.allCases {
            locations[kind] = WorkingFileDestination(location: .custom, customDirectory: directory.appendingPathComponent(kind.rawValue).path)
        }
        hybrid.options.remux.workingFiles = locations
        let complete = hybrid.diskAllocations
        try expect(complete.count >= 5, "Generate fixture estimates video, ProRes and mux destinations")
        for operation in [HybridOperation.generateInject, .base] {
            hybrid.setOperation(operation)
            hybrid.options.remux.workingFiles = locations
            let expected = Set(hybrid.diskAllocations.map { $0.directory.path })
            for kind in hybrid.workingKinds {
                var partial = locations; partial[kind].customDirectory = " \n "
                hybrid.options.remux.workingFiles = partial
                let files = hybrid.diskAllocations
                let missing = directory.appendingPathComponent(kind.rawValue).path
                // A draft counts Base HEVC even when the full plan reuses the FEL base layer.
                let known = Set(files.map { $0.directory.path })
                try expect(!known.contains(missing) && known.isSuperset(of: expected.subtracting([missing])),
                           "An empty \(kind) omits only that destination in \(operation), keeping all other disk estimates")
                let capacities = Dictionary(uniqueKeysWithValues: Set(files.map(\.directory)).map {
                    ($0, DiskCapacity(volume: $0.path, available: 0))
                })
                let reports = DiskSpace.reports(files, capacities: capacities)
                try expect(!reports.isEmpty && reports.values.allSatisfy { $0.severity == .error },
                           "Known destinations report estimates above the free space")
            }
        }
        var incomplete = locations
        incomplete.baseHEVC.customDirectory = ""
        hybrid.options.remux.sampleSeconds = 10
        for workingFiles in [locations, incomplete] {
            hybrid.options.remux.workingFiles = workingFiles
            let final = hybrid.diskAllocations.first { $0.name == "Final output" }
            try expect(final.map { $0.bytes > 0 && $0.bytes < 200_000_000 } == true,
                       "A ten-second Hybrid mux estimates the sample, including when a Working file path is missing")
        }
        hybrid.setOperation(.generateInject)
        hybrid.options.remux.workingFiles = locations
        hybrid.tempPath = ""
        try expect(Set(hybrid.diskAllocations.map { $0.directory.path }).isSuperset(of: complete.map { $0.directory.path }),
                   "A missing shared working directory does not hide known Custom destinations")
        hybrid.options.remux.workingFiles.baseHEVC.location = .temp
        try expect(!hybrid.diskAllocations.contains { $0.name == WorkingFileKind.baseHEVC.title }
                   && hybrid.diskAllocations.contains { $0.name == WorkingFileKind.prores.title },
                   "Only artifacts using the unresolved working directory are omitted")
        hybrid.tempPath = directory.path
        for kind in WorkingFileKind.allCases { locations[kind].customDirectory = "" }
        hybrid.options.remux.workingFiles = locations
        try expect(hybrid.diskAllocations.map(\.directory.path) == [output.path], "All-empty working paths still retain the final-output estimate")
        do {
            _ = try hybrid.generatePlan.get()
            throw DoviRemuxerError("An empty ProRes path unexpectedly passed execution validation")
        } catch { try expect(error.localizedDescription.contains("ProRes directory"), "Advisory estimates preserve required ProRes directory validation") }
        print("PASS: incomplete Hybrid/Generate directories preserve per-volume warnings and execution validation")
    }
}
