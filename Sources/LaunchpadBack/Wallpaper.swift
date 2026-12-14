import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// What the system is currently using as the desktop wallpaper on a screen.
struct WallpaperSpec: Equatable {
    enum Kind {
        case image
        case video
    }

    var url: URL
    var kind: Kind
    /// Time-of-day wallpapers keep several frames in one HEIC; this is the one the system shows now.
    var frame = 0

    /// Aerial ("dynamic video") wallpapers come back as a movie URL, everything else as an image.
    ///
    /// On macOS 26+ aerials are rendered by the system itself and `NSWorkspace.desktopImageURL`
    /// reports a stale default picture for them, so the real asset is looked up through the
    /// system's wallpaper store instead. While its video is still downloading, nil is returned and
    /// the background falls back to the live blurred desktop.
    static func resolve(for screen: NSScreen) -> WallpaperSpec? {
        if let desktop = storeDesktopChoice(for: screen),
           let content = desktop["Content"] as? [String: Any],
           let choices = content["Choices"] as? [[String: Any]],
           let choice = choices.first,
           (choice["Provider"] as? String) == "com.apple.wallpaper.choice.aerials" {
            guard let blob = choice["Configuration"] as? Data,
                  let config = try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil) as? [String: Any],
                  let asset = config["assetID"] as? String else { return nil }
            let video = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/com.apple.wallpaper/aerials/videos/\(asset).mov")
            guard FileManager.default.fileExists(atPath: video.path) else { return nil }
            return WallpaperSpec(url: video, kind: .video)
        }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .movie) == true { return WallpaperSpec(url: url, kind: .video) }
        if type?.conforms(to: .image) == true {
            return WallpaperSpec(url: url, kind: .image, frame: WallpaperImage.currentFrame(of: url))
        }
        return nil
    }

    /// The desktop choice the wallpaper store holds for this display (per-display first, then the
    /// all-displays fallback); nil when the store cannot be read or has no desktop choice.
    private static func storeDesktopChoice(for screen: NSScreen) -> [String: Any]? {
        let store = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        guard let data = try? Data(contentsOf: store),
              let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return nil }
        if let uuid = displayUUID(for: screen),
           let displays = root["Displays"] as? [String: Any],
           let entry = displays[uuid] as? [String: Any],
           let desktop = entry["Desktop"] as? [String: Any] {
            return desktop
        }
        return (root["AllSpacesAndDisplays"] as? [String: Any])?["Desktop"] as? [String: Any]
    }

    private static func displayUUID(for screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return (CFUUIDCreateString(nil, uuid) as String).uppercased()
    }
}

/// Full-screen background: the system wallpaper of this screen, frosted the way Launchpad frosts the
/// desktop, with none of the desktop's windows or icons in it. Image, dynamic and video wallpapers all
/// follow what the system is showing; videos keep playing and loop. When the wallpaper cannot be read,
/// or the user turns the setting off, it falls back to the live blurred desktop behind the window.
struct WallpaperSurface: NSViewRepresentable {
    var useWallpaper: Bool
    var spec: WallpaperSpec?
    /// Launcher on screen: the wallpaper video only plays while it can be seen.
    var active: Bool

    func makeNSView(context: Context) -> WallpaperSurfaceView { WallpaperSurfaceView() }

    func updateNSView(_ view: WallpaperSurfaceView, context: Context) {
        view.apply(useWallpaper: useWallpaper, spec: spec, active: active)
    }
}

final class WallpaperSurfaceView: NSView {
    private let paperHost = NSView()
    private let paperLayer = CALayer()
    private let playerLayer = AVPlayerLayer()
    /// Frosts just the wallpaper below it, using our own window's content (behindWindow would let
    /// the desktop's windows leak in).
    private let frosted = NSVisualEffectView()
    /// The fallback: whatever is behind the window — windows included — blurred live.
    private let liveDesktop = NSVisualEffectView()

    private var useWallpaper = true
    private var spec: WallpaperSpec?
    private var active = false
    private var image: CGImage?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var videoReady = false
    private var paperVisible = false
    private var playbackStarted = false
    private var loadTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        paperHost.wantsLayer = true
        paperHost.layer?.masksToBounds = true
        paperLayer.contentsGravity = .resizeAspectFill
        paperLayer.masksToBounds = true
        playerLayer.videoGravity = .resizeAspectFill
        paperHost.layer?.addSublayer(paperLayer)
        paperHost.layer?.addSublayer(playerLayer)
        playerLayer.isHidden = true

        for (view, mode) in [(frosted, NSVisualEffectView.BlendingMode.withinWindow),
                             (liveDesktop, NSVisualEffectView.BlendingMode.behindWindow)] {
            view.material = .fullScreenUI
            view.blendingMode = mode
            view.state = .active
            view.appearance = NSAppearance(named: .darkAqua)
        }

