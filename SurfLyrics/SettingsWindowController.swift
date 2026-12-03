import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(appState: AppState) {
        if window == nil {
            window = makeWindow(appState: appState)
        }

        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            window = nil
        }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        // SwiftUI can reset AppKit's minimum while attaching the split view.
        NSSize(width: max(580, frameSize.width), height: max(360, frameSize.height))
    }

    private func makeWindow(appState: AppState) -> NSWindow {
        let contentView = NSHostingView(rootView: SettingsView(appState: appState))
        contentView.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = contentView
        window.title = SettingsSection.display.title
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar(identifier: "SurfLyricsSettingsToolbar")
        window.setContentSize(NSSize(width: 660, height: 420))
        window.minSize = NSSize(width: 580, height: 360)
        window.isReleasedWhenClosed = false
        window.delegate = self
        return window
    }
}
