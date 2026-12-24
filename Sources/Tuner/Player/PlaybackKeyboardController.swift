import AppKit
import Foundation
import TunerCore

/// Single local key-down monitor for playback controls. Conservative by design: it only handles
/// a key when a playback window is key, no overlay/modal is up, the first responder is not a
/// text input or a control that uses keys itself, and the key resolves to a real playback action.
@MainActor
final class PlaybackKeyboardController {
    private weak var appState: AppState?
    @ObservationIgnored private nonisolated(unsafe) var monitor: Any?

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

        // Nothing loaded: every key belongs to the app.
        guard appState.playerEngine.currentItem != nil else { return event }

        // Cmd/Ctrl/Option combinations, Tab and Return/Enter are never handled.
        let flags = event.modifierFlags
        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            return event
        }
        if [48, 36, 76].contains(event.keyCode) { return event }

        // Only the three playback windows may receive playback shortcuts.
        guard let window = NSApp.keyWindow ?? event.window,
              appState.isPlaybackWindow(window) else { return event }

        // Sheets, alerts, popovers, menus and in-app detail overlays keep their keys.
        if isOverlayPresent(appState) { return event }

        // Text input takes precedence (including Esc, which belongs to the field editor).
        if let responder = window.firstResponder, isTextInput(responder) {
            return event
        }

        // Controls that use keys themselves keep them.
        if let responder = window.firstResponder, isInteractiveControl(responder) {
            return event
        }

        guard let key = mapKey(event) else { return event }
        let modifiers = mapModifiers(flags)
        let itemKind = appState.playerEngine.currentItem?.kind
        let resolution = PlaybackKeyboard.resolve(key: key, modifiers: modifiers, itemKind: itemKind)

        switch resolution {
        case .passThrough, .consume:
            return event
        case .action(let action):
            if event.isARepeat && !action.allowsRepeat {
                // Swallow auto-repeat of a bound single-shot playback key so it does not beep.
                return nil
            }
            let handled = appState.performPlaybackKeyAction(action)
            return handled ? nil : event
        }
    }

    private func isOverlayPresent(_ appState: AppState) -> Bool {
        if NSApp.modalWindow != nil { return true }
        if appState.isAddAccountSheetPresented
            || appState.isNewPlaylistSheetPresented
            || appState.isRecordingStopConfirmationPresented {
            return true
        }
        if appState.selectedMovie != nil || appState.selectedSeries != nil { return true }
        for window in NSApp.windows where window.isVisible {
            if window.isSheet { return true }
            let className = String(describing: type(of: window)).lowercased()
            if className.contains("popover") || className.contains("menu") || className.contains("alert") {
                return true
            }
        }
        return false
    }

    private func isTextInput(_ responder: NSResponder) -> Bool {
        if responder is NSTextView { return true }
        if responder is NSTextField { return true }
        if responder is NSSearchField { return true }
        return false
    }

    private func isInteractiveControl(_ responder: NSResponder) -> Bool {
        // Fast path for the normal playback case: the video slot and window never need the
        // expensive superview/accessibility walk.
        if responder is NSWindow { return false }
        if responder is VideoSlotNSView { return false }
        if let activeSlot = appState?.playerEngine.activeVideoSlot, responder === activeSlot {
            return false
        }
        let blockedTypes: [AnyClass] = [
            NSTableView.self,
            NSOutlineView.self,
            NSCollectionView.self,
            NSButton.self,
            NSPopUpButton.self,
            NSSegmentedControl.self,
            NSSlider.self,
            NSStepper.self,
            NSComboBox.self,
            NSDatePicker.self,
            NSColorWell.self
        ]
        if blockedTypes.contains(where: { responder.isKind(of: $0) }) { return true }
        let blockingTokens = [
            "tableview", "outlineview", "collectionview", "listview",
            "rowview", "button", "slider", "picker", "segmented",
            "toggle", "switch", "stepper", "combobox"
        ]
        var current: NSResponder? = responder
        var depth = 0
        while let node = current, depth < 24 {
            let name = String(describing: type(of: node)).lowercased()
            if blockingTokens.contains(where: { name.contains($0) }) { return true }
            if let view = node as? NSView {
                if let role = view.accessibilityRole(), Self.blockedAccessibilityRoles.contains(role) {
                    return true
                }
                current = view.superview
            } else if let next = node.nextResponder, next !== node {
                current = next
            } else {
                current = nil
            }
            depth += 1
        }
        return false
    }

    private static let blockedAccessibilityRoles: Set<NSAccessibility.Role> = [
        .button, .checkBox, .radioButton, .slider, .popUpButton, .menuButton,
        .comboBox, .table, .outline, .list, .row, .browser
    ]

    private func mapModifiers(_ flags: NSEvent.ModifierFlags) -> PlaybackModifiers {
        var modifiers: PlaybackModifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        return modifiers
    }

    private func mapKey(_ event: NSEvent) -> PlaybackKey? {
        // Layout-independent non-printable keys by key code.
        if let key = mapNonPrintableKeyCode(event.keyCode) { return key }
        // Tap digits from the produced character (handles Shift+digit on layouts like AZERTY).
        for raw in [event.characters, event.charactersIgnoringModifiers] {
            guard let raw, !raw.isEmpty else { continue }
            let lowered = raw.lowercased()
            if let key = mapCharacter(lowered) {
                return key
            }
        }
        // Numpad plus/minus are punctuation too.
        switch event.keyCode {
        case 69: return .equal
        case 78: return .minus
        default: return nil
        }
    }

    private func mapNonPrintableKeyCode(_ code: UInt16) -> PlaybackKey? {
        switch code {
        case 49: return .space
        case 123: return .leftArrow
        case 124: return .rightArrow
        case 125: return .downArrow
        case 126: return .upArrow
        case 51, 117: return .backspace
        case 53: return .escape
        case 115: return .home
        default: return nil
        }
    }

    private static let characterKeys: [Character: PlaybackKey] = [
        "k": .letterK,
        "j": .letterJ,
        "l": .letterL,
        "m": .letterM,
        "f": .letterF,
        "p": .letterP,
        "n": .letterN,
        "c": .letterC,
        "a": .letterA,
        "z": .letterZ,
        "r": .letterR,
        "i": .letterI,
        "=": .equal,
        "+": .equal,
        "-": .minus,
        "_": .minus,
        "[": .leftBracket,
        "]": .rightBracket,
        // Layout-independent speed alternatives in addition to [ and ].
        "<": .leftBracket,
        ",": .leftBracket,
        ">": .rightBracket,
        ".": .rightBracket,
        "\\": .backslash
    ]

    private func mapCharacter(_ lowered: String) -> PlaybackKey? {
        guard lowered.count == 1, let first = lowered.first else { return nil }
        if first.isASCII, first.isNumber, let digit = first.wholeNumberValue {
            return .digit(digit)
        }
        return Self.characterKeys[first]
    }

}
