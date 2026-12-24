import AppKit
import SwiftUI
import TunerCore

struct KeyboardShortcutsView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Keyboard Shortcuts")
                    .font(.title2.weight(.semibold))
                Text(
                    "Shortcuts work in the main window, the mini-player and fullscreen. "
                    + "They are ignored when nothing is loaded, in other windows, while typing in "
                    + "a text field or while a list or control has focus, and when a sheet, alert, "
                    + "popover, menu or detail overlay is open."
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(PlaybackKeyboard.shortcutGroups, id: \.group) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(section.group)
                            .font(.headline)
                        Divider()
                        ForEach(section.shortcuts) { shortcut in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(shortcut.action)
                                    .font(.callout)
                                Spacer(minLength: 12)
                                Text(shortcut.keys)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor
final class KeyboardShortcutsWindowController: NSObject {
    static let shared = KeyboardShortcutsWindowController()
    private var window: NSWindow?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingView(
            rootView: KeyboardShortcutsView()
                .preferredColorScheme(.dark)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 650),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        window.title = "Keyboard Shortcuts"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 360)
        window.contentView = hosting
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }
}
