import AppKit
import SwiftUI

/// Centers the menu bar popover under its menu bar item. `MenuBarExtra` lines the window's left edge up with
/// the item instead and does so again whenever the window opens or changes size, so this re-centers it on
/// each of those. Near a screen edge the window stays inside the screen.
struct MenuBarPopoverCentering: NSViewRepresentable {
    func makeNSView(context: Context) -> CenteringView {
        CenteringView()
    }

    func updateNSView(_ nsView: CenteringView, context: Context) {}

    final class CenteringView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            guard let window else { return }
            let names = [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didBecomeKeyNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.center() }
                })
            }
            center()
        }

        private func center() {
            guard let window, let screen = window.screen ?? NSScreen.main,
                  let itemFrame = Self.statusItemFrame(on: screen)
            else {
                return
            }
            let visible = screen.visibleFrame
            let width = window.frame.width
            let x = min(max(itemFrame.midX - width / 2, visible.minX), visible.maxX - width).rounded()
            // Moving the window posts another move notification; stop once it is in place.
            guard abs(window.frame.minX - x) >= 1 else { return }
            window.setFrameOrigin(NSPoint(x: x, y: window.frame.minY))
        }

        /// The menu bar item's frame on screen: the status bar window that holds the app's only status item,
        /// on the popover's own screen. Without one there (another display's menu bar), the popover is left
        /// where `MenuBarExtra` put it rather than pulled toward an item on a different screen.
        private static func statusItemFrame(on screen: NSScreen) -> NSRect? {
            NSApp.windows.first { window in
                window.className.contains("NSStatusBarWindow") && window.isVisible
                    && screen.frame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY))
            }?.frame
        }
    }
}
