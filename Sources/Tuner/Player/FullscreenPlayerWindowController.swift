import AppKit
import SwiftUI

private final class KeyableFullscreenWindow: NSWindow {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
final class FullscreenPlayerWindowController: NSObject, NSWindowDelegate {
    private var window: KeyableFullscreenWindow?
    var onClose: (() -> Void)?

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    /// Exposed so the keyboard monitor can recognise the fullscreen window as a playback window.
    var windowForKeyboardEvents: NSWindow? { window }

    func show(appState: AppState, onScreen preferredScreen: NSScreen? = nil) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let screen = preferredScreen ?? NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let window = KeyableFullscreenWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.level = .mainMenu + 1
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.onEscape = { [weak appState] in
            appState?.exitPlayerFullscreen()
        }

        NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        // Show the window before installing the hosting view so the video slot is created
        // inside a visible window (surface ownership requires a visible window).
        window.makeKeyAndOrderFront(nil)
        let hosting = NSHostingView(
            rootView: PlayerStageView(isCompact: false, surface: .fullscreen)
                .environment(appState)
                .preferredColorScheme(.dark)
        )
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        window.setFrame(frame, display: true)
        self.window = window
    }

    func close() {
        NSApp.presentationOptions = []
        guard let window else { return }
        window.delegate = nil
        window.close()
        self.window = nil
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.presentationOptions = []
        window = nil
        onClose?()
    }
}
