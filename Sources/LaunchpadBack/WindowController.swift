import AppKit
import SwiftUI

final class LaunchpadWindow: NSWindow {
    convenience init() {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                  styleMask: [.borderless],
                  backing: .buffered,
                  defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // Just below the Dock: like Launchpad, the Dock stays visible on top.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class WindowController {
    let window: LaunchpadWindow
    let model: LaunchpadModel
    private(set) var isVisible = false
    private var hideTask: Task<Void, Never>?

    init(model: LaunchpadModel) {
        self.model = model
        window = LaunchpadWindow()
        let host = NSHostingView(rootView: LaunchpadRootView(model: model))
        // Cover the notch / menu-bar strip too; otherwise the desktop peeks through at the top.
        host.safeAreaRegions = []
        host.autoresizingMask = [.width, .height]
        window.contentView = host
    }

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        hideTask?.cancel()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]

        window.setFrame(screen.frame, display: false)
        let dock = max(0, screen.visibleFrame.minY - screen.frame.minY)
        model.dockInset = max(dock, 16)
        model.viewSize = screen.frame.size
        model.refreshWallpaper(for: screen)

        if !isVisible { model.prepareForShow() }
        isVisible = true
        model.shown = false

        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        applyPresentation()

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard let self, self.isVisible else { return }
            withAnimation(.easeOut(duration: 0.24)) { self.model.shown = true }
        }
    }

    /// Launchpad takes over the whole screen: Dock and menu bar slide away while it's open.
    func applyPresentation() {
        guard isVisible else { return }
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
    }

    /// - Parameter launching: an app is being launched (or we already lost focus), so don't hide the app.
    func hide(launching: Bool = false) {
        guard isVisible else { return }
        isVisible = false
        // The exit is the entrance played backwards — zooming back out to 1.1 — just a touch quicker.
        withAnimation(.easeIn(duration: 0.2)) { model.shown = false }
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 215_000_000)
            guard let self, !Task.isCancelled else { return }
            self.window.orderOut(nil)
            NSApp.presentationOptions = []
            self.model.didHide()
            if !launching, NSApp.isActive { NSApp.hide(nil) }
        }
    }
}
