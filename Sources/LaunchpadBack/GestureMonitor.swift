import AppKit
import CoreFoundation
import QuartzCore

// MARK: - Optional file log (enabled by creating /tmp/launchpad-gesture-debug)

private let gestureDebugPath = "/tmp/launchpad-gesture.log"
private let gestureDebugLock = NSLock()

func gestureLoggingEnabled() -> Bool {
    FileManager.default.fileExists(atPath: "/tmp/launchpad-gesture-debug")
}

func gestureDebugLog(_ message: String) {
    guard gestureLoggingEnabled() else { return }
    gestureDebugLock.lock()
    defer { gestureDebugLock.unlock() }
    let line = "\(String(format: "%.3f", Date().timeIntervalSince1970)) \(message)\n"
    let url = URL(fileURLWithPath: gestureDebugPath)
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

/// User preference for the five-finger gesture. Defaults to on.
enum GestureSetting {
    private static let key = "gestureEnabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Five-finger trackpad gesture

private typealias MTContactCallback = @convention(c) (Int32, UnsafePointer<UInt8>?, Int32, Double, Int32) -> Int32

private func mtFrameCallback(_ device: Int32, _ data: UnsafePointer<UInt8>?, _ count: Int32, _ timestamp: Double, _ frame: Int32) -> Int32 {
    GestureMonitor.shared.handleFrame(device: device, count: Int(count), data: data)
    return 0
}

/// Reads raw touches from every trackpad through the private MultitouchSupport framework.
/// A five-finger pinch (fingers coming together) triggers `onPinchIn` (open);
/// a five-finger spread (fingers moving apart) triggers `onSpreadOut` (close).
/// One touch session fires at most once, so a gesture can't toggle twice.
final class GestureMonitor {
    static let shared = GestureMonitor()

    /// Called on the main actor when five fingers pinch in.
    var onPinchIn: (@MainActor () -> Void)?
    /// Called on the main actor when five fingers spread out.
    var onSpreadOut: (@MainActor () -> Void)?

    private typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterFn = @convention(c) (UnsafeMutableRawPointer?, MTContactCallback?) -> Void
    private typealias UnregisterFn = @convention(c) (UnsafeMutableRawPointer?, MTContactCallback?) -> Void
    private typealias StartFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    private typealias StopFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias IsRunningFn = @convention(c) (UnsafeMutableRawPointer?) -> Bool

    // One contact in the array handed to the callback (96 bytes each on macOS 14–27):
    //   0  frame (Int32)        8  timestamp (Double)     16 identifier (Int32)
    //   20 state (Int32)        24/28 unused             32 normalized.pos.x (Float)
    //   36 normalized.pos.y     40 velocity              48 size ...
    private static let contactStride = 96
    private static let stateOffset = 20
    private static let posXOffset = 32
    private static let posYOffset = 36

    private var deviceList: CFArray?
    private var registeredDevices: [UnsafeMutableRawPointer] = []
    private var scanTimer: DispatchSourceTimer?
    private var createList: CreateListFn?
    private var registerCallback: RegisterFn?
    private var unregisterCallback: UnregisterFn?
    private var startDevice: StartFn?
    private var stopDevice: StopFn?
    private var isRunning: IsRunningFn?
    private var isDebugLogging = false
    private var started = false

    private let lock = NSLock()
    private var sessionActive = false
    private var fired = false
    private var sessionStart: Double = 0
    private var lastFiveTime: Double = 0
    private var warmMin: Double = 0
    private var warmMax: Double = 0
    private var sessionFingerCount = 0
    private var lastDebugSignature = ""
    private var debugFrameCount = 0
    private var totalFrames = 0

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        isDebugLogging = gestureLoggingEnabled()
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW),
              let createPtr = dlsym(handle, "MTDeviceCreateList"),
              let registerPtr = dlsym(handle, "MTRegisterContactFrameCallback"),
              let startPtr = dlsym(handle, "MTDeviceStart") else {
            gestureDebugLog("start: dlopen/dlsym failed: \(String(cString: dlerror()))")
            started = false
            return
        }
        createList = unsafeBitCast(createPtr, to: CreateListFn.self)
        registerCallback = unsafeBitCast(registerPtr, to: RegisterFn.self)
        startDevice = unsafeBitCast(startPtr, to: StartFn.self)
        if let ptr = dlsym(handle, "MTRegisterContactFrameCallback") { registerCallback = unsafeBitCast(ptr, to: RegisterFn.self) }
        if let ptr = dlsym(handle, "MTUnregisterContactFrameCallback") { unregisterCallback = unsafeBitCast(ptr, to: UnregisterFn.self) }
        if let ptr = dlsym(handle, "MTDeviceStop") { stopDevice = unsafeBitCast(ptr, to: StopFn.self) }
        if let ptr = dlsym(handle, "MTDeviceIsRunning") { isRunning = unsafeBitCast(ptr, to: IsRunningFn.self) }

        scanDevices(reason: "start")
        // Devices may not be ready yet at login; retry until one shows up, then stop scanning.
        guard registeredDevices.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in self?.scanDevices(reason: "timer") }
        timer.resume()
        scanTimer = timer
    }

    private func scanDevices(reason: String) {
        guard registeredDevices.isEmpty, let createList, let registerCallback, let startDevice else { return }
        guard let list = createList()?.takeRetainedValue() else {
            gestureDebugLog("scan(\(reason)): no list")
            return
        }
        let count = CFArrayGetCount(list)
        if reason == "start" || count != 0 || isDebugLogging {
            gestureDebugLog("scan(\(reason)): devices=\(count)")
        }
        guard count > 0 else { return }
        deviceList = list
        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            registeredDevices.append(device)
            registerCallback(device, mtFrameCallback)
            let status = startDevice(device, 0)
            let running = isRunning?(device) ?? false
            gestureDebugLog("  device start=\(status) running=\(running)")
        }
        scanTimer?.cancel()
        scanTimer = nil
    }

    /// Stops reading touches and releases every registered trackpad.
    func stop() {
        guard started else { return }
        started = false
        scanTimer?.cancel()
        scanTimer = nil
        for device in registeredDevices {
            unregisterCallback?(device, mtFrameCallback)
            stopDevice?(device)
        }
        registeredDevices.removeAll()
        deviceList = nil
        lock.lock()
        sessionActive = false
        fired = false
        sessionStart = 0
        lastFiveTime = 0
        warmMin = 0
        warmMax = 0
        sessionFingerCount = 0
        lastDebugSignature = ""
        debugFrameCount = 0
        totalFrames = 0
        lock.unlock()
        gestureDebugLog("stop")
    }

    /// Runs on MultitouchSupport's callback thread.
    fileprivate func handleFrame(device: Int32, count: Int, data: UnsafePointer<UInt8>?) {
        let now = CACurrentMediaTime()
        guard count >= 0, let data else {
            logFrameThrottled(count: count, states: 0, spread: 0, touching: 0)
            return
        }
        let raw = UnsafeRawPointer(data)
        var touching: [(x: Double, y: Double)] = []
        touching.reserveCapacity(5)
        var stateCode = 0
        for i in 0..<count {
            let base = i * Self.contactStride
            let state = raw.load(fromByteOffset: base + Self.stateOffset, as: Int32.self)
            stateCode = min(stateCode &* 10 &+ Int(state % 10), 99_999)
            guard (3...5).contains(state) else { continue }
            let x = Double(raw.load(fromByteOffset: base + Self.posXOffset, as: Float.self))
            let y = Double(raw.load(fromByteOffset: base + Self.posYOffset, as: Float.self))
            touching.append((x, y))
        }

        let fingerCount = touching.count
        var spread = 0.0
        if fingerCount == 4 || fingerCount == 5 {
            let countD = Double(fingerCount)
            let cx = touching.reduce(0.0) { $0 + $1.x } / countD
            let cy = touching.reduce(0.0) { $0 + $1.y } / countD
            let radius = touching.reduce(0.0) { sum, p in
                let dx = p.x - cx
                let dy = p.y - cy
                return sum + (dx * dx + dy * dy).squareRoot()
            }
            spread = radius / countD
        } else {
            logFrameThrottled(count: count, states: stateCode, spread: 0, touching: fingerCount)
            return
        }

        var action: (@MainActor () -> Void)?

        lock.lock()
        let gap = now - lastFiveTime
        lastFiveTime = now
        if !sessionActive || gap > 0.15 {
            // Fresh placement of four or five fingers: remember the starting pose.
            sessionActive = true
            fired = false
            sessionStart = now
            warmMin = spread
            warmMax = spread
            sessionFingerCount = fingerCount
            debugLog("session start fingers=\(fingerCount) spread=\(fmt(spread))")
        } else if sessionFingerCount != fingerCount {
            // Finger count changed before the gesture fired: measure again for the new count.
            sessionFingerCount = fingerCount
            if !fired {
                sessionStart = now
                warmMin = spread
                warmMax = spread
                debugLog("finger count -> \(fingerCount), restart spread=\(fmt(spread))")
            }
        } else if !fired {
            if now - sessionStart < 0.05 {
                // Capture the pose the fingers started from (widest = before a pinch, tightest = before a spread).
                if spread < warmMin { warmMin = spread }
                if spread > warmMax { warmMax = spread }
            } else {
                let shrink = warmMax - spread
                let grow = spread - warmMin
                debugLog("check spread=\(fmt(spread)) range=[\(fmt(warmMin)),\(fmt(warmMax))] shrink=\(fmt(shrink)) grow=\(fmt(grow))")
                if spread <= warmMax * 0.80 && shrink >= 0.032 {
                    fired = true
                    action = onPinchIn
                    debugLog("FIRE pinch-in")
                } else if spread >= warmMin * 1.22 && grow >= 0.028 {
                    fired = true
                    action = onSpreadOut
                    debugLog("FIRE spread-out")
                }
            }
        }
        lock.unlock()

        logFrameThrottled(count: count, states: stateCode, spread: spread, touching: 5)

        guard let action else { return }
        if isDebugLogging {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { Self.logSystemState("afterFire") }
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { action() }
            NativeAppsWindowDismisser.shared.dismissIfNeeded()
        }
    }

    /// Debug helper: records which process / windows are on screen right after a gesture fires.
    static func logSystemState(_ tag: String) {
        guard gestureLoggingEnabled() else { return }
        let workspace = NSWorkspace.shared
        let front = workspace.frontmostApplication?.bundleIdentifier ?? "nil"
        let running = workspace.runningApplications.compactMap { app -> String? in
            guard let id = app.bundleIdentifier else { return nil }
            let l = id.lowercased()
            guard l.contains("spotlight") || l.contains("apps") || l.contains("launchpad") || l.contains("systemuiserver") || id == "com.apple.dock" else { return nil }
            return "\(id)[\(app.processIdentifier)]"
        }.sorted()
        gestureDebugLog("state[\(tag)] front=\(front) running=\(running.joined(separator: ","))")
        if let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var seen: [String] = []
            for w in windows {
                let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
                let layer = w[kCGWindowLayer as String] as? Int ?? 0
                let alpha = w[kCGWindowAlpha as String] as? Double ?? 0
                let bounds = w[kCGWindowBounds as String] as? [String: Any]
                let height = bounds?["Height"] as? Double ?? 0
                guard height > 300 else { continue }
                let item = "\(owner)(layer=\(layer),alpha=\(String(format: "%.2f", alpha)),h=\(Int(height)))"
                if !seen.contains(item) { seen.append(item) }
            }
            gestureDebugLog("windows[\(tag)] \(seen.joined(separator: " | "))")
        }
    }

    private func logFrameThrottled(count: Int, states: Int, spread: Double, touching: Int) {
        guard isDebugLogging else { return }
        lock.lock()
        totalFrames += 1
        let signature = "\(count)/\(states)/\(touching)"
        if signature == lastDebugSignature {
            debugFrameCount += 1
            let shouldLog = debugFrameCount % 12 == 0 || totalFrames <= 3
            if shouldLog {
                gestureDebugLog("frame #\(totalFrames) count=\(count) states=\(states) touching=\(touching) spread=\(fmt(spread))")
            }
            lock.unlock()
        } else {
            lastDebugSignature = signature
            debugFrameCount = 0
            gestureDebugLog("frame #\(totalFrames) count=\(count) states=\(states) touching=\(touching) spread=\(fmt(spread)) [sig change]")
            lock.unlock()
        }
    }

    /// Caller holds `lock` (or is in a single-threaded setup path).
    private func debugLog(_ message: String) {
        guard isDebugLogging else { return }
        gestureDebugLog(message)
    }

    private func fmt(_ value: Double) -> String {
        String(format: "%.4f", value)
    }
}

