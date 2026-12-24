import AppKit
import SwiftUI

@MainActor
final class MiniPlayerWindowController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var isProgrammaticClose = false
    /// Asked before the user closes the panel; return false to keep it open.
    var onUserCloseRequest: (() -> Bool)?
    /// Called after the user closes the panel with its close button.
    var onUserClose: (() -> Void)?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    /// Exposed so the keyboard monitor can recognise the mini-player as a playback window.
    var panelForKeyboardEvents: NSPanel? { panel }

    /// Screen the mini-player currently sits on (used when opening fullscreen from it).
    var currentScreen: NSScreen? { panel?.screen }

    func show(appState: AppState) {
        isProgrammaticClose = false
        if let existing = panel {
            existing.title = appState.playerEngine.currentItem?.title ?? "Tuner Mini-Player"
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
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.aspectRatio = NSSize(width: 16, height: 9)
        panel.minSize = NSSize(width: 280, height: 158)
        panel.backgroundColor = .black
        panel.hidesOnDeactivate = false
        panel.standardWindowButton(.zoomButton)?.isEnabled = false
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.delegate = self

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.maxX - contentRect.width - 24,
                y: visible.minY + 24
            )
            panel.setFrameOrigin(origin)
        }

        // Order the panel front before installing the hosting view so its video slot is
        // created inside a visible window (surface ownership requires a visible window).
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
        let hosting = NSHostingView(
            rootView: PlayerStageView(isCompact: true, surface: .miniPlayer)
                .environment(appState)
                .preferredColorScheme(.dark)
        )
        hosting.frame = contentRect
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
    }

    func updateTitle(_ title: String?) {
        panel?.title = title ?? "Tuner Mini-Player"
    }

    func close() {
        guard let panel else { return }
        isProgrammaticClose = true
        panel.close()
        self.panel = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isProgrammaticClose { return true }
        return onUserCloseRequest?() ?? true
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        if isProgrammaticClose {
            isProgrammaticClose = false
            return
        }
        onUserClose?()
    }
}
