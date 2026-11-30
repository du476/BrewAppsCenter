import AppKit
import BrewAppsCenterCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct BrewAppsCenterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup("BrewAppsCenter") {
            MainWindowView(store: store)
                .frame(minWidth: 780, minHeight: 540)
        }
        .defaultSize(width: 1160, height: 740)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .newItem) {
                Button("刷新磁盘与软件扫描") {
                    store.refreshAll(enrichDescriptions: true)
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("打开路径防串盘体检...") {
                    store.showingHealthSheet = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button("管理外接硬盘安装库...") {
                    store.showingLibraryManagerSheet = true
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            }
        }
    }
}