// MARK: - Dismiss the system App browser window

/// The system's full-screen Apps browser is a window owned by Siri AI (`com.apple.campo`, layer 23).
/// Its trackpad settings could not be turned off reliably, so whenever our gesture fires we watch
/// for that window and toggle it shut through the same Dock notification Apps.app uses.
final class NativeAppsWindowDismisser {
    static let shared = NativeAppsWindowDismisser()

    private var timer: Timer?
    private var ticksLeft = 0
    private var lastToggle: TimeInterval = 0

    private let toggle: ((CFString, Int32) -> Void)? = {
        dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (CFString, Int32) -> Void).self)
    }()

    private init() {}

    func dismissIfNeeded() {
        ticksLeft = max(ticksLeft, 60) // about 1.2 s
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated { self?.tick(timer) }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick(_ timer: Timer) {
        ticksLeft -= 1
        if let alpha = Self.nativeAppsWindowAlpha(), alpha > 0.02 {
            let now = CACurrentMediaTime()
            if now - lastToggle > 0.55, let toggle {
                lastToggle = now
                gestureDebugLog("dismiss native Apps window (alpha=\(String(format: "%.2f", alpha))) -> launchpad.toggle")
                toggle("com.apple.launchpad.toggle" as CFString, 0)
            }
        }
        if ticksLeft <= 0 {
            timer.invalidate()
            self.timer = nil
        }
    }

    /// Alpha of Siri AI's full-screen Apps browser window, if it is on screen.
    static func nativeAppsWindowAlpha() -> Double? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        var result: Double?
        for w in list {
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 0
            let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let width = bounds["Width"] as? Double ?? 0
            let height = bounds["Height"] as? Double ?? 0
            guard owner == "Siri", layer >= 23, width > 500, height > 400 else { continue }
            result = max(result ?? 0, alpha)
        }
        return result
    }
}

