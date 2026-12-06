import Foundation
import DoviRemuxerCore

func checkFramePublication(_ root: URL, source: URL, tools: Tools, runner: ToolRunner) throws {
    for level: LogLevel in [.success, .reused] {
        for suffix in ["png", "json"] {
            let temp = root.appendingPathComponent("frame-publication-\(level.rawValue)-\(suffix)")
            if level == .reused { _ = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: temp, runner: runner) }
            let replacement = PublishedFileReplacement(stage: "L5 frame", level: level) {
                try publishedArtifact(in: temp, containing: ".png").deletingPathExtension().appendingPathExtension(suffix)
            }
            var rejected = false
            do { _ = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: temp, runner: runner, log: replacement.observe) }
            catch { rejected = true }
            try expect(replacement.succeeded && rejected, "A \(suffix) replaced after \(level.rawValue) cannot become the captured L5 frame")
        }
    }
    let frame = try CapturedFrame.keyframe(source, seconds: 0, tools: tools, temp: root.appendingPathComponent("deferred-bars"), runner: runner)
    _ = try frame.detectBars()
    try Data(contentsOf: frame.image).write(to: frame.image, options: .atomic)
    var rejected = false
    do { _ = try frame.detectBars() } catch { rejected = true }
    try expect(rejected, "Deferred L5 detection keeps the captured image identity instead of adopting a valid replacement")
}

func checkRemuxResultPublication(_ root: URL, request original: RemuxRequest, tools: Tools, runner: ToolRunner) throws {
    let cases = [(LogStage.mux, false, false), ("Job", false, false), ("Job", true, false),
                 ("Save fixed RPU", true, true), ("Fix RPU remux", true, false)]
    for (index, item) in cases.enumerated() {
        let (stage, fixed, sidecar) = item
        let folder = root.appendingPathComponent("remux-result-publication-\(index)")
        var request = original
        request.options.tempDirectory = folder.appendingPathComponent("temp")
        request.options.outputDirectory = folder.appendingPathComponent("output")
        request.options.rpu.enabled = fixed; request.options.sampleSeconds = fixed ? 0.25 : nil
        let plan = try request.plan(), target = sidecar ? plan.rpuOutput! : plan.output
        let replacement = PublishedFileReplacement(target, stage: stage)
        var rejected = false
        do { _ = try RemuxJob(tools: tools, runner: runner).run(request, log: replacement.observe) }
        catch { rejected = true }
        try expect(replacement.succeeded && rejected, "A result replaced at \(stage) cannot be accepted by Remux or its parent")
        var conflicts = false
        do { try plan.checkExistingOutput() } catch is RemuxConflict { conflicts = true }
        try expect(conflicts, "A replaced result cannot acquire an ownership receipt for later recovery")
        if stage == "Job", fixed {
            try expect(!FileManager.default.fileExists(atPath: plan.rpuOutput!.path), "A replaced sample movie cannot supply a fixed-RPU sidecar")
        }
    }
}

func checkDelegatedPublication(_ root: URL, input: URL) throws {
    let temp = root.appendingPathComponent("delegated-publication"), output = temp.appendingPathComponent("output.txt")
    let replacement = PublishedFileReplacement(output, stage: "child")
    let parent = try TaskWorkspace(input: input, kind: "parent", root: temp, runner: ToolRunner(), log: { _ in })
    var rejected = false
    do {
        try parent.delegatedStage("parent", inputs: [input], outputs: [output]) { files in
            let child = try TaskWorkspace(input: input, kind: "child", root: temp, runner: ToolRunner(), log: replacement.observe)
            return try child.stage("child", inputs: [input], outputs: files) { staging in
                try FileManager.default.copyItem(at: input, to: staging[0])
            }
        }
    } catch { rejected = true }
    try expect(replacement.succeeded && rejected, "A parent records its child's canonical publication instead of stamping a replacement")
}
