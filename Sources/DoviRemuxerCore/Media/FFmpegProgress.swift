import Foundation

/// Reads the first output's frame count, byte size and end time during an existing ffmpeg pass.
/// Only progress=end makes them usable, including an expected no-RPU result.
final class FFmpegProgress: @unchecked Sendable {
    static let arguments = ["-nostats", "-progress", "pipe:2"]
    private let lock = NSLock()
    private var count: Int?
    private var bytes: Int64?
    private var seconds: Double?
    private var finished = false
    var frames: Int? { lock.withLock { finished ? count : nil } }
    var outputBytes: Int64? { lock.withLock { finished ? bytes : nil } }
    var outputSeconds: Double? { lock.withLock { finished ? seconds : nil } }

    func sink(tool: String, log: @escaping LogSink) -> LogSink {
        { [self] event in
            if event.level == .tool, event.tool == tool {
                let pair = event.message.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2 {
                    let key = String(pair[0]), value = pair[1].trimmingCharacters(in: .whitespaces)
                    if key == "frame", let number = Int(value), number > 0 {
                        lock.withLock { count = number }; return
                    }
                    if key == "progress" {
                        if value == "end" { lock.withLock { finished = true } }
                        return
                    }
                    if key == "total_size", let number = Int64(value), number >= 0 {
                        lock.withLock { bytes = number }; return
                    }
                    if key == "out_time_us" {
                        lock.withLock { seconds = Int64(value).map { Double($0) / 1_000_000 } }; return
                    }
                    if ["fps", "bitrate", "total_size", "out_time_ms", "out_time", "dup_frames", "drop_frames", "speed"].contains(key)
                        || key.hasPrefix("stream_") && key.hasSuffix("_q") { return }
                }
            }
            log(event)
        }
    }
}
