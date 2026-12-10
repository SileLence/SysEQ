import AppKit
import SwiftUI

@MainActor
final class WindowCoordinator {
    static let shared = WindowCoordinator()

    private var editorWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var isAlwaysOnTop = false

    private init() {}

    func openEditor(store: EQStore) {
        guard !Self.isRunningUnderTests else { return }

        let window = ensureEditorWindow(store: store)
        isAlwaysOnTop = store.isAlwaysOnTop
        applyWindowLevel(to: window)
        bringToFront()
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        isAlwaysOnTop = enabled
        if let window = editorWindow {
            applyWindowLevel(to: window)
        }
    }

    func bringToFront() {
        guard !Self.isRunningUnderTests, let window = editorWindow else { return }

        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        orderToFront(window)

        Task { @MainActor [weak self] in
            guard let self, let currentWindow = self.editorWindow else { return }
            self.orderToFront(currentWindow)
            try? await Task.sleep(for: .milliseconds(50))
            self.orderToFront(currentWindow)
        }
    }

    private func ensureEditorWindow(store: EQStore) -> NSWindow {
        if let existing = editorWindow {
            return existing
        }

        let minContentSize = NSSize(width: 1120, height: 540)
        let hostingController = NSHostingController(
            rootView: ContentView(store: store)
                .frame(minWidth: minContentSize.width, minHeight: minContentSize.height)
        )
        hostingController.sizingOptions = [.minSize]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1160, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SysEQ"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = minContentSize
        window.backgroundColor = NSColor(red: 0.055, green: 0.06, blue: 0.08, alpha: 1.0)
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.contentViewController = hostingController

        let restoredFrame = window.setFrameUsingName("SysEQEditorWindow")
        window.setFrameAutosaveName("SysEQEditorWindow")
        if !restoredFrame {
            window.center()
        } else {
            let minFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: minContentSize)).size
            if window.frame.width < minFrameSize.width || window.frame.height < minFrameSize.height {
                var adjusted = window.frame
                adjusted.size.width = max(adjusted.width, minFrameSize.width)
                adjusted.size.height = max(adjusted.height, minFrameSize.height)
                window.setFrame(adjusted, display: false)
            }
        }

        editorWindow = window
        installCloseObserver(for: window)
        return window
    }

    private func applyWindowLevel(to window: NSWindow) {
        window.level = isAlwaysOnTop ? .floating : .normal
    }

    private func orderToFront(_ window: NSWindow) {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        applyWindowLevel(to: window)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func installCloseObserver(for window: NSWindow) {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor [weak self] in
                QuickTooltipController.shared.hideAll()
                if let window {
                    window.saveFrame(usingName: "SysEQEditorWindow")
                }
                if self?.editorWindow === window {
                    self?.editorWindow = nil
                }
                let hasOtherVisibleWindows = NSApp.windows.contains { other in
                    other !== window && other.isVisible && other.canBecomeMain
                }
                if !hasOtherVisibleWindows {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }

    private static var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}
