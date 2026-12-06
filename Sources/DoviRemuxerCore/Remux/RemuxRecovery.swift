import Foundation

/// A small receipt permits resuming our own published output without reading its payload.
/// Track IDs are discovered lazily, so they do not participate in this settings key.
struct RemuxRecovery: Sendable {
    private(set) var inputs: [FileStamp]
    let originalRPUs: [FileStamp]
    private let location: URL

    init(_ plan: RemuxPlan, additionalInputs: [FileStamp] = [], configuration: Configuration = Configuration()) throws {
        let originals = try plan.inputFiles.map(FileStamp.init)
        originalRPUs = plan.originalRPUInputs(configuration: configuration)
        inputs = originals + Set(additionalInputs + originalRPUs).subtracting(originals).sorted { $0.path < $1.path }
        struct Settings: Encodable {
            let options: RemuxOptions
            let tracks: [Track]
            let attachments: [RemuxRequest.AttachmentSelection]
            let inputs: [FileStamp]
            let fixesOnlyStartingConsecutiveCuts: Bool?
        }
        let tracks = plan.request.chosen.map { track in var value = track; value.mkvID = nil; return value }
        let options = plan.request.options.checkpointOptions
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let settings = Settings(options: options, tracks: tracks, attachments: plan.request.recoveryAttachments, inputs: inputs,
                                fixesOnlyStartingConsecutiveCuts: plan.fixesOnlyStartingConsecutiveCuts)
        let key = FileStamp.hash(String(decoding: try encoder.encode(settings), as: UTF8.self))
        location = try TemporaryStorage.operationDirectory(plan.request.asset.url, kind: "remux-recovery", root: plan.request.options.tempDirectory)
            .appendingPathComponent(key + ".json")
    }

    func checkInputs() throws {
        guard try inputs.allSatisfy({ try FileStamp(URL(fileURLWithPath: $0.path)) == $0 }) else {
            throw DoviRemuxerError(localized("Input files changed during remux."))
        }
    }

    // Generated inputs guard this execution without changing the receipt's original-source identity.
    func requiring(_ files: [FileStamp]) -> RemuxRecovery {
        var result = self
        result.inputs += Set(files).subtracting(inputs).sorted { $0.path < $1.path }
        return result
    }

    func owns(_ output: URL) -> Bool {
        published(output) != nil
    }

    func published(_ output: URL) -> FileStamp? {
        guard let data = try? Data(contentsOf: location),
              let saved = try? JSONDecoder().decode([String: FileStamp].self, from: data)[output.path],
              let current = try? FileStamp(output), saved.identity != nil && saved.identity == current.identity,
              saved.size == current.size && saved.modified == current.modified else { return nil }
        return current
    }

    func record(_ file: FileStamp, destination: URL) throws {
        try checkInputs()
        guard try FileStamp(URL(fileURLWithPath: file.path)) == file else {
            throw DoviRemuxerError(localized("Completed output changed or was removed: \(file.path)"))
        }
        var saved = (try? Data(contentsOf: location)).flatMap { try? JSONDecoder().decode([String: FileStamp].self, from: $0) } ?? [:]
        saved[destination.path] = file
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: location, options: .atomic)
    }
}

extension RemuxOptions {
    var checkpointOptions: Self {
        var options = normalizedCheckpointDirectories
        options.rpu = appliedRPU
        return options
    }

    // Keep spelling and directory markers independent of filesystem changes during a job.
    var normalizedCheckpointDirectories: Self {
        var options = self
        options.outputDirectory = URL(fileURLWithPath: outputDirectory.standardized.path, isDirectory: true)
        options.tempDirectory = URL(fileURLWithPath: tempDirectory.standardized.path, isDirectory: true)
        return options
    }
}

extension RemuxRequest {
    struct AttachmentSelection: Encodable {
        let source: URL
        let attachments: [Attachment]
    }

    var recoveryAttachments: [AttachmentSelection] {
        assets.compactMap { asset in
            let attachments = asset.attachments.filter(\.selected).map { attachment in
                var value = attachment; value.mkvID = nil; return value
            }
            return attachments.isEmpty ? nil : AttachmentSelection(source: asset.url, attachments: attachments)
        }
    }
}

extension RemuxPlan {
    func originalRPUInputs(configuration: Configuration) -> [FileStamp] {
        guard fixesRPU, request.options.sampleSeconds == nil,
              let video = request.chosen.first(where: { $0.kind == .video }) else { return [] }
        return RPUService.originalRPUInputs([video.source], outputDirectory: output.deletingLastPathComponent(),
                                            temp: request.options.tempDirectory, configuration: configuration)
    }

    public func checkExistingOutput(configuration: Configuration = Configuration()) throws {
        let recovery = try? RemuxRecovery(self, configuration: configuration)
        for output in outputFiles where FileManager.default.fileExists(atPath: output.path) {
            if recovery?.owns(output) == true { continue }
            if let copy = subtitles.first(where: { $0.destination == output }) {
                try copy.checkExistingDestination()
                continue
            }
            throw RemuxConflict(destination: output)
        }
    }
}
