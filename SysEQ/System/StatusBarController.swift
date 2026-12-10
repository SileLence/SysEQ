import AppKit
import Combine
import Foundation

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let store: EQStore
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()

    init(store: EQStore) {
        self.store = store
        super.init()

        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item

        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "SysEQ — Left-click to open, Right-click for menu"
        }

        updateIcon()

        store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateIcon()
            }
            .store(in: &cancellables)
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let isInactive = store.isBypassed || !store.audioEngine.status.isRunning
        let assetName = isInactive ? "MenuBarEQInactive" : "MenuBarEQActive"
        let image = NSImage(named: assetName)
            ?? NSImage(
                systemSymbolName: isInactive ? "speaker.slash" : "slider.horizontal.3",
                accessibilityDescription: "SysEQ"
            )
        image?.isTemplate = true
        image?.accessibilityDescription = isInactive ? "SysEQ — Off" : "SysEQ — Active"
        button.image = image
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            showContextMenu(from: sender)
        } else {
            WindowCoordinator.shared.openEditor(store: store)
        }
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        guard let statusItem else { return }
        let menu = buildMenu()
        menu.delegate = self
        statusItem.menu = menu
        button.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        // Clear menu immediately so subsequent left-clicks open the equalizer window directly.
        statusItem?.menu = nil
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let statusLine = NSMenuItem(title: store.audioEngine.status.displayText, action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        menu.addItem(.separator())

        let bypassItem = NSMenuItem(
            title: store.isBypassed ? "Enable EQ" : "Bypass EQ",
            action: #selector(toggleBypass),
            keyEquivalent: ""
        )
        bypassItem.target = self
        menu.addItem(bypassItem)

        let engineItem = NSMenuItem(
            title: store.audioEngine.status.isRunning ? "Stop Audio Engine" : "Start Audio Engine",
            action: #selector(toggleEngine),
            keyEquivalent: ""
        )
        engineItem.target = self
        menu.addItem(engineItem)

        // Presets submenu
        let presetsParent = NSMenuItem(title: "Presets", action: nil, keyEquivalent: "")
        let presetsSubmenu = NSMenu(title: "Presets")
        for preset in store.presets {
            let item = NSMenuItem(title: preset.name, action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.id
            item.state = (store.activePresetName == preset.name) ? .on : .off
            presetsSubmenu.addItem(item)
        }
        presetsParent.submenu = presetsSubmenu
        menu.addItem(presetsParent)

        menu.addItem(.separator())

        let alwaysOnTopItem = NSMenuItem(
            title: "Always on Top",
            action: #selector(toggleAlwaysOnTop),
            keyEquivalent: ""
        )
        alwaysOnTopItem.target = self
        alwaysOnTopItem.state = store.isAlwaysOnTop ? .on : .off
        menu.addItem(alwaysOnTopItem)

        store.launchAtLogin.refresh()
        let loginItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = store.launchAtLogin.isEnabled ? .on : .off
        menu.addItem(loginItem)

        let openItem = NSMenuItem(
            title: "Open Equalizer…",
            action: #selector(openEqualizer),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit SysEQ",
            action: #selector(quitApp),
            keyEquivalent: ""
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc private func toggleBypass() {
        store.isBypassed.toggle()
    }

    @objc private func toggleEngine() {
        store.toggleAudioEngine()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let preset = store.presets.first(where: { $0.id == id }) else {
            return
        }
        store.applyPreset(preset)
    }

    @objc private func toggleAlwaysOnTop() {
        store.isAlwaysOnTop.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        store.launchAtLogin.setEnabled(!store.launchAtLogin.isEnabled)
    }

    @objc private func openEqualizer() {
        WindowCoordinator.shared.openEditor(store: store)
    }

    @objc private func quitApp() {
        store.audioEngine.stop()
        NSApplication.shared.terminate(nil)
    }
}
