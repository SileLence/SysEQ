import AppKit
import SwiftUI

/// Lightweight floating tooltip panel with a configurable hover delay (default 0.3s).
@MainActor
final class QuickTooltipController {
    static let shared = QuickTooltipController()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<TooltipBubbleView>?
    private var activeToken: UUID?
    private var interactionMonitor: Any?

    private init() {}

    func show(token: UUID, text: String, anchorRect: NSRect) {
        guard !text.isEmpty else { return }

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

    func hide(token: UUID) {
        guard activeToken == token else { return }
        hideAll()
    }

    func hideAll() {
        activeToken = nil
        panel?.orderOut(nil)
        removeInteractionMonitor()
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
        panel.level = .popUpMenu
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
    @State private var isHovered = false
    @State private var showTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .background(QuickTooltipAnchorRepresentable(anchorBox: anchorBox))
            .onHover { hovering in
                isHovered = hovering
                showTask?.cancel()
                showTask = nil

                if hovering {
                    let currentToken = token
                    let currentText = text
                    showTask = Task { @MainActor in
                        try? await Task.sleep(for: delay)
                        guard !Task.isCancelled, isHovered else { return }
                        guard let view = anchorBox.view, let window = view.window, window.isVisible else { return }
                        let rectInWindow = view.convert(view.bounds, to: nil)
                        let rectInScreen = window.convertToScreen(rectInWindow)
                        QuickTooltipController.shared.show(
                            token: currentToken,
                            text: currentText,
                            anchorRect: rectInScreen
                        )
                    }
                } else {
                    QuickTooltipController.shared.hide(token: token)
                }
            }
            .onDisappear {
                isHovered = false
                showTask?.cancel()
                showTask = nil
                QuickTooltipController.shared.hide(token: token)
            }
    }
}

extension View {
    func quickTooltip(_ text: String, delay: Duration = .milliseconds(300)) -> some View {
        modifier(QuickTooltipModifier(text: text, delay: delay))
    }
}
