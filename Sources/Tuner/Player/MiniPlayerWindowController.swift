import AppKit
import SwiftUI

@MainActor
final class MiniPlayerWindowController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    var onClose: (() -> Void)?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func show(appState: AppState) {
        if let existing = panel {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let contentRect = NSRect(x: 0, y: 0, width: 420, height: 236)
        let panel = NSPanel(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = appState.playerEngine.currentItem?.title ?? "Tuner Mini-Player"
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.aspectRatio = NSSize(width: 16, height: 9)
        panel.minSize = NSSize(width: 280, height: 158)
        panel.backgroundColor = .black
        panel.delegate = self

        let hosting = NSHostingView(
            rootView: PlayerStageView(isCompact: true)
                .environment(appState)
                .preferredColorScheme(.dark)
        )
        panel.contentView = hosting

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.maxX - contentRect.width - 24,
                y: visible.minY + 24
            )
            panel.setFrameOrigin(origin)
        }

        panel.orderFrontRegardless()
        self.panel = panel
    }

    func close() {
        panel?.close()
        panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        onClose?()
    }
}
