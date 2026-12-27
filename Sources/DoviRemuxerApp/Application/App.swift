import SwiftUI
import DoviRemuxerCore

@main struct DoviRemuxerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = RemuxModel()
    @State private var section = AppSection.remux
    @State private var queue = JobQueue()
    var body: some Scene {
        WindowGroup(ApplicationIdentity.name) {
            AppView(model: model, queue: queue, section: $section)
                .frame(minWidth: 1050, minHeight: 800)
                .onAppear { delegate.model = model; delegate.queue = queue; NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
                .task { await model.loadInitialTools() }
        }
        .defaultSize(width: 1200, height: 900)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(localized("About Dovi Remuxer")) {
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationName: ApplicationIdentity.name,
                        .applicationVersion: "v\(ApplicationIdentity.release)", .version: ""])
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button(localized("Settings…")) { section = .settings }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button(localized("Add files or folders…")) { model.chooseInput() }.keyboardShortcut("o")
                    .disabled(model.busy || model.waitingForTools || section != .remux)
            }
        }
    }
}
