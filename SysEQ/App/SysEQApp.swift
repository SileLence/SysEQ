import AppKit
import SwiftUI

@main
struct SysEQApp: App {
    @NSApplicationDelegateAdaptor(SysEQAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var store = EQStore()

    var body: some Scene {
        MenuBarExtra {
            Text(store.audioEngine.status.displayText)

            Divider()

            Button(store.isBypassed ? "Enable EQ" : "Bypass EQ") {
                store.isBypassed.toggle()
            }
            .keyboardShortcut("b", modifiers: [.command])

            Button(store.audioEngine.status.isRunning ? "Stop Audio Engine" : "Start Audio Engine") {
                store.toggleAudioEngine()
            }

            Menu("Presets") {
                ForEach(store.presets) { preset in
                    Button {
                        store.applyPreset(preset)
                    } label: {
                        if store.activePresetName == preset.name {
                            Label(preset.name, systemImage: "checkmark")
                        } else {
                            Text(preset.name)
                        }
                    }
                }
            }

            Divider()

            Toggle("Launch at Login", isOn: Binding(
                get: { store.launchAtLogin.isEnabled },
                set: { store.launchAtLogin.setEnabled($0) }
            ))

            Button("Open Equalizer…") {
                openEditorWindow()
            }
            .keyboardShortcut("o", modifiers: [.command])

            Divider()

            Button("Quit SysEQ") {
                store.audioEngine.stop()
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: [.command])
        } label: {
            Label(
                "SysEQ",
                systemImage: (store.isBypassed || !store.audioEngine.status.isRunning)
                    ? "speaker.slash"
                    : "slider.horizontal.3"
            )
        }
        .menuBarExtraStyle(.menu)

        Window("SysEQ", id: "eq-editor") {
            ContentView(store: store)
                .frame(minWidth: 980, minHeight: 540)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 600)
        .suppressedOnLaunch()
    }

    private func openEditorWindow() {
        WindowCoordinator.shared.bringToFront()
        openWindow(id: "eq-editor")
        WindowCoordinator.shared.bringToFront()
    }
}

private extension Scene {
    func suppressedOnLaunch() -> some Scene {
        if #available(macOS 15.0, *) {
            return self.defaultLaunchBehavior(.suppressed)
        } else {
            return self
        }
    }
}

@MainActor
final class SysEQAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        WindowCoordinator.shared.bringToFront()
        return true
    }
}
