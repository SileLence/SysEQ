import AppKit
import SwiftUI

/// Lightweight floating tooltip panel with a configurable hover delay (default 0.3s).
/// Cancels immediately on any mouse click, key press, scroll, or menu tracking.
@MainActor
final class QuickTooltipController {
    static let shared = QuickTooltipController()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<TooltipBubbleView>?
    private var activeToken: UUID?
    private var pendingToken: UUID?
    private var pendingTask: Task<Void, Never>?
    private var interactionMonitor: Any?
    private var isMenuTracking = false
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?

    private init() {
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isMenuTracking = true
                self?.hideAll()
            }
        }

        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isMenuTracking = false
            }
        }
    }

    func scheduleShow(
        token: UUID,
        text: String,
        delay: Duration,
        anchorViewProvider: @escaping @MainActor () -> NSView?
    ) {
        hideAll()
        guard !text.isEmpty, !isMenuTracking, NSEvent.pressedMouseButtons == 0 else { return }

        pendingToken = token
        installInteractionMonitorIfNeeded()

        pendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.pendingToken == token else { return }
            guard !self.isMenuTracking, NSEvent.pressedMouseButtons == 0 else {
                self.hideAll()
                return
            }
            guard let view = anchorViewProvider(),
                  let window = view.window,
                  window.isVisible,
                  window.isKeyWindow,
                  window.attachedSheet == nil else {
                self.hideAll()
                return
            }

            let rectInWindow = view.convert(view.bounds, to: nil)
            let rectInScreen = window.convertToScreen(rectInWindow)
            guard rectInScreen.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) else {
                self.hideAll()
                return
            }

            self.pendingToken = nil
            self.pendingTask = nil
            self.showNow(token: token, text: text, anchorRect: rectInScreen)
        }
    }

    func cancelOrHide(token: UUID) {
        if pendingToken == token {
            pendingTask?.cancel()
            pendingTask = nil
            pendingToken = nil
            if activeToken == nil {
                removeInteractionMonitor()
            }
        }
        if activeToken == token {
            hideAll()
        }
    }

    func hideAll() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingToken = nil
        activeToken = nil
        panel?.orderOut(nil)
        removeInteractionMonitor()
    }

    private func showNow(token: UUID, text: String, anchorRect: NSRect) {
        let panel = ensurePanel()
        activeToken = token

        let bubble = TooltipBubbleView(text: text)
        if let hostingView {
            hostingView.rootView = bubble
        } else {
            let view = NSHostingView(rootView: bubble)
            hostingView = view
            panel.contentView = view
        }

        guard let hostingView else { return }
        hostingView.layoutSubtreeIfNeeded()
        let contentSize = hostingView.fittingSize
        let frame = computeFrame(for: contentSize, anchorRect: anchorRect)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        installInteractionMonitorIfNeeded()
    }

    private func ensurePanel() -> NSPanel {
        if let panel {
            return panel
        }

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.panel = panel
        return panel
    }

    private func computeFrame(for size: NSSize, anchorRect: NSRect) -> NSRect {
        let gap: CGFloat = 6
        let margin: CGFloat = 8
        let screen = NSScreen.screens.first { $0.frame.intersects(anchorRect) } ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX = anchorRect.midX - size.width * 0.5
        originX = min(max(originX, visibleFrame.minX + margin), visibleFrame.maxX - size.width - margin)

        var originY = anchorRect.minY - size.height - gap
        if originY < visibleFrame.minY + margin {
            originY = anchorRect.maxY + gap
        }

        return NSRect(x: originX.rounded(), y: originY.rounded(), width: size.width, height: size.height)
    }

    private func installInteractionMonitorIfNeeded() {
        guard interactionMonitor == nil else { return }
        interactionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            self?.hideAll()
            return event
        }
    }

    private func removeInteractionMonitor() {
        if let interactionMonitor {
            NSEvent.removeMonitor(interactionMonitor)
            self.interactionMonitor = nil
        }
    }
}

private struct TooltipBubbleView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.92))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(red: 0.13, green: 0.14, blue: 0.18).opacity(0.96))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
            )
    }
}

private final class PassiveAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class AnchorBox {
    weak var view: NSView?
}

private struct QuickTooltipAnchorRepresentable: NSViewRepresentable {
    let anchorBox: AnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = PassiveAnchorNSView()
        anchorBox.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchorBox.view = nsView
    }
}

private struct QuickTooltipModifier: ViewModifier {
    let text: String
    let delay: Duration

    @State private var token = UUID()
    @State private var anchorBox = AnchorBox()

    func body(content: Content) -> some View {
        content
            .background(QuickTooltipAnchorRepresentable(anchorBox: anchorBox))
            .onHover { hovering in
                if hovering {
                    let currentToken = token
                    let box = anchorBox
                    QuickTooltipController.shared.scheduleShow(
                        token: currentToken,
                        text: text,
                        delay: delay,
                        anchorViewProvider: { box.view }
                    )
                } else {
                    QuickTooltipController.shared.cancelOrHide(token: token)
                }
            }
            .onDisappear {
                QuickTooltipController.shared.cancelOrHide(token: token)
            }
    }
}

extension View {
    func quickTooltip(_ text: String, delay: Duration = .milliseconds(300)) -> some View {
        modifier(QuickTooltipModifier(text: text, delay: delay))
    }
}