        addSubview(paperHost)
        addSubview(frosted)
        addSubview(liveDesktop)
        paperHost.isHidden = true
        frosted.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        paperHost.frame = bounds
        frosted.frame = bounds
        liveDesktop.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paperLayer.frame = paperHost.bounds
        playerLayer.frame = paperHost.bounds
        CATransaction.commit()
        if let scale = window?.backingScaleFactor { paperLayer.contentsScale = scale }
    }

    func apply(useWallpaper: Bool, spec: WallpaperSpec?, active: Bool) {
        self.active = active
        if useWallpaper != self.useWallpaper || spec != self.spec {
            self.useWallpaper = useWallpaper
            self.spec = spec
            reload()
        }
        updatePlayback()
    }

    private func reload() {
        loadTask?.cancel()
        loadTask = nil
        image = nil
        videoReady = false
        paperLayer.contents = nil
        player?.pause()
        playerLayer.player = nil
        playerLayer.isHidden = true
        player = nil
        looper = nil
        playbackStarted = false
        sync(animated: true)

        guard useWallpaper, let spec else { return }
        switch spec.kind {
        case .image:
            loadTask = Task { [weak self] in
                let image = await WallpaperImage.load(spec.url, frame: spec.frame)
                guard !Task.isCancelled, let self, self.spec == spec else { return }
                self.image = image
                self.paperLayer.contents = image
                self.sync(animated: true)
            }
        case .video:
            loadTask = Task { [weak self] in
                let asset = AVURLAsset(url: spec.url)
                let playable = (try? await asset.load(.isPlayable)) ?? false
                guard playable, !Task.isCancelled, let self, self.spec == spec else { return }
                let item = AVPlayerItem(asset: asset)
                let player = AVQueuePlayer()
                player.isMuted = true
                player.preventsDisplaySleepDuringVideoPlayback = false
                self.looper = AVPlayerLooper(player: player, templateItem: item)
                self.player = player
                self.videoReady = true
                self.playerLayer.player = player
                self.playerLayer.isHidden = false
                self.sync(animated: true)
                self.updatePlayback()
            }
        }
    }

    private var contentReady: Bool {
        guard useWallpaper, let spec else { return false }
        switch spec.kind {
        case .image: return image != nil
        case .video: return videoReady
        }
    }

    private func sync(animated: Bool) {
        let ready = contentReady
        guard ready != paperVisible else { return }
        paperVisible = ready
        if ready {
            paperHost.isHidden = false
            frosted.isHidden = false
            if !liveDesktop.isHidden {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = animated ? 0.25 : 0
                    ctx.allowsImplicitAnimation = true
                    liveDesktop.animator().alphaValue = 0
                } completionHandler: { [weak self] in
                    guard let self, self.paperVisible else { return }
                    self.liveDesktop.isHidden = true
                }
            }
        } else {
            paperHost.isHidden = true
            frosted.isHidden = true
            liveDesktop.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = animated ? 0.25 : 0
                ctx.allowsImplicitAnimation = true
                liveDesktop.animator().alphaValue = 1
            }
        }
        updatePlayback()
    }

    private func updatePlayback() {
        let shouldPlay = paperVisible && active
        guard shouldPlay != playbackStarted else { return }
        playbackStarted = shouldPlay
        if shouldPlay {
            // Every entry starts the wallpaper video over from its first frame.
            player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            player?.play()
        } else {
            player?.pause()
        }
    }
}

private enum WallpaperImage {
    private final class Box {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 160 * 1024 * 1024
        return cache
    }()

