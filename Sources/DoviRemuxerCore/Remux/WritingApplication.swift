import Foundation

/// FFmpeg tool validation and MP4 writing metadata share the version cache.
final class WritingApplicationCache: @unchecked Sendable {
    private struct Version {
        let banner: String?
        let writingLibrary: String
    }
    private let lock = NSLock()
    private var versions = LRUCache<FileStamp, Version>(capacity: 8)

    func cached(_ tool: URL) -> String? {
        guard let stamp = try? FileStamp(tool) else { return nil }
        return lock.withLock { versions[stamp]?.writingLibrary }
    }
    func label(_ tool: URL, runner: ToolRunner) throws -> String {
        try ApplicationIdentity.writingApplication + " + " + version(tool, runner: runner).writingLibrary
    }
    func validate(_ name: String, at tool: URL, runner: ToolRunner) throws {
        let displayName = name == "ffmpeg" ? "FFmpeg" : name
        let prefix = name + " version "
        let version = try? version(tool, runner: runner)
        if version == nil {
            do { try runner.checkCancellation() }
            catch is DoviRemuxerError { throw DoviRemuxerError(localized("\(displayName) did not respond in time.")) }
        }
        guard let banner = version?.banner,
              banner.hasPrefix(prefix),
              let release = banner.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).first,
              let match = release.prefixMatch(of: #/n?(\d+)\.(\d+)/#),
              let major = Int(match.1), let minor = Int(match.2) else {
            throw DoviRemuxerError(localized("Choose a release build of \(displayName) 9.1 or later in Settings → Tools."))
        }
        guard (major, minor) >= (9, 1) else {
            throw DoviRemuxerError(localized("\(displayName) 9.1 or later is required. Found \(String(release))."))
        }
    }
    private func version(_ tool: URL, runner: ToolRunner) throws -> Version {
        let stamp = try FileStamp(tool)
        if let version = lock.withLock({ versions[stamp] }) { return version }
        let data = try runner.run(ToolCommand(tool, ["-version"]), job: tool.lastPathComponent, stage: LogStage.metadata, capture: true)
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        let version = lines.first { $0.hasPrefix("libavformat ") }.flatMap { line in
            line.dropFirst("libavformat".count).split(separator: "/").last?.filter { !$0.isWhitespace }
        }
        guard let version, !version.isEmpty, try FileStamp(tool) == stamp else {
            let name = "ffmpeg"
            throw DoviRemuxerError(localized("Cannot determine the writing application version: \(name)"))
        }
        let result = Version(banner: lines.first.map(String.init), writingLibrary: "Lavf" + version)
        lock.withLock { versions[stamp] = result }
        return result
    }
}
