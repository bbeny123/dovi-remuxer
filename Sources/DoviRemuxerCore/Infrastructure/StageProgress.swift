import Foundation
import Synchronization

package struct StageProgress: Sendable {
    package let stage: String
    package let phase: String?
    package let percent: Int?
    package let remaining: Int?
    package let measuredAt: Double

    package init(stage: String, phase: String?, percent: Int?, remaining: Int?, measuredAt: Double = ProcessInfo.processInfo.systemUptime) {
        self.stage = stage; self.phase = phase; self.percent = percent
        self.remaining = remaining; self.measuredAt = measuredAt
    }

    package func remainingSeconds(at now: Double) -> Int? {
        remaining.map { max(0, $0 - Int(max(0, now - measuredAt))) }
    }
}

package struct ProgressEstimate {
    package init() {}
    private var samples: [(time: Double, fraction: Double)] = []

    package mutating func update(_ fraction: Double, at time: Double) -> (Int, Int?)? {
        guard fraction.isFinite, fraction > 0 else { return nil }
        if let last = samples.last, fraction <= last.fraction || time - last.time < 0.5 { return nil }
        samples.append((time, fraction))
        let cutoff = time - 20
        while samples.count > 1, samples[1].time <= cutoff { samples.removeFirst() }
        var first = samples[0]
        if first.time < cutoff {
            // Interpolate at the window boundary even when updates are sparse.
            let next = samples[1]
            first.fraction += (next.fraction - first.fraction) * (cutoff - first.time) / (next.time - first.time)
            first.time = cutoff
        }
        let percent = Int(min(99, fraction * 100))
        let elapsed = time - first.time
        guard elapsed >= 5 else { return (percent, nil) }
        let eta = max(0, 1 - fraction) * elapsed / (fraction - first.fraction)
        return (percent, eta < 86400 ? Int(eta.rounded()) : nil)
    }
}

private struct InjectionProgress: Sendable {
    let output: String
    let input: stat

    init?(_ command: ToolCommand) {
        let args = command.arguments
        guard args.first == "inject-rpu", let i = args.firstIndex(of: "-o"),
              i + 1 < args.count, let path = args.last else { return nil }
        var info = stat()
        guard stat(path, &info) == 0, info.st_size > 0 else { return nil }
        output = args[i + 1]
        input = info
    }

    func fraction(pid: pid_t, rewriting: Bool) -> Double? {
        if rewriting {
            var info = stat()
            guard stat(output, &info) == 0 else { return nil }
            return Double(info.st_size) / Double(input.st_size)
        }
        // Only consider the injector's handle for this HEVC, including symlink aliases.
        guard pid > 0 else { return nil }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: 64)
        let bytes = files.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return nil }
        for file in files.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride) where file.proc_fdtype == PROX_FDTYPE_VNODE {
            var node = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            if proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEINFO, &node, size) == size,
               node.pvi.vi_stat.vst_dev == input.st_dev, node.pvi.vi_stat.vst_ino == input.st_ino {
                return Double(node.pfi.fi_offset) / Double(input.st_size)
            }
        }
        return nil
    }
}