    /// The frame the system is showing right now. Time-of-day wallpapers carry their frames in one
    /// HEIC plus an `apple_desktop:solar` tag telling which sun position (altitude in degrees, `a`)
    /// each frame (`i`) belongs to; the system picks the frame whose altitude is closest to the real
    /// sun right now, so a night sky stays night instead of showing the noon frame.
    static func currentFrame(of url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return 0 }
        guard CGImageSourceGetCount(source) > 1, let stops = solarStops(source) else { return 0 }
        let altitude = solarAltitude(Date())
        let nearest = stops.min { abs($0.altitude - altitude) < abs($1.altitude - altitude) }
        return min(max(nearest?.frame ?? 0, 0), CGImageSourceGetCount(source) - 1)
    }

    static func load(_ url: URL, frame: Int) async -> CGImage? {
        let key = cacheKey(for: url, frame: frame)
        if let hit = cache.object(forKey: key) { return hit.image }
        let image: CGImage? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: thumbnail(of: url, frame: frame))
            }
        }
        if let image {
            cache.setObject(Box(image), forKey: key, cost: image.height * image.bytesPerRow)
        }
        return image
    }

    private static func cacheKey(for url: URL, frame: Int) -> NSString {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let date = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(date)|\(frame)" as NSString
    }

    /// Decoded once, well off the main thread. The wallpaper sits under a heavy frost, so a screen-sized
    /// thumbnail of even an 87-megapixel HEIC is plenty and keeps memory small.
    private static func thumbnail(of url: URL, frame: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = min(max(frame, 0), CGImageSourceGetCount(source) - 1)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2880,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    // MARK: Time-of-day frames

    private static func solarStops(_ source: CGImageSource) -> [(altitude: Double, frame: Int)]? {
        for index in 0..<min(CGImageSourceGetCount(source), 8) {
            guard let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil) else { continue }
            var payload: String?
            CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, nil) { path, tag in
                if (path as String).lowercased().contains("solar"),
                   let value = CGImageMetadataTagCopyValue(tag) as? String {
                    payload = value
                    return false
                }
                return true
            }
            guard let payload,
                  let data = Data(base64Encoded: payload),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let dict = plist as? [String: Any],
                  let entries = dict["si"] as? [[String: Any]] else { continue }
            let stops: [(Double, Int)] = entries.compactMap { entry in
                guard let altitude = (entry["a"] as? NSNumber)?.doubleValue,
                      let frame = (entry["i"] as? NSNumber)?.intValue else { return nil }
                return (altitude, frame)
            }
            if !stops.isEmpty { return stops }
        }
        return nil
    }

    private static func solarAltitude(_ date: Date) -> Double {
        let place = approximateLocation()
        let rad = Double.pi / 180
        let jd = date.timeIntervalSince1970 / 86400 + 2440587.5
        let d = jd - 2451545.0
        let meanLon = (280.460 + 0.9856474 * d).truncatingRemainder(dividingBy: 360)
        let meanAnomaly = (357.528 + 0.9856003 * d).truncatingRemainder(dividingBy: 360) * rad
        let eclipticLon = (meanLon + 1.915 * sin(meanAnomaly) + 0.020 * sin(2 * meanAnomaly)) * rad
        let obliquity = (23.439 - 0.0000004 * d) * rad
        let rightAscension = atan2(cos(obliquity) * sin(eclipticLon), cos(eclipticLon)) / rad
        let declination = asin(sin(obliquity) * sin(eclipticLon)) / rad
        let hourAngle = (280.46061837 + 360.98564736629 * d + place.longitude - rightAscension) * rad
        let lat = place.latitude * rad
        let dec = declination * rad
        return asin(sin(lat) * sin(dec) + cos(lat) * cos(dec) * cos(hourAngle)) / rad
    }

    /// The user's location is not asked for; the time zone's reference city (from zone.tab) is
    /// accurate enough to pick a frame — the point is only day vs. night vs. twilight.
    private static func approximateLocation() -> (latitude: Double, longitude: Double) {
        if let coords = zoneTab[TimeZone.current.identifier] { return coords }
        let zone = TimeZone.current
        let standardOffset = (Double(zone.secondsFromGMT()) - zone.daylightSavingTimeOffset()) / 3600
        return (30, standardOffset * 15)
    }

    private static let zoneTab: [String: (latitude: Double, longitude: Double)] = {
        var map: [String: (Double, Double)] = [:]
        guard let text = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else { return map }
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let parts = line.split(separator: "\t")
            guard parts.count >= 3, let coords = parseZoneCoords(parts[1]) else { continue }
            map[String(parts[2])] = coords
        }
        return map
    }()

    /// zone.tab coordinates look like ±DDMM[SS]±DDDMM[SS], e.g. +3114+12128.
    private static func parseZoneCoords(_ text: Substring) -> (latitude: Double, longitude: Double)? {
        let chars = Array(text)
        guard let split = chars.indices.dropFirst().first(where: { chars[$0] == "+" || chars[$0] == "-" }) else { return nil }
        func coord(_ slice: ArraySlice<Character>, degreeDigits: Int) -> Double? {
            guard let sign = slice.first, sign == "+" || sign == "-" else { return nil }
            let digits = Array(slice.dropFirst())
            guard digits.count >= degreeDigits else { return nil }
            let degrees = Double(String(digits[0..<degreeDigits])) ?? 0
            let minutes = digits.count >= degreeDigits + 2 ? Double(String(digits[degreeDigits..<degreeDigits + 2])) ?? 0 : 0
            let seconds = digits.count > degreeDigits + 2 ? Double(String(digits[(degreeDigits + 2)...])) ?? 0 : 0
            let value = degrees + minutes / 60 + seconds / 3600
            return sign == "-" ? -value : value
        }
        guard let latitude = coord(chars[0..<split], degreeDigits: 2),
              let longitude = coord(chars[split...], degreeDigits: 3) else { return nil }
        return (latitude, longitude)
    }
}
