import DoviRemuxerCore

/// The latest events in memory, with the compact view filtered once as events arrive.
struct LogTail {
    static let limit = 10_000
    private(set) var events: [LogEvent] = []
    private var compact: [LogEvent] = []

    init(_ events: [LogEvent] = []) { append(events) }

    func events(for mode: FFmpegLogOutput) -> [LogEvent] { mode == .compact ? compact : events }

    mutating func append(_ batch: [LogEvent]) {
        Self.add(batch, to: &events)
        Self.add(batch.filter(FFmpegLogOutput.compact.includes), to: &compact)
    }
    mutating func trim(to count: Int) {
        events = Array(events.suffix(count))
        compact = Array(compact.suffix(count))
    }
    private static func add(_ incoming: [LogEvent], to tail: inout [LogEvent]) {
        let excess = tail.count + incoming.count - limit
        if excess > 0 { tail.removeFirst(min(tail.count, max(excess, limit / 4))) }
        tail.append(contentsOf: incoming.suffix(limit))
    }
}
