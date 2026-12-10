import AppKit
import SwiftUI

struct ScrollWheelEvent: Sendable {
    let deltaY: CGFloat
    let hasPreciseDeltas: Bool
    let modifierFlags: NSEvent.ModifierFlags
}

/// Converts both discrete mouse wheel clicks and smooth trackpad gestures into clean integer steps.
final class DiscreteScrollAccumulator {
    private var accumulated: CGFloat = 0

    func consume(_ event: ScrollWheelEvent, preciseThreshold: CGFloat = 14.0) -> Int {
        guard abs(event.deltaY) > 0.001 else { return 0 }

        if !event.hasPreciseDeltas {
            accumulated = 0
            return event.deltaY > 0 ? 1 : -1
        }

        accumulated += event.deltaY
        let steps = Int(accumulated / preciseThreshold)
        if steps != 0 {
            accumulated -= CGFloat(steps) * preciseThreshold
        }
        return steps
    }

    func reset() {
        accumulated = 0
    }
}

/// Centralized hover-targeted scroll monitor so scroll wheel events only affect the exact hovered control.
@MainActor
final class ScrollWheelRegistry {
    static let shared = ScrollWheelRegistry()

    private var activeToken: UUID?
    private var activeHandler: ((ScrollWheelEvent) -> Void)?
    private var monitor: Any?

    private init() {}

    func register(token: UUID, handler: @escaping (ScrollWheelEvent) -> Void) {
        activeToken = token
        activeHandler = handler
        installMonitorIfNeeded()
    }

    func updateHandler(token: UUID, handler: @escaping (ScrollWheelEvent) -> Void) {
        guard activeToken == token else { return }
        activeHandler = handler
    }

    func unregister(token: UUID) {
        guard activeToken == token else { return }
        activeToken = nil
        activeHandler = nil
        removeMonitor()
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let handler = self.activeHandler else {
                return event
            }
            let deltaY = event.scrollingDeltaY
            guard abs(deltaY) > 0.001 else { return event }

            let payload = ScrollWheelEvent(
                deltaY: deltaY,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas,
                modifierFlags: event.modifierFlags
            )
            handler(payload)
            return nil
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

private struct HoverScrollModifier: ViewModifier {
    let onHoverChange: ((Bool) -> Void)?
    let onScroll: (ScrollWheelEvent) -> Void

    @State private var token = UUID()
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let _ = updateRegistryIfHovered()
        content
            .onHover { hovering in
                isHovered = hovering
                onHoverChange?(hovering)
                if hovering {
                    ScrollWheelRegistry.shared.register(token: token, handler: onScroll)
                } else {
                    ScrollWheelRegistry.shared.unregister(token: token)
                }
            }
            .onDisappear {
                isHovered = false
                ScrollWheelRegistry.shared.unregister(token: token)
            }
    }

    private func updateRegistryIfHovered() {
        if isHovered {
            ScrollWheelRegistry.shared.updateHandler(token: token, handler: onScroll)
        }
    }
}

extension View {
    func onHoverScroll(
        onHoverChange: ((Bool) -> Void)? = nil,
        perform action: @escaping (ScrollWheelEvent) -> Void
    ) -> some View {
        modifier(HoverScrollModifier(onHoverChange: onHoverChange, onScroll: action))
    }
}