// MARK: - System gesture switches

/// Keeps the system's own five-finger gestures out of the way while LaunchpadBack's gesture is on,
/// and restores whatever was there before when the gesture is turned off or the app exits.
/// Managed switches:
/// - trackpad pinch prefs in `com.apple.AppleMultitouchTrackpad` (+ Bluetooth trackpad) and their
///   current-host NSGlobalDomain mirrors,
/// - `com.apple.spotlight` `trackpadAppBrowseEnabled` (Siri AI's full-screen Apps browser),
/// - Dock's `showDesktopGestureEnabled` through CoreDockCopyPreferences / CoreDockSetPreferences.
@MainActor
final class NativeAppsDisabler {
    static let shared = NativeAppsDisabler()

    private struct OriginalPrefs: Codable {
        var ints: [String: Int] = [:]
        var spotlightPresent = false
        var spotlightValue = 0
        var desktopEnabled = true
    }

    private let nativeAppBundleID = "com.apple.apps.launcher"
    private let originalPrefsKey = "gestureOriginalSystemPrefs"
    private let trackpadDomains = [
        "com.apple.AppleMultitouchTrackpad",
        "com.apple.driver.AppleBluetoothMultitouch.trackpad",
    ]
    private let pinchKeys = [
        "TrackpadFiveFingerPinchGesture",
        "TrackpadFourFingerPinchGesture",
    ]
    private let hostPinchKeys = [
        "com.apple.trackpad.fiveFingerPinchSwipeGesture",
        "com.apple.trackpad.fourFingerPinchSwipeGesture",
    ]
    private var observer: NSObjectProtocol?
    private var active = false

