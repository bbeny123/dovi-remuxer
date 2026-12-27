import AppKit
import DoviRemuxerCore
@testable import DoviRemuxerApp

extension DoviRemuxerAppChecks {
    @MainActor static func checkSubtitleImageReference(context: RemuxModel, root: URL) async throws {
        let folder = root.appendingPathComponent("TopSubs ellipsis")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 8, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        memset(bitmap.bitmapData!, 255, bitmap.bytesPerRow * bitmap.pixelsHigh)
        let png = bitmap.representation(using: .png, properties: [:])!
        let names = ["Film….00001_Y40.png", "Film...00002_Y40.png"]
        for name in names { try png.write(to: folder.appendingPathComponent(name)) }
        let images = zip(names, [1000, 4000]).enumerated().map { index, value in
            TopsubsIndex.Image(id: index, file: value.0, milliseconds: Int64(value.1))
        }
        try TopsubsIndex(source: "Film….mkv", images: images).data().write(to: folder.appendingPathComponent(TopsubsIndex.filename))
        let input = root.appendingPathComponent("Image-reference target.srt")
        let text = "<i>Hello…</i>\n<i>Again...</i>"
        try "1\n00:00:01,000 --> 00:00:02,000\n\(text)\n".write(to: input, atomically: true, encoding: .utf8)

        let imagesFirst = SubtitleModel()
        try expect(imagesFirst.acceptDrop([folder], session: context.session), "TopSubs can be imported first")
        try await waitUntil { !imagesFirst.anyLoading }
        try expect(imagesFirst.acceptDrop([input], session: context.session), "A text target can be added after TopSubs")
        try await waitUntil { !imagesFirst.anyLoading && !imagesFirst.busy }
        try expect(imagesFirst.target?.url == input && imagesFirst.reference?.isImages == true
                   && imagesFirst.tab == .timing && imagesFirst.right.map(\.text) == names,
                   "The first text target leaves the already displayed TopSubs reference in Timing")

        let model = SubtitleModel()
        try expect(model.acceptDrop([input], session: context.session), "Image-reference target is accepted")
        try await waitUntil { !model.anyLoading && !model.busy && model.target != nil }
        try expect(model.acceptDrop([folder], session: context.session), "Indexed image reference is accepted")
        try await waitUntil { !model.scanning && !model.anyLoading && !model.busy && model.reference?.isImages == true }
        let reference = model.reference!
        for package in [folder, folder.appendingPathComponent(TopsubsIndex.filename)] {
            try expect(model.acceptDrop([package], session: context.session) && model.sources.count == 2 && model.reference === reference,
                       "Dropping the package or its index again selects the existing source")
        }
        model.setTarget(reference)
        try expect(model.target?.url == input, "Images cannot become the export target")
        try expect(context.session.history.contains { $0.url.path == folder.path }, "Image packages join the common source history")
        model.targetFPS = "25"; model.target!.fps = "25"; reference.fps = "50"
        model.setOffset("100", for: reference)
        for (style, expected) in [(EllipsisStyle.dots, "<i>Hello...\nAgain...</i>"), (.character, "<i>Hello…\nAgain…</i>")] {
            var normalization = SubtitleNormalization(); normalization.ellipsis = style
            model.configure(normalization)
            try await waitUntil { !model.busy && model.difference != nil }
            try expect(model.right.map(\.text) == names && model.right.map(\.start) == [2100, 8100],
                       "TopSubs retains indexed filenames while applying FPS conversion and reference offset")
            for cue in model.right {
                let url = reference.url.appendingPathComponent(cue.text)
                try expect(try NSImage(contentsOf: url) != nil && Data(contentsOf: url) == png,
                           "Prepared image references still resolve to the original PNG")
            }
            try expect(model.left.first?.text == expected && model.target!.cues.first?.text == text,
                       "SRT preview normalization remains active without editing the source")
        }

        model.setShift("125", for: model.target!)
        try await waitUntil { !model.busy }
        try expect(model.left.first?.start == 1125, "Subtitle shift applies before clearing")
        model.setShift("", for: model.target!)
        model.setOffset("", for: reference)
        try await waitUntil { !model.busy }
        try expect(model.left.first?.start == 1000 && model.right.map(\.start) == [2000, 8000],
                   "Empty shift and offset restore unshifted, FPS-converted timestamps")
        model.visibleReferenceCues = [0, 1]
        model.navigate(1, tag: .image, from: .reference)
        try expect(model.referenceScrollCue == 1 && model.targetScrollCue == 0,
                   "Image navigation advances one image even when it is already visible, and scrolls the other column")
        model.navigate(-1, tag: .image, from: .reference)
        try expect(model.referenceScrollCue == 0, "Previous returns one image from the last navigation target")
        model.navigate(-1, tag: .image, from: .reference)
        try expect(model.referenceScrollCue == 1, "Previous from the first TopSubs image wraps to the last image")
        model.visibleReferenceCues = [1]
        model.navigate(1, tag: .image, from: .reference)
        try expect(model.referenceScrollCue == 0, "Next wraps from the last TopSubs image to the first")
        model.navigate(1, tag: .image, from: .reference)
        try expect(model.referenceScrollCue == 1, "Next advances again before the viewport reports the first image as visible")
        model.clearScrollCue(on: .reference)
        model.visibleReferenceCues = [0]
        model.navigate(1, tag: .image, from: .reference)
        try expect(model.referenceScrollCue == 1, "After manual scrolling, navigation starts from the new viewport")

        try await waitUntil { model.target?.group != nil }
        try expect(reference.group == nil && reference.groupMatch == nil, "TopSubs starts outside automatic text groups")
        guard let free = SubtitleModel.groupRange.first(where: { !model.existingGroups.contains($0) }) else {
            throw DoviRemuxerError("Missing vacant group for TopSubs")
        }
        model.setGroup(free, source: reference)
        try expect(reference.group == free && reference.groupMatch == nil, "TopSubs can reserve a group without participating in text matching")
        let unrelated = root.appendingPathComponent("Unrelated dialogue.srt")
        let dialogue = "1\n00:00:01,000 --> 00:00:02,000\nEntirely different subtitle\n"
        try dialogue.write(to: unrelated, atomically: true, encoding: .utf8)
        try expect(model.acceptDrop([unrelated], session: context.session), "Unrelated text source imports beside TopSubs")
        let source = model.sources.last!
        try await waitUntil { source.group != nil && !model.busy }
        try expect(source.group != free, "Automatic grouping skips a letter reserved by TopSubs alone")
        model.setGroup(free, source: source)
        let duplicate = root.appendingPathComponent("Unrelated dialogue copy.srt")
        try dialogue.write(to: duplicate, atomically: true, encoding: .utf8)
        try expect(model.acceptDrop([duplicate], session: context.session), "Matching text source imports beside TopSubs")
        try await waitUntil { model.sources.last?.groupMatch?.sameText == true }
        try expect(model.sources.last?.group == free && model.sources.last?.groupMatch?.reference == source.url
                   && reference.groupMatch == nil, "When text joins the group, it can anchor matches and TopSubs remains unscored")
        model.setGroup(nil, source: reference)
        try expect(reference.group == nil && model.existingGroups.contains(free), "Ungrouping TopSubs preserves the group's text assignments")
        model.cancel()
    }
}
