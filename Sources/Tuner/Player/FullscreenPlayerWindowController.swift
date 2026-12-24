import AppKit
import SwiftUI

private final class KeyableFullscreenWindow: NSWindow {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
final class FullscreenPlayerWindowController: NSObject, NSWindowDelegate {
    private var window: KeyableFullscreenWindow?
    private nonisolated(unsafe) var appActivationObservers: [NSObjectProtocol] = []
    var onClose: (() -> Void)?

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    /// Exposed so the keyboard monitor can recognise the fullscreen window as a playback window.
    var windowForKeyboardEvents: NSWindow? { window }

    deinit {
        for observer in appActivationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func show(appState: AppState, onScreen preferredScreen: NSScreen? = nil) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            syncPresentationOptions()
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
        // Stay at normal window level on the current Space so Cmd+Tab, other apps,
        // and Space switching are never hijacked.
        window.level = .normal
        window.collectionBehavior = [.managed]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.onEscape = { [weak appState] in
            appState?.exitPlayerFullscreen()
        }

        self.window = window
        installAppActivationObservers()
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
    }

    func close() {
        removeAppActivationObservers()
        NSApp.presentationOptions = []
        guard let window else { return }
        window.delegate = nil
        window.close()
        self.window = nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        syncPresentationOptions()
    }

    func windowDidResignKey(_ notification: Notification) {
        syncPresentationOptions()
    }

    func windowWillClose(_ notification: Notification) {
        removeAppActivationObservers()
        NSApp.presentationOptions = []
        window = nil
        onClose?()
    }

    private func installAppActivationObservers() {
        removeAppActivationObservers()
        let center = NotificationCenter.default
        let becameActive = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncPresentationOptions()
            }
        }
        let resignedActive = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncPresentationOptions()
            }
        }
        appActivationObservers = [becameActive, resignedActive]
    }

    private func removeAppActivationObservers() {
        for observer in appActivationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appActivationObservers.removeAll()
    }

    private func syncPresentationOptions() {
        guard let window, window.isVisible, NSApp.isActive else {
            NSApp.presentationOptions = []
            return
        }
        let keyWindow = NSApp.keyWindow
        let ownsKeyFocus = window.isKeyWindow || keyWindow?.parent === window
        NSApp.presentationOptions = ownsKeyFocus ? [.autoHideMenuBar, .autoHideDock] : []
    }
}