    private init() {}

    /// - Parameter enabled: `true` suppresses the system gestures, `false` restores the originals.
    func setEnabled(_ enabled: Bool) {
        if enabled {
            captureOriginalsIfNeeded()
            applySuppression()
            active = true
            terminateNativeAppsIfRunning()
        } else {
            active = false
            restoreOriginals()
        }
        installObserverIfNeeded()
    }

    // MARK: Applying suppression

    private func applySuppression() {
        var trackpadChanged = false
        for domain in trackpadDomains {
            for key in pinchKeys where readDefault(domain, key) != 0 {
                writeDefault(domain, key, 0)
                trackpadChanged = true
            }
        }
        for key in hostPinchKeys where readDefault("NSGlobalDomain", key, currentHost: true) != 0 {
            writeDefault("NSGlobalDomain", key, 0, currentHost: true)
            trackpadChanged = true
        }
        // The full-screen Apps browser gesture lives in the lowercase `com.apple.spotlight` suite.
        var spotlightChanged = false
        if readDefault("com.apple.spotlight", "trackpadAppBrowseEnabled") != 0 {
            writeBoolDefault("com.apple.spotlight", "trackpadAppBrowseEnabled", false)
            spotlightChanged = true
        }
        let desktopChanged = setDockShowDesktopGesture(false)
        if trackpadChanged || spotlightChanged || desktopChanged {
            gestureDebugLog("suppress system gestures: notifying + restarting Dock")
            notifyTrackpadChanged()
            run("/usr/bin/killall", ["Dock"])
        }
        if spotlightChanged {
            run("/usr/bin/killall", ["Siri AI"])
        }
    }