/// One instance per pipeline. stdout, stderr and the injection timer can run concurrently.
package final class PipelineProgress: Sendable {
    package typealias Sink = @Sendable (StageProgress?) -> Void
    private let send: Sink
    private let stage: String
    private let duration: Double?
    private let frames: Int?
    private let analysisRange: ClosedRange<Int>?
    private struct State: Sendable {
        var phase: String?
        var estimate = ProgressEstimate()
    }
    private let estimate = Mutex<State?>(State())
    private let injection: InjectionProgress?
    private let timer = Mutex<DispatchSourceTimer?>(nil)

    package init(commands: [ToolCommand], stage: String, duration: Double?, toolRoles: [URL: String] = [:], send: @escaping Sink) {
        self.stage = stage
        self.send = send
        let ffmpeg = commands.first { (toolRoles[$0.executable] ?? $0.executable.lastPathComponent) == "ffmpeg" }
        let args = ffmpeg?.arguments ?? []
        self.duration = args.firstIndex(of: "-t").flatMap { args.dropFirst($0 + 1).first.flatMap(Double.init) } ?? ffmpeg?.progressDuration ?? duration
        frames = ffmpeg?.progressFrames
        if let analyzer = commands.first(where: { (toolRoles[$0.executable] ?? $0.executable.lastPathComponent) == "cm_analyze" }),
           let index = analyzer.arguments.firstIndex(of: "-f"),
           let value = analyzer.arguments.dropFirst(index + 1).first {
            let limits = value.split(separator: "-").compactMap { Int($0) }
            analysisRange = limits.count == 2 && limits[0] <= limits[1] ? limits[0]...limits[1] : nil
        } else { analysisRange = nil }
        injection = commands.first.flatMap(InjectionProgress.init)
    }

    private func startInjection(_ injection: InjectionProgress, pid: pid_t, rewriting: Bool) {
        let phase = rewriting ? "2/2" : "1/2"
        timer.withLock { timer in
            timer?.cancel()
            estimate.withLock { state in
                state = State(phase: phase)
                send(StageProgress(stage: stage, phase: phase, percent: nil, remaining: nil))
            }
            let poll = DispatchSource.makeTimerSource()
            poll.schedule(deadline: .now(), repeating: 3)
            poll.setEventHandler { [weak self] in
                if let fraction = injection.fraction(pid: pid, rewriting: rewriting) {
                    self?.report(fraction, phase: phase)
                }
            }
            timer = poll
            poll.resume()
        }
    }

    private func report(_ fraction: Double, phase: String? = nil) {
        estimate.withLock { state in
            let now = ProcessInfo.processInfo.systemUptime
            guard state?.phase == phase, let (percent, remaining) = state?.estimate.update(fraction, at: now) else { return }
            send(StageProgress(stage: stage, phase: phase, percent: percent, remaining: remaining, measuredAt: now))
        }
    }

    @discardableResult package func consume(tool: String, message: String, pid: @autoclosure () -> pid_t = 0) -> Bool {
        let line = message.trimmingCharacters(in: .whitespaces)
        switch tool {
        case "ffmpeg":
            if let frames, frames > 0, line.hasPrefix("frame="),
               let count = line.dropFirst(6).split(separator: " ").first.flatMap({ Double($0) }) {
                report(count / Double(frames))
            } else if frames == nil, let duration, duration > 0 {
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) {
                    report(us / 1e6 / duration)
                } else if let range = line.range(of: "time="), let stamp = line[range.upperBound...].split(separator: " ").first {
                    let parts = stamp.split(separator: ":").compactMap { Double($0) }
                    if parts.count == 3 { report((parts[0] * 3600 + parts[1] * 60 + parts[2]) / duration) }
                }
            }
        case "dovi_tool" where injection != nil:
            if let injection, line.hasPrefix("Processing input video for frame order") || line.hasPrefix("Rewriting file") {
                startInjection(injection, pid: pid(), rewriting: line.hasPrefix("Rewriting file"))
            }
        case "cm_analyze":
            if let analysisRange, let value = line.firstMatch(of: #/^Frame (\d+) complete(?:\. Last frame:.*)?$/#),
               let frame = Int(value.1), analysisRange.contains(frame) {
                report(Double(frame - analysisRange.lowerBound + 1) / Double(analysisRange.count))
                return true
            }
        case "mkvmerge" where line.hasPrefix("Progress:") || line.hasPrefix("#GUI#progress"), "dovi_tool" where line.contains("%"):
            if let value = line.firstMatch(of: #/([0-9]+(?:\.[0-9]+)?)\s*%/#), let percent = Double(value.1), percent <= 100 {
                report(percent / 100)
            }
        default: break
        }
        return false
    }

    package func finish() {
        timer.withLock { $0?.cancel(); $0 = nil }
        estimate.withLock { $0 = nil }
        send(nil)
    }
}
