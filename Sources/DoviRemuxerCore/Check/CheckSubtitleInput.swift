import Foundation

public struct CheckSubtitleInput: Equatable, Sendable {
    public let source: URL
    public let stamp: FileStamp?
    public let readable: Bool?
    public init(_ source: URL, readContents: Bool) {
        self.source = source; stamp = try? FileStamp(source)
        readable = readContents ? FileManager.default.isReadableFile(atPath: source.path) : nil
    }
    public var isCurrent: Bool {
        Self(source, readContents: readable != nil) == self
    }
}

public struct CheckReadFailure: LocalizedError, Sendable {
    public let message: String
    public let externalSubtitles: [CheckSubtitleInput]?
    public init(_ message: String, externalSubtitles: [CheckSubtitleInput]? = nil) {
        self.message = message; self.externalSubtitles = externalSubtitles
    }
    public var errorDescription: String? { message }
}
