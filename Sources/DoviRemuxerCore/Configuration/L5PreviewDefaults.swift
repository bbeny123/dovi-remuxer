import Foundation

public enum L5ZoomModifier: String, Codable, CaseIterable, Sendable {
    case command, option, control, shift
    public var symbol: String {
        switch self { case .command: "⌘"; case .option: "⌥"; case .control: "⌃"; case .shift: "⇧" }
    }
    public var title: String {
        switch self { case .command: localized("Command"); case .option: localized("Option"); case .control: localized("Control"); case .shift: localized("Shift") }
    }
}

public struct L5PreviewDefaults: Codable, Equatable, Sendable {
    public enum InitialView: String, Codable, CaseIterable, Sendable {
        case full, corners

        public var title: String { self == .full ? localized("Full") : localized("Corners") }
    }

    public static let fullZoomRange = 1.0...256.0
    public static let cornerZoomRange = 4.0...32.0

    public var fullZoom = 1.0
    public var cornerZoom = 4.0
    public var shadows = 0.0
    public var swapBoundaryClicks = false
    public var zoomModifiers: [L5ZoomModifier] = [.command, .option]
    public var perSource = true
    public var initialView = InitialView.corners
    public init() {}
    enum CodingKeys: String, CodingKey {
        case fullZoom = "full_zoom", cornerZoom = "corner_zoom"
        case shadows, swapBoundaryClicks = "swap_boundary_clicks"
        case zoomModifiers = "zoom_modifiers"
        case perSource = "per_source"
        case initialView = "initial_view"
    }
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fullZoom = try c.decodeIfPresent(Double.self, forKey: .fullZoom) ?? fullZoom
        cornerZoom = try c.decodeIfPresent(Double.self, forKey: .cornerZoom) ?? cornerZoom
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? shadows
        swapBoundaryClicks = try c.decodeIfPresent(Bool.self, forKey: .swapBoundaryClicks) ?? swapBoundaryClicks
        zoomModifiers = try c.decodeIfPresent([L5ZoomModifier].self, forKey: .zoomModifiers) ?? zoomModifiers
        perSource = try c.decodeIfPresent(Bool.self, forKey: .perSource) ?? perSource
        initialView = try c.decodeIfPresent(InitialView.self, forKey: .initialView) ?? initialView
        try validate()
    }
    func validate() throws {
        guard Self.fullZoomRange.contains(fullZoom), Self.cornerZoomRange.contains(cornerZoom),
              (0...100).contains(shadows) else {
            throw DoviRemuxerError(localized("L5 preview: Full zoom must be 1–256, corner zoom 4–32, and Shadows 0–100."))
        }
    }
}
