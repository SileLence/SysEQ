import AppKit
import SwiftUI

@main
struct SysEQApp: App {
    @NSApplicationDelegateAdaptor(SysEQAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class SysEQAppDelegate: NSObject, NSApplicationDelegate {
    private var store: EQStore?
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let eqStore = EQStore()
        self.store = eqStore
        self.statusBarController = StatusBarController(store: eqStore)
        WindowCoordinator.shared.setAlwaysOnTop(eqStore.isAlwaysOnTop)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let store {
            WindowCoordinator.shared.openEditor(store: store)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.persistImmediately()
        store?.audioEngine.stop()
    }
}
