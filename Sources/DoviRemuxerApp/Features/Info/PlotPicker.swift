import AppKit
import SwiftUI
import DoviRemuxerCore

// AppKit preserves a fixed control width; SwiftUI Menu uses the current title's intrinsic width.
struct PlotPicker: NSViewRepresentable {
    @Bindable var info: InfoModel

    func makeNSView(context: Context) -> NSPopUpButton {
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        control.setAccessibilityLabel(localized("Plot"))
        if let cell = control.cell as? NSPopUpButtonCell {
            cell.usesItemFromMenu = false
            cell.altersStateOfSelectedItem = false
        }
        return control
    }
    func updateNSView(_ control: NSPopUpButton, context: Context) {
        context.coordinator.info = info
        let menu = NSMenu()
        menu.autoenablesItems = false
        for plot in info.availablePlotTypes {
            let item = NSMenuItem(title: plot.title, action: nil, keyEquivalent: "")
            menu.addItem(item)
            if plot == .l1 { configure(item, plot: plot, context: context) }
            else {
                let submenu = NSMenu(title: plot.title)
                submenu.autoenablesItems = false
                for target in info.availablePlotTargets(plot) {
                    let option = NSMenuItem(title: targetTitle(target), action: nil, keyEquivalent: "")
                    option.tag = target
                    configure(option, plot: plot, context: context)
                    submenu.addItem(option)
                }
                item.submenu = submenu
            }
        }
        control.menu = menu
        if let cell = control.cell as? NSPopUpButtonCell {
            let title = info.plotType.title + (info.plotType == .l1 ? "" : " · " + targetTitle(info.plotTarget))
            cell.menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            cell.setAccessibilityLabel(localized("Plot"))
            cell.setAccessibilityValue(title)
        }
    }
    private func configure(_ item: NSMenuItem, plot: RPUPlot, context: Context) {
        item.representedObject = plot
        item.target = context.coordinator
        item.action = #selector(Coordinator.choose(_:))
        item.state = info.plotType == plot && (plot == .l1 || info.plotTarget == item.tag) ? .on : .off
    }
    private func targetTitle(_ target: Int) -> String {
        let value = target == 10_000 ? "10k" : target.formatted(.number.locale(Locale(identifier: "en_US")))
        return localized("\(value) nits")
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
    func makeCoordinator() -> Coordinator { Coordinator(info: info) }
    @MainActor final class Coordinator: NSObject {
        var info: InfoModel
        init(info: InfoModel) { self.info = info }
        @objc func choose(_ item: NSMenuItem) {
            guard let plot = item.representedObject as? RPUPlot else { return }
            info.plotType = plot
            if plot != .l1 { info.plotTarget = item.tag }
        }
    }
}