    // MARK: Saving / restoring originals

    private func captureOriginalsIfNeeded() {
        guard loadOriginals() == nil else { return }
        var originals = OriginalPrefs()
        // Values that are already in the suppressed state mean an older build disabled them;
        // in that case remember the system's default enabled values instead.
        for domain in trackpadDomains {
            for key in pinchKeys {
                let current = readDefault(domain, key)
                originals.ints[prefID(domain: domain, key: key, currentHost: false)] = (current == nil || current == 0) ? 2 : (current ?? 2)
            }
        }
        for key in hostPinchKeys {
            let current = readDefault("NSGlobalDomain", key, currentHost: true)
            originals.ints[prefID(domain: "NSGlobalDomain", key: key, currentHost: true)] = (current == nil || current == 0) ? 2 : (current ?? 2)
        }
        if let browse = readDefault("com.apple.spotlight", "trackpadAppBrowseEnabled"), browse != 0 {
            originals.spotlightPresent = true
            originals.spotlightValue = browse
        }
        originals.desktopEnabled = true
        saveOriginals(originals)
    }

    private func restoreOriginals() {
        guard let originals = loadOriginals() else { return }
        var trackpadChanged = false
        var spotlightChanged = false

        func restoreInt(domain: String, key: String, currentHost: Bool) {
            let current = readDefault(domain, key, currentHost: currentHost)
            if let value = originals.ints[prefID(domain: domain, key: key, currentHost: currentHost)] {
                if current != value {
                    writeDefault(domain, key, value, currentHost: currentHost)
                    trackpadChanged = true
                }
            } else if current != nil {
                run("/usr/bin/defaults", (currentHost ? ["-currentHost"] : []) + ["delete", domain, key])
                trackpadChanged = true
            }
        }
        for domain in trackpadDomains {
            for key in pinchKeys { restoreInt(domain: domain, key: key, currentHost: false) }
        }
        for key in hostPinchKeys { restoreInt(domain: "NSGlobalDomain", key: key, currentHost: true) }

        let currentBrowse = readDefault("com.apple.spotlight", "trackpadAppBrowseEnabled")
        if originals.spotlightPresent {
            if currentBrowse != originals.spotlightValue {
                writeBoolDefault("com.apple.spotlight", "trackpadAppBrowseEnabled", originals.spotlightValue != 0)
                spotlightChanged = true
            }
        } else if currentBrowse != nil {
            run("/usr/bin/defaults", ["delete", "com.apple.spotlight", "trackpadAppBrowseEnabled"])
            spotlightChanged = true
        }

        let desktopChanged = setDockShowDesktopGesture(originals.desktopEnabled)
        if trackpadChanged || spotlightChanged || desktopChanged {
            gestureDebugLog("restore system gestures: notifying + restarting Dock")
            notifyTrackpadChanged()
            run("/usr/bin/killall", ["Dock"])
        }
        if spotlightChanged {
            run("/usr/bin/killall", ["Siri AI"])
        }
        UserDefaults.standard.removeObject(forKey: originalPrefsKey)
    }

