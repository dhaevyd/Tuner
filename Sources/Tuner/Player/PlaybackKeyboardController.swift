import AppKit
import Foundation
import TunerCore

/// Single local key-down monitor for playback controls. Works identically regardless of
/// which app window is key (main window, mini-player panel, borderless fullscreen window).
@MainActor
final class PlaybackKeyboardController {
    private weak var appState: AppState?
    private var monitor: Any?

    init(appState: AppState) {
        self.appState = appState
        install()
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func install() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let appState else { return event }

        let window = NSApp.keyWindow ?? event.window
        let keyCode = event.keyCode

        // Sheets, alerts, popovers, menus and other auxiliary windows keep their keys.
        if isModalOrAuxiliaryWindowFrontmost(window) {
            return event
        }

        // Text input takes precedence. Esc releases focus from the search field / field editor.
        if let responder = window?.firstResponder, isTextInput(responder) {
            if keyCode == 53 {
                appState.releaseTextInputFocus()
                return nil
            }
            return event
        }

        guard let key = mapKey(event) else { return event }
        let modifiers = mapModifiers(event.modifierFlags)
        let itemKind = appState.playerEngine.currentItem?.kind
        let resolution = PlaybackKeyboard.resolve(key: key, modifiers: modifiers, itemKind: itemKind)

        switch resolution {
        case .passThrough:
            return event
        case .consume:
            return nil
        case .action(let action):
            if event.isARepeat && !action.allowsRepeat {
                return nil
            }
            let handled = appState.performPlaybackKeyAction(action)
            return handled ? nil : event
        }
    }

    private func isTextInput(_ responder: NSResponder) -> Bool {
        if responder is NSTextView { return true }
        if responder is NSTextField { return true }
        if responder is NSSearchField { return true }
        return false
    }

    private func isModalOrAuxiliaryWindowFrontmost(_ keyWindow: NSWindow?) -> Bool {
        if NSApp.modalWindow != nil { return true }

        for window in NSApp.windows where window.isVisible {
            let className = String(describing: type(of: window)).lowercased()
            if window.isSheet
                || className.contains("popover")
                || className.contains("menu")
                || className.contains("alert") {
                return true
            }
        }

        if let keyWindow {
            if let miniPanel = appState?.miniPlayerController.panelForKeyboardEvents, keyWindow === miniPanel {
                return false
            }
            if let fullscreen = appState?.fullscreenController.windowForKeyboardEvents, keyWindow === fullscreen {
                return false
            }
            // Popovers/panels/other auxiliary windows are not playback windows.
            if keyWindow is NSPanel { return true }
            if !keyWindow.canBecomeMain && keyWindow.styleMask.contains(.borderless) == false {
                return true
            }
        }
        return false
    }

    private func mapModifiers(_ flags: NSEvent.ModifierFlags) -> PlaybackModifiers {
        var modifiers: PlaybackModifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        return modifiers
    }

    private func mapKey(_ event: NSEvent) -> PlaybackKey? {
        if let key = mapKeyCode(event.keyCode) { return key }
        let raw = event.charactersIgnoringModifiers ?? ""
        let lowered = raw.lowercased()
        if lowered.isEmpty { return nil }
        if let key = mapCharacter(lowered) { return key }
        return .other(lowered)
    }

    private func mapKeyCode(_ code: UInt16) -> PlaybackKey? {
        switch code {
        case 49: return .space
        case 123: return .leftArrow
        case 124: return .rightArrow
        case 125: return .downArrow
        case 126: return .upArrow
        case 51, 117: return .backspace
        case 53: return .escape
        case 115: return .home
        case 24, 69: return .equal
        case 27, 78: return .minus
        case 33: return .leftBracket
        case 30: return .rightBracket
        case 42: return .backslash
        default: return nil
        }
    }

    private func mapCharacter(_ lowered: String) -> PlaybackKey? {
        guard lowered.count == 1, let first = lowered.first else { return nil }
        if let digit = first.wholeNumberValue, first.isNumber {
            return .digit(digit)
        }
        switch first {
        case "k": return .letterK
        case "j": return .letterJ
        case "l": return .letterL
        case "m": return .letterM
        case "f": return .letterF
        case "p": return .letterP
        case "n": return .letterN
        case "c": return .letterC
        case "a": return .letterA
        case "z": return .letterZ
        case "r": return .letterR
        case "i": return .letterI
        case "=", "+": return .equal
        case "-", "_": return .minus
        case "[": return .leftBracket
        case "]": return .rightBracket
        case "\\": return .backslash
        default: return .other(lowered)
        }
    }
}
