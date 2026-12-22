import AppKit
import CoreGraphics

/// Drives the system's native "Show Desktop" (all windows slide to the screen edges) from the
/// four/five-finger spread while LaunchpadBack's gesture owns the trackpad.
/// Uses Dock's `com.apple.showdesktop.awake` notification so the effect works even when the
/// system gesture switch itself is off.
@MainActor
final class DesktopReveal {
    static let shared = DesktopReveal()

    private typealias DockNotifyFn = @convention(c) (CFString, Int32) -> Void

    private var notifyFn: DockNotifyFn?
    private var revealed = false
    private var lastToggle: TimeInterval = 0

    private init() {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        if dlopen(path, RTLD_NOW) != nil,
           let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSendNotification") {
            notifyFn = unsafeBitCast(ptr, to: DockNotifyFn.self)
        }
    }

    /// True while the system is showing the desktop.
    var isRevealed: Bool {
        sync()
        return revealed
    }

    /// Spread: slide all windows to the edges to show the desktop.
    func reveal() {
        sync()
        guard !revealed else { return }
        toggle()
        revealed = true
        gestureDebugLog("desktop reveal (native show desktop)")
    }

    /// Pinch / leave: slide the windows back and return to the previous app.
    func restore() {
        sync()
        guard revealed else { return }
        toggle()
        revealed = false
        gestureDebugLog("desktop restore")
    }

    private func toggle() {
        lastToggle = ProcessInfo.processInfo.systemUptime
        _ = notifyFn?("com.apple.showdesktop.awake" as CFString, 0)
    }

    /// Reconciles our flag with the real state, e.g. after the user leaves the desktop by
    /// clicking a window or pressing F11 themselves.
    private func sync() {
        guard ProcessInfo.processInfo.systemUptime - lastToggle > 0.6 else { return }
        revealed = Self.overlayPresent()
    }

    /// WindowManager's full-screen `ShowDesktopOverlay` layer that exists only while the desktop
    /// is shown.
    private static func overlayPresent() -> Bool {
        let managers = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager")
        guard !managers.isEmpty else { return false }
        let pids = Set(managers.map { $0.processIdentifier })
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for window in list {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else { continue }
            let layer = window[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 18 else { continue }
            let bounds = window[kCGWindowBounds as String] as? [String: Any]
            let width = bounds?["Width"] as? Double ?? 0
            let height = bounds?["Height"] as? Double ?? 0
            if width >= 600 && height >= 400 { return true }
        }
        return false
    }
}