    private func loadOriginals() -> OriginalPrefs? {
        guard let data = UserDefaults.standard.data(forKey: originalPrefsKey) else { return nil }
        return try? JSONDecoder().decode(OriginalPrefs.self, from: data)
    }

    private func saveOriginals(_ prefs: OriginalPrefs) {
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: originalPrefsKey)
        }
    }

    private func prefID(domain: String, key: String, currentHost: Bool) -> String {
        "\(currentHost ? "host" : "std")|\(domain)|\(key)"
    }

    // MARK: Native Apps.app guard

    private func terminateNativeAppsIfRunning() {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: nativeAppBundleID) {
            terminate(app)
        }
    }

    private func installObserverIfNeeded() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                guard let self, self.active, app.bundleIdentifier == self.nativeAppBundleID else { return }
                self.terminate(app)
            }
        }
    }

    private func terminate(_ app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        if app.terminate() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if !app.isTerminated { app.forceTerminate() }
            }
        } else {
            app.forceTerminate()
        }
    }

    // MARK: Dock preferences (Show Desktop gesture)

    private func readDockShowDesktopGesture() -> Bool {
        guard let copy = dockCopyFunction() else { return true }
        let key = "showDesktopGestureEnabled"
        let keys = [key] as CFArray
        var out: Unmanaged<CFDictionary>? = nil
        _ = copy(Unmanaged.passUnretained(keys).toOpaque(), &out)
        let dict = out?.takeRetainedValue() as NSDictionary?
        return (dict?[key] as? NSNumber)?.boolValue ?? true
    }

    /// Returns true when the Dock preference was actually changed.
    private func setDockShowDesktopGesture(_ enabled: Bool) -> Bool {
        guard let set = dockSetFunction() else { return false }
        let current = readDockShowDesktopGesture()
        gestureDebugLog("dock showDesktopGestureEnabled=\(current) wanted=\(enabled)")
        guard current != enabled else { return false }
        let key = "showDesktopGestureEnabled"
        let wanted = [key: enabled] as CFDictionary
        let status = set(Unmanaged.passUnretained(wanted).toOpaque())
        gestureDebugLog("set dock showDesktopGestureEnabled=\(enabled) status=\(status)")
        return status == 0
    }

    private typealias DockCopyFn = @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<Unmanaged<CFDictionary>?>?) -> Int32
    private typealias DockSetFn = @convention(c) (UnsafeRawPointer?) -> Int32

    private func loadCoreDock() -> Bool {
        dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW) != nil
    }

    private func dockCopyFunction() -> DockCopyFn? {
        guard loadCoreDock(), let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockCopyPreferences") else { return nil }
        return unsafeBitCast(ptr, to: DockCopyFn.self)
    }

    private func dockSetFunction() -> DockSetFn? {
        guard loadCoreDock(), let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSetPreferences") else { return nil }
        return unsafeBitCast(ptr, to: DockSetFn.self)
    }

    // MARK: Process helpers

    private func readDefault(_ domain: String, _ key: String, currentHost: Bool = false) -> Int? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = (currentHost ? ["-currentHost"] : []) + ["read", domain, key]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func writeDefault(_ domain: String, _ key: String, _ value: Int, currentHost: Bool = false) {
        run("/usr/bin/defaults", (currentHost ? ["-currentHost"] : []) + ["write", domain, key, "-int", String(value)])
    }

    private func writeBoolDefault(_ domain: String, _ key: String, _ value: Bool) {
        run("/usr/bin/defaults", ["write", domain, key, "-bool", value ? "true" : "false"])
    }

    private func notifyTrackpadChanged() {
        let center = DistributedNotificationCenter.default()
        for name in [
            "com.apple.trackpad.fiveFingerPinchSwipeGesture",
            "com.apple.trackpad.fourFingerPinchSwipeGesture",
            "com.apple.AppleMultitouchTrackpadDomainDidChangeNotification",
            "com.apple.IOTrackpadPropertyDidChangeNotification",
        ] {
            center.postNotificationName(Notification.Name(name), object: nil, userInfo: nil, deliverImmediately: true)
        }
        // WindowManager / the gesture service caches the gesture configuration; restarting it
        // makes the changed switches take effect without logging out.
        run("/usr/bin/killall", ["WindowManager"])
    }

    private func run(_ path: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {}
    }
}
