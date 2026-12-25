import Foundation

public enum LogLevel: String, Sendable, Codable { case stage, command, tool, success, warning, error, reused }

public enum LogStage {
    public static var metadata: String { localized("Metadata") }
    public static var rpuExtraction: String { localized("RPU extraction") }
    public static var rpuEditing: String { localized("RPU editing") }
    public static var plan: String { localized("Plan") }
    public static var mux: String { localized("Mux") }
    public static var subtitleCopies: String { localized("Subtitle copies") }
}

public struct LogEvent: Sendable, Identifiable, Codable {
    public let id: UUID
    public let time: Date
    public let job: String
    public let stage: String
    public let source: URL?
    public let level: LogLevel
    public let message: String
    private let shortMessage: String?
    public var displayMessage: String { shortMessage ?? message }
    public let tool: String?
    let toolRole: String?
    let detailedOnly: Bool?
    public init(job: String, stage: String, source: URL? = nil, level: LogLevel, message: String, tool: String? = nil, displayMessage: String? = nil, toolRole: String? = nil, detailedOnly: Bool = false) {
        id = UUID(); time = Date()
        self.job = job; self.stage = stage; self.source = source; self.level = level; self.message = message; self.tool = tool
        shortMessage = displayMessage == message ? nil : displayMessage
        self.toolRole = toolRole == tool ? nil : toolRole
        self.detailedOnly = detailedOnly ? true : nil
    }
    public var text: String { "[\(job) / \(stage)\(tool.map { " / " + $0 } ?? "")] \(message)" }
}
public typealias LogSink = @Sendable (LogEvent) -> Void

public enum FFmpegLogOutput: String, CaseIterable, Codable, Sendable {
    case compact, detailed

    public var title: String {
        switch self {
        case .compact: localized("Compact")
        case .detailed: localized("Detailed")
        }
    }

    public func includes(_ event: LogEvent) -> Bool {
        guard self == .compact else { return true }
        if event.detailedOnly == true { return false }
        let role = event.toolRole ?? event.tool
        if event.level == .command {
            return role?.components(separatedBy: " | ").contains("ffmpeg") != true
        }
        guard event.level == .tool, role == "ffmpeg" else { return true }
        // Stats are written independently of log level, including at info level for L5 timing.
        if event.message.contains("time="), event.message.contains("frame=") || event.message.contains("size=") { return true }
        var line = event.message.trimmingCharacters(in: .whitespaces)[...]
        if line.hasPrefix("["), let end = line.firstIndex(of: "]"), line[..<end].contains(" @ ") {
            line = line[line.index(after: end)...].drop(while: \.isWhitespace)
        }
        // Untagged output may be an error from an error-only command; keep it visible.
        return !["[warning]", "[info]", "[verbose]", "[debug]", "[trace]"].contains(where: line.hasPrefix)
    }
}

/// One pass over the visible tail; never move events across intervening operations.
public struct LogLayout {
    public struct Row: Identifiable {
        public let event: LogEvent
        public let startsStage: Bool
        public let startsSource: Bool
        public var id: UUID { event.id }
    }
    private var previous: LogEvent?

    public init() {}
    public mutating func append(_ event: LogEvent) -> Row {
        let startsStage = previous?.stage != event.stage
        let startsSource = startsStage || previous?.job != event.job || previous?.source != event.source
        previous = event
        return Row(event: event, startsStage: startsStage, startsSource: startsSource)
    }
    public static func rows(_ events: [LogEvent]) -> [Row] {
        var layout = LogLayout()
        return events.map { layout.append($0) }
    }
    public static func text(_ events: [LogEvent]) -> String {
        var layout = LogLayout(), lines: [String] = []
        for event in events {
            let row = layout.append(event)
            if row.startsStage {
                if !lines.isEmpty { lines.append("") }
                lines.append(event.stage)
            }
            if row.startsSource {
                if !row.startsStage { lines.append("") }
                lines.append("  " + event.job)
            }
            let marker: String
            switch event.level {
            case .warning: marker = "⚠ "
            case .error: marker = "✕ "
            case .success: marker = "✓ "
            case .reused: marker = "↻ "
            default: marker = ""
            }
            lines.append("  " + marker + event.message.replacingOccurrences(of: "\n", with: "\n  "))
        }
        return lines.joined(separator: "\n")
    }
}
