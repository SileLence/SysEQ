import AppKit
import SwiftUI

@MainActor
final class WindowCoordinator {
    static let shared = WindowCoordinator()

    private weak var editorWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?

    private init() {}

    func register(_ window: NSWindow) {
        guard !Self.isRunningUnderTests else { return }

        let isNewRegistration = (editorWindow !== window)
        guard isNewRegistration else { return }

        editorWindow = window
        window.collectionBehavior.insert(.moveToActiveSpace)
        installCloseObserver(for: window)
        bringToFront()
    }

    func bringToFront() {
        guard !Self.isRunningUnderTests else { return }

        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        orderEditorWindowToFront()

        Task { @MainActor [weak self] in
            self?.orderEditorWindowToFront()
            try? await Task.sleep(for: .milliseconds(60))
            self?.orderEditorWindowToFront()
        }
    }

    private func orderEditorWindowToFront() {
        guard let window = resolveEditorWindow() else { return }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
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
                if self?.editorWindow === window {
                    self?.editorWindow = nil
                }
                let hasOtherVisibleWindows = NSApp.windows.contains { other in
                    other !== window && other.isVisible && other.level == .normal && other.canBecomeMain
                }
                if !hasOtherVisibleWindows {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }

    private func resolveEditorWindow() -> NSWindow? {
        if let editorWindow {
            return editorWindow
        }
        return NSApp.windows.first { window in
            window.level == .normal && window.canBecomeMain && window.title == "SysEQ"
        }
    }

    private static var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}

struct WindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Task { @MainActor in
            if let window = view.window {
                onResolve(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor in
            if let window = nsView.window {
                onResolve(window)
            }
        }
    }
}
