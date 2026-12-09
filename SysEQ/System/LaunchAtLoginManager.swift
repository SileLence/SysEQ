import Foundation
import ServiceManagement
import os

private let loginLog = Logger(subsystem: "com.syseq.app", category: "LaunchAtLogin")

@MainActor
final class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var lastError: String?

    init() {
        refresh()
    }

    func refresh() {
        let status = SMAppService.mainApp.status
        isEnabled = (status == .enabled)
    }

    func setEnabled(_ enable: Bool) {
        lastError = nil
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refresh()
        } catch {
            lastError = error.localizedDescription
            loginLog.error("Failed to update login item: \(error.localizedDescription, privacy: .public)")
            refresh()
        }
    }
}
