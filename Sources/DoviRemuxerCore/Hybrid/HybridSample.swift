import Foundation

extension HybridJob {
    func sampleVideoFrames() throws -> Int? {
        guard let seconds = plan.options.remux.sampleSeconds else { return nil }
        let ext = plan.base.pathExtension.lowercased()
        let rpuOnly = plan.resolvedOutput == .rpu
        if rpuOnly, ["hevc", "bin", "rpu"].contains(ext) { return nil }
        let rate = try fpsRate()
        let fps = try MediaTime.fps(rate)
        guard fps <= 1000 else { throw DoviRemuxerError(localized("FPS above 1000 is not supported in Hybrid.")) }
        let requested = Int(ceil(seconds * fps))
        var target = requested
        let lookahead = RPUService.hevcReorderLookahead
        let window = requested + lookahead
        let raw = ext == "hevc"
        let stage = localized("Sample frame order")

        func read(_ tool: String, _ arguments: [String]) throws -> Data {
            try runner.run(ToolCommand(tools[tool], arguments), job: plan.base.lastPathComponent,
                           stage: stage, source: plan.base, capture: true, log: log)
        }

        let packetOrder: [Int64?]
        if raw {
            // dts2pts parses picture order without decoding HEVC. A second window
            // keeps its end-of-stream flush outside the packet ranks we trust.
            let timestamps = try read("ffmpeg", ["-v", "error", "-nostdin", "-r", rate, "-i", plan.base.path, "-map", "0:V:0",
                "-c:v", "copy", "-bsf:v", "setts=dts=N*DURATION:pts=N*DURATION,dts2pts",
                "-frames:v", String(window + lookahead), "-f", "framecrc", "-"])
            packetOrder = String(decoding: timestamps, as: UTF8.self).split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.prefix(window).map {
                let fields = $0.split(separator: ",", maxSplits: 3)
                guard fields.count >= 3, let pts = Int64(fields[2].trimmingCharacters(in: .whitespaces)),
                      pts != Int64.min else { return nil }
                return pts
            }
        } else {
            // RPU-only output follows source time. Video samples also have to fit the output FPS.
            let interval = rpuOnly ? "%+\(seconds + Double(lookahead) / fps)" : "%+#\(window)"
            let timestamps = try read("ffprobe", ["-v", "error", "-select_streams", "V:0", "-read_intervals", interval,
                "-show_entries", "packet=pts,pts_time,flags", "-of", "csv=p=0", plan.base.path])
            let rows = String(decoding: timestamps, as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.split(separator: ",", maxSplits: 3) }
            packetOrder = rows.map { Int64($0.first ?? "") }
            let times = rows.compactMap { $0.count >= 2 ? Double($0[1]) : nil }
            if times.count == rows.count, let start = times.min() {
                let count = times.count { $0 < start + seconds }
                target = rpuOnly ? count : min(requested, count)
            }
            // An elementary stream cannot preserve a container's discard flag.
            if !rpuOnly, let discard = rows.firstIndex(where: { $0.count >= 3 && $0[2].contains("D") }) {
                target = min(target, discard)
            }
        }
        guard target > 0 else { throw DoviRemuxerError(localized("Could not verify the sample frame order.")) }
        if rpuOnly { return target }
        if !packetOrder.isEmpty, packetOrder.count <= target { return packetOrder.count }
        let timestamps = packetOrder.compactMap { $0 }
        if timestamps.count == packetOrder.count, let count = Self.completePrefix(timestamps, in: timestamps.sorted(), limit: target) {
            return count
        }

        // Short streams can flush ambiguous timestamps. The bounded decoder supplies actual picture order.
        let order = try read("ffprobe", ["-v", "error", "-select_streams", "V:0", "-read_intervals", "%+#\(window + lookahead)",
            "-show_packets", "-show_frames", "-show_entries", "packet=pos:frame=pkt_pos:frame_side_data=",
            "-of", "json", plan.base.path])
        struct FrameOrder: Decodable {
            struct Record: Decodable {
                let type: String
                let pos: String?
                let pkt_pos: String?
            }
            let packets_and_frames: [Record]
        }
        let records = try JSONDecoder().decode(FrameOrder.self, from: order).packets_and_frames
        let packets = records.filter { $0.type == "packet" }
        let positions = packets.compactMap { $0.pos.flatMap(Int64.init) }
        let display = records.compactMap { $0.pkt_pos.flatMap(Int64.init) }
        guard positions.count == packets.count, Set(positions).count == positions.count,
              let count = Self.completePrefix(positions, in: display, limit: target) else {
            throw DoviRemuxerError(localized("Could not verify the sample frame order."))
        }
        return count
    }

    private static func completePrefix(_ packets: [Int64], in displayOrder: [Int64], limit: Int) -> Int? {
        var ranks: [Int64: Int] = [:]
        for (index, packet) in displayOrder.enumerated() {
            guard ranks.updateValue(index, forKey: packet) == nil else { return nil }
        }
        var furthest = -1
        var complete = 0
        for (index, packet) in packets.prefix(limit).enumerated() {
            guard let rank = ranks[packet] else { break }
            furthest = max(furthest, rank)
            if furthest == index { complete = index + 1 }
        }
        return complete > 0 ? complete : nil
    }
}
