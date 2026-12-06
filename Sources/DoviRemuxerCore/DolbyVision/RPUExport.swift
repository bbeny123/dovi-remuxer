import Foundation

public enum RPUExport: String, CaseIterable, Sendable {
    case cuts, l5
    var filename: String {
        switch self { case .cuts: "cuts.txt"; case .l5: "L5.json" }
    }
    func arguments(filename: String) -> [String] {
        switch self {
        case .cuts: ["-d", "scenes=" + filename]
        case .l5: ["-d", "level5=" + filename]
        }
    }
    func read(_ file: URL) throws -> any Sendable {
        switch self {
        case .cuts: try SceneCuts.read(file)
        case .l5: try L5Configuration(data: Data(contentsOf: file))
        }
    }
}

extension RPUService {
    /// Only published checkpoints count; similarly named files are not proof of their source.
    public func cachedExportFiles(_ rpu: URL) -> [RPUExport: FileStamp] {
        guard let before = try? FileStamp(rpu),
              let folder = try? TemporaryStorage.operationDirectory(rpu, kind: "metadata", root: temp) else { return [:] }
        let files = TaskWorkspace.cachedFiles("RPU export", inputs: [rpu], settings: "", folder: folder)
        guard (try? FileStamp(rpu)) == before else { return [:] }
        return Dictionary(uniqueKeysWithValues: RPUExport.allCases.compactMap { type in
            files.first(where: { $0.path.hasSuffix("." + type.filename) }).map { (type, $0) }
        })
    }
    func readExport<Value: Sendable>(_ rpu: URL, type: RPUExport, alongside related: [RPUExport] = [],
                           runner: ToolRunner, log: @escaping LogSink,
                           read: (URL) throws -> Value) throws -> Value {
        let lease = try TemporarySourceLease(input: rpu, root: temp)
        defer { withExtendedLifetime(lease) {} }
        let input = try FileStamp(rpu)
        let stamp = try Self.withOperationLock(Self.exportLock, runner: runner) {
            try exportMetadataLocked(rpu, types: [type] + related, runner: runner, log: log)[type]!
        }
        return try readExport(rpu, input: input, stamp: stamp, runner: runner, read: read)
    }

    /// Reads existing checkpoints through the same parsed cache, without creating files or running tools.
    func readCachedExport<Value: Sendable>(_ rpu: URL, type: RPUExport, runner: ToolRunner,
                                          read: (URL) throws -> Value) throws -> Value? {
        let lease = try TemporarySourceLease(input: rpu, root: temp, createDirectory: false)
        defer { withExtendedLifetime(lease) {} }
        let input = try FileStamp(rpu)
        guard let stamp = cachedExportFiles(rpu)[type] else { return nil }
        return try readExport(rpu, input: input, stamp: stamp, runner: runner, read: read)
    }

    private func readExport<Value: Sendable>(_ rpu: URL, input: FileStamp, stamp: FileStamp, runner: ToolRunner,
                                            read: (URL) throws -> Value) throws -> Value {
        try runner.checkCancellation()
        let file = URL(fileURLWithPath: stamp.path)
        guard try FileStamp(rpu) == input, try FileStamp(file) == stamp else { throw DoviRemuxerError(localized("RPU export changed while reading metadata.")) }
        if let cached: Value = cachedExport(stamp: stamp) { return cached }
        let value = try read(file)
        try runner.checkCancellation()
        guard try FileStamp(rpu) == input, try FileStamp(file) == stamp else { throw DoviRemuxerError(localized("RPU export changed while reading metadata.")) }
        rememberExport(value, stamp: stamp)
        return value
    }

    /// Keep each export independently resumable, while parsing the RPU once for all missing data.
    public func exportMetadata(_ rpu: URL, types: [RPUExport], runner: ToolRunner, log: @escaping LogSink = { _ in }) throws -> [RPUExport: URL] {
        // Automatic views can request the same metadata together; publish one workspace at a time.
        return try Self.withOperationLock(Self.exportLock, runner: runner) {
            try exportMetadataLocked(rpu, types: types, runner: runner, log: log).mapValues { URL(fileURLWithPath: $0.path) }
        }
    }

    private func exportMetadataLocked(_ rpu: URL, types: [RPUExport], runner: ToolRunner, log: @escaping LogSink) throws -> [RPUExport: FileStamp] {
        try runner.checkCancellation()
        let stamp = try FileStamp(rpu)
        let requested = RPUExport.allCases.filter { types.contains($0) }
        var result: [RPUExport: FileStamp] = [:]
        if !requested.isEmpty {
            let workspace = try TaskWorkspace(input: rpu, kind: "metadata", root: temp, runner: runner, log: log)
            let outputs = requested.map { workspace.folder.appendingPathComponent(TemporaryStorage.internalName(workspace.sourceName + "." + $0.filename)) }
            var parsed: [RPUExport: any Sendable] = [:]
            let files = try workspace.stageFiles("RPU export", logStage: LogStage.metadata, inputs: [rpu], outputs: outputs) { indices, files in
                var args = ["export", "-i", rpu.path]
                // dovi_tool splits -d on commas. The staging names are safe, but their directory can contain commas.
                for (index, file) in zip(indices, files) { args += requested[index].arguments(filename: file.lastPathComponent) }
                let command = ToolCommand(tools["dovi_tool"], args, workingDirectory: workspace.folder)
                _ = try runner.run(command, job: rpu.lastPathComponent, stage: LogStage.metadata, source: rpu, log: log)
                for (index, file) in zip(indices, files) { parsed[requested[index]] = try requested[index].read(file) }
            }
            for (type, file) in zip(requested, files) {
                result[type] = file
                if let value = parsed[type] { rememberExport(value, stamp: file) }
            }
        }
        try runner.checkCancellation()
        guard try FileStamp(rpu) == stamp else { throw DoviRemuxerError(localized("RPU changed while exporting metadata.")) }
        return result
    }
}
