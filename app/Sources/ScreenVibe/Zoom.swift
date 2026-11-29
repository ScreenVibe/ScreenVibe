import AppKit

/// The markup window's content: the zooming view of the canvas, with the boxes that open from a mark (the question box,
/// the icon picker) on top at their normal size, wherever the zoom is.
final class OverlayRoot: NSView {
    override var isFlipped: Bool { true }
}

/// Zoom levels for ⌘+ and ⌘−, in percent of the picture's own size.
enum ZoomSteps {
    static let percents: [CGFloat] = [10, 25, 33, 50, 67, 100, 150, 200, 300, 400, 600, 800]

    /// The zoom one step in or out (`by` +1 or −1) from `now`. 1 is the whole screen; `own` is how big the picture's
    /// own size is at 1.
    static func next(from now: CGFloat, by: Int, own: CGFloat, most: CGFloat) -> CGFloat {
        let levels = [1] + percents.map { $0 / 100 / own }.filter { $0 > 1.001 && $0 < most - 0.001 } + [most]
        return by > 0 ? levels.first { $0 > now * 1.01 } ?? most : levels.last { $0 < now / 1.01 } ?? 1
    }
}

/// The zoom at the top of the screen, there only while zoomed in: − and + step the zoom, the percent goes back to the
/// whole screen.
final class ZoomPill: NSPanel {
    private let pill = PillView(frame: CGRect(x: 0, y: 0, width: 132, height: 30))
    var onStep: ((Int) -> Void)? { get { pill.onStep } set { pill.onStep = newValue } }
    var onWhole: (() -> Void)? { get { pill.onWhole } set { pill.onWhole = newValue } }

    init() {
        super.init(contentRect: pill.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = pill
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Shows the percent at the top middle of `screen`, just under the menu bar; `nil` hides it.
    func show(_ percent: Int?, on screen: NSScreen) {
        guard let percent else { orderOut(nil); return }
        if pill.percent != percent { pill.percent = percent }
        if !isVisible {
            let v = screen.visibleFrame
            setFrameOrigin(CGPoint(x: (screen.frame.midX - frame.width / 2).rounded(), y: v.maxY - frame.height - 10))
            orderFront(nil)
        }
    }

    /// For checking the look.
    func dump(to path: String) {
        guard let rep = pill.bitmapImageRepForCachingDisplay(in: pill.bounds) else { return }
        pill.cacheDisplay(in: pill.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

private final class PillView: NSView {
    var percent = 100 { didSet { needsDisplay = true } }
    var onStep: ((Int) -> Void)?
    var onWhole: (() -> Void)?
    private var pressed: Int?   // −1, 0 or +1: the part held down

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private let side: CGFloat = 38
    private func part(at x: CGFloat) -> Int { x < side ? -1 : x > bounds.width - side ? 1 : 0 }
    private func rect(of part: Int) -> CGRect {
        switch part {
        case -1: return CGRect(x: 0, y: 0, width: side, height: bounds.height)
        case 1: return CGRect(x: bounds.width - side, y: 0, width: side, height: bounds.height)
        default: return CGRect(x: side, y: 0, width: bounds.width - 2 * side, height: bounds.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: b, xRadius: b.height / 2, yRadius: b.height / 2)
        NSColor(hex: "#262629")!.setFill()
        shape.fill()
        if let p = pressed {
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            NSColor.white.withAlphaComponent(0.16).setFill()
            rect(of: p).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        shape.lineWidth = 1
        NSColor.white.withAlphaComponent(0.22).setStroke()
        shape.stroke()
        func put(_ s: String, in r: CGRect, size: CGFloat, weight: NSFont.Weight) {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.white]
            let sz = (s as NSString).size(withAttributes: a)
            (s as NSString).draw(at: CGPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2), withAttributes: a)
        }
        put("−", in: rect(of: -1), size: 17, weight: .regular)
        put("\(percent)%", in: rect(of: 0), size: 13.5, weight: .semibold)
        put("+", in: rect(of: 1), size: 17, weight: .regular)
    }

    override func mouseDown(with event: NSEvent) {
        pressed = part(at: convert(event.locationInWindow, from: nil).x)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let held = pressed
        pressed = nil
        needsDisplay = true
        guard let held, bounds.contains(p), part(at: p.x) == held else { return }
        if held == 0 { onWhole?() } else { onStep?(held) }
    }
}
