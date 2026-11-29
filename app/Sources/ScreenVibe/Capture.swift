import AppKit
import ScreenCaptureKit

/// A frozen screen: the picture plus what was on it, taken before the overlay appears.
struct Frozen {
    let screen: NSScreen
    let image: CGImage          // full pixels of the screen
    let scale: CGFloat          // pixels per point
    let windows: [WindowInfo]   // front to back, other apps only
    var context = FrontContext()
}

struct WindowInfo {
    let app: String
    let title: String
    let frame: CGRect           // screen points, top-left origin of the main display
}

enum CaptureError: Error { case noDisplay, denied }

enum Capture {
    static func screenUnderMouse() -> NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    static func freeze(context: FrontContext) async throws -> Frozen {
        let screen = await MainActor.run { screenUnderMouse() }
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.denied
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }
        let scale = screen.backingScaleFactor
        let config = SCStreamConfiguration()
        config.width = Int(screen.frame.width * scale)
        config.height = Int(screen.frame.height * scale)
        config.showsCursor = false
        config.captureResolution = .best
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return Frozen(screen: screen, image: image, scale: scale, windows: windowList(), context: context)
    }

    /// Layer-0 windows front to back: another app's (`pid`), or every app's but ScreenVibe's.
    static func windowList(pid: pid_t? = nil) -> [WindowInfo] {
        let me = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let owner = w[kCGWindowOwnerPID as String] as? Int32, owner != me, pid == nil || owner == pid,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            return WindowInfo(app: w[kCGWindowOwnerName as String] as? String ?? "",
                              title: w[kCGWindowName as String] as? String ?? "", frame: frame)
        }
    }

    /// A dark screen with one picture on it, in place of a frozen screen: a reopened markup, or the clipboard's
    /// picture. `crop` is where the picture goes, in top-down points; `draw` gets the same place in the bottom-up
    /// pixels of the context.
    static func backdrop(on screen: NSScreen, scale: CGFloat, crop: CGRect, smooth: Bool = true,
                         draw: (CGContext, CGRect) -> Void) -> CGImage? {
        let size = screen.frame.size
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor(white: 0.16, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = smooth ? .high : .none
        draw(ctx, CGRect(x: crop.minX * scale, y: CGFloat(h) - crop.maxY * scale,
                         width: crop.width * scale, height: crop.height * scale))
        return ctx.makeImage()
    }

    /// The clipboard's picture in place of the screen. It stands in the middle at its own size, or smaller when the
    /// screen has no room for that, and the box is set around it.
    static func stage(_ picture: ClipboardPicture.Found, on screen: NSScreen) -> (frozen: Frozen, crop: CGRect)? {
        let size = screen.frame.size, base = screen.backingScaleFactor
        // Room is left around it for the tools on the left and the buttons underneath.
        let room = CGSize(width: max(200, size.width - 280), height: max(200, size.height - 180))
        let own = picture.points
        let fit = min(1, room.width / own.width, room.height / own.height)
        var shown = CGSize(width: own.width * fit, height: own.height * fit)
        func wholePoints(_ s: CGSize) -> CGSize { CGSize(width: max(1, s.width.rounded()), height: max(1, s.height.rounded())) }
        // Pixels per point: a whole number, so "2×" in the message is exact, and at most 4 to keep the picture light.
        var scale = base
        if let px = picture.pixels {
            let needed = px.width / shown.width
            if needed.rounded() >= base, needed.rounded() <= 4, abs(needed - needed.rounded()) < 0.01 {
                // Its own pixels, one for one: a screenshot stays as sharp as it was.
                scale = needed.rounded()
                shown = CGSize(width: px.width / scale, height: px.height / scale)
            } else {
                scale = min(4, max(base, needed.rounded(.up)))
                shown = wholePoints(shown)
            }
        } else {
            // A PDF page made smaller to fit is drawn with more pixels, so its small print can still be read.
            scale = min(4, max(base, (base / fit).rounded(.up)))
            shown = wholePoints(shown)
        }
        let crop = CGRect(x: ((size.width - shown.width) / 2).rounded(.down), y: ((size.height - shown.height) / 2).rounded(.down),
                          width: shown.width, height: shown.height)
        // Doubling a small picture keeps its pixels square; any other resize is smoothed.
        let grown = picture.pixels.map { shown.width * scale / $0.width } ?? 0
        let smooth = grown < 1 || abs(grown - grown.rounded()) > 0.001
        guard let image = backdrop(on: screen, scale: scale, crop: crop, smooth: smooth, draw: picture.draw) else { return nil }
        return (Frozen(screen: screen, image: image, scale: scale, windows: [], context: picture.context), crop)
    }
}
