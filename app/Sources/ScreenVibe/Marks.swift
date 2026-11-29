import AppKit

/// One thing drawn on the frozen screen. Coordinates are screen points, top-left origin.
/// A color the user can give a mark from the palette. The message names it, and the user's note says what it means.
struct Swatch: Equatable {
    let name: String
    let hex: String
    var color: NSColor { NSColor(hex: hex)! }

    static let all = [Swatch(name: "green", hex: "#18A050"), Swatch(name: "cyan", hex: "#00B4D8"),
                      Swatch(name: "red", hex: "#E0261B"), Swatch(name: "magenta", hex: "#D61F8C"),
                      Swatch(name: "yellow", hex: "#F5C400"), Swatch(name: "black", hex: "#000000"),
                      Swatch(name: "gray", hex: "#8E8E93"), Swatch(name: "white", hex: "#FFFFFF")]
}

/// A word on a popup or checkbox that a click edits, or a checkbox's square.
enum MarkPart: Equatable {
    case label, item(Int), check
}

struct Mark {
    enum Kind {
        case tool(ToolDef)
        case pasted(NSImage, source: CGRect)
        case filled(NSColor)              // Option-Delete: the selection covered with the color around it
    }

    var kind: Kind
    var rect: CGRect = .zero          // box, oval, text anchor, pasted piece; a strike's height is its words' height
    var start: CGPoint = .zero        // arrow start
    var end: CGPoint = .zero          // arrow end, or where a box+arrow points
    var points: [CGPoint] = []        // pen
    var text: String = ""
    var extra = ""                    // the user's own note on this mark, from its note button
    var label = ""                    // a popup's title, drawn left of it
    var checked = false               // a checkbox drawn checked
    var zoom: CGFloat = 2             // a magnifying circle's zoom
    var spot: CGPoint?                // the middle of the spot it enlarges; nil: right under it
    var icon: String?                 // a button's LEAP icon (LeapIcons)
    var targetSize: CGSize?           // where a box+arrow points, once sized on its own; else the source's size
    var paint: Swatch?                // a color picked from the palette, in place of the tool's

    var tool: ToolDef? {
        if case .tool(let t) = kind { return t }
        return nil
    }

    var color: NSColor {
        if let paint { return paint.color }
        switch kind {
        case .tool(let t): return t.color
        case .pasted: return NSColor(hex: "#7A4FE0")!
        case .filled: return NSColor(hex: "#7A4FE0")!
        }
    }

    /// The area the mark covers, for hit testing and for the message.
    var area: CGRect {
        guard let t = tool else { return rect }
        switch t.shape {
        case .arrow, .line: return CGRect(p1: start, p2: end)
        case .strike:
            // The struck words: as long as the line, as tall as the words it was drawn on.
            let h = rect.height > 0 ? rect.height : 18
            return CGRect(x: min(start.x, end.x), y: start.y - h / 2, width: abs(end.x - start.x), height: h)
        case .pen:
            guard let f = points.first else { return .zero }
            return points.reduce(CGRect(origin: f, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        case .text: return CGRect(origin: rect.origin, size: textSize)
        default: return rect
        }
    }

    var textSize: CGSize {
        let s = (text.isEmpty ? " " : text) as NSString
        let b = s.boundingRect(with: CGSize(width: 320, height: 1000), options: [.usesLineFragmentOrigin],
                               attributes: [.font: MarkDrawing.calloutFont])
        return CGSize(width: ceil(b.width) + 18, height: ceil(b.height) + 10)
    }

    /// The ghost box a box+arrow mark leaves where it points.
    var target: CGRect {
        let sz = targetSize ?? rect.size
        return CGRect(x: end.x - sz.width / 2, y: end.y - sz.height / 2, width: sz.width, height: sz.height)
    }

    var isBoxArrow: Bool { tool?.shape == .boxArrow }

    /// The Button tool's mark, which can carry a LEAP icon.
    var isButton: Bool { tool?.id == "button" }

    /// Tools that ask for words when drawn (Wording, Button, Note…); the others carry only a note.
    var isDraw: Bool { tool?.isDraw == true }

    var asksForWords: Bool { tool?.ask != nil || tool?.shape == .text }

    /// A popup's choices, one per line, empty ones included while they are being typed.
    var items: [String] { text.isEmpty ? [] : text.components(separatedBy: "\n") }

    func hit(_ p: CGPoint) -> Bool {
        if MarkDrawing.part(of: self, at: p) != nil { return true }
        if case .tool(let t) = kind, t.shape == .boxArrow, target.insetBy(dx: -4, dy: -4).contains(p) { return true }
        if case .tool(let t) = kind, t.shape == .loupe, MarkDrawing.onSpot(self, p) { return true }
        if case .tool(let t) = kind, t.shape == .strike,
           MarkDrawing.strikeCallout(self)?.box.insetBy(dx: -3, dy: -3).contains(p) == true { return true }
        if case .tool(let t) = kind, t.shape.isLine {
            // Near the line itself, not anywhere in the box around a slanted one.
            let dx = end.x - start.x, dy = end.y - start.y, len2 = dx * dx + dy * dy
            let k = len2 == 0 ? 0 : max(0, min(1, ((p.x - start.x) * dx + (p.y - start.y) * dy) / len2))
            return hypot(p.x - (start.x + k * dx), p.y - (start.y + k * dy)) < 8
        }
        return area.insetBy(dx: -6, dy: -6).contains(p)
    }

    /// The mark with its place on the picture multiplied by `z`, the rest as it is: drawn in those units, a zoomed-in
    /// mark stays on its spot while its lines, words and badges keep their size.
    func scaled(by z: CGFloat) -> Mark {
        guard z != 1 else { return self }
        func s(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * z, y: p.y * z) }
        var m = self
        m.rect = CGRect(x: rect.minX * z, y: rect.minY * z, width: rect.width * z, height: rect.height * z)
        m.start = s(start)
        m.end = s(end)
        m.points = points.map(s)
        m.spot = spot.map(s)
        m.targetSize = targetSize.map { CGSize(width: $0.width * z, height: $0.height * z) }
        return m
    }

    mutating func offset(by d: CGVector) {
        rect = rect.offsetBy(dx: d.dx, dy: d.dy)
        start = CGPoint(x: start.x + d.dx, y: start.y + d.dy)
        end = CGPoint(x: end.x + d.dx, y: end.y + d.dy)
        points = points.map { CGPoint(x: $0.x + d.dx, y: $0.y + d.dy) }
    }
}

extension CGRect {
    /// Top-left, top-right, bottom-left, bottom-right (flipped coordinates).
    var corners: [CGPoint] {
        [CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: minY), CGPoint(x: minX, y: maxY), CGPoint(x: maxX, y: maxY)]
    }

    init(p1: CGPoint, p2: CGPoint) {
        self.init(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p1.x - p2.x), height: abs(p1.y - p2.y))
    }
}

/// Draws marks into the current, flipped graphics context. Used on screen and for the sent picture.
enum MarkDrawing {
    static let calloutFont = NSFont.systemFont(ofSize: 14, weight: .medium)
    static let tagFont = NSFont.systemFont(ofSize: 12, weight: .bold)

    /// Draws every mark: the shapes first, then all the words, then the numbers, so later marks never cover words.
    /// `badges`: the round note buttons, on screen only.
    /// The picture's area while drawing, so callouts stay inside it.
    static var frame: CGRect?

    static func drawAll(_ marks: [Mark], selected: Int? = nil, hideWordsOf hidden: Int? = nil, badges: Bool = false,
                        within frame: CGRect? = nil) {
        self.frame = frame
        defer { self.frame = nil }
        for m in marks { draw(m, number: nil, selected: false, words: false) }
        for (i, m) in marks.enumerated() where i != hidden { words(m) }
        for (i, m) in marks.enumerated() {
            tag(i + 1, at: tagPoint(m), color: m.color)
            if badges { badge(at: badgePoint(m), filled: !m.extra.isEmpty) }
            if badges, m.isButton { LeapIcons.drawBadge(at: iconBadgePoint(m), icon: m.icon) }
            if selected == i { handles(m) }
        }
    }

    /// The note button sits on the mark's top-right corner (a strike's: its new words', off the words after it).
    static func badgePoint(_ m: Mark) -> CGPoint {
        if let c = strikeCallout(m) { return CGPoint(x: c.box.maxX, y: c.box.minY) }
        if m.tool?.shape == .strike { return CGPoint(x: m.area.maxX, y: m.area.minY - 6) }
        let a = m.area
        return CGPoint(x: a.maxX, y: a.minY)
    }

    /// A button's icon badge, on its top edge just right of the number.
    static func iconBadgePoint(_ m: Mark) -> CGPoint {
        let a = m.area
        return CGPoint(x: a.minX + 30, y: a.minY)
    }

    static func badge(at p: CGPoint, filled: Bool) {
        let r = CGRect(x: p.x - 11, y: p.y - 11, width: 22, height: 22)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowBlurRadius = 3
        sh.shadowOffset = NSSize(width: 0, height: -1)
        sh.shadowColor = NSColor.black.withAlphaComponent(0.4)
        sh.set()
        (filled ? NSColor(white: 0.1, alpha: 1) : NSColor.white).setFill()
        NSBezierPath(ovalIn: r).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(white: 0.33, alpha: 1).setStroke()
        let ring = NSBezierPath(ovalIn: r.insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        if !filled { ring.stroke() }
        // A small speech bubble.
        let b = NSBezierPath()
        b.move(to: CGPoint(x: p.x - 5, y: p.y - 4.5))
        b.line(to: CGPoint(x: p.x + 5, y: p.y - 4.5))
        b.line(to: CGPoint(x: p.x + 5, y: p.y + 2))
        b.line(to: CGPoint(x: p.x - 0.5, y: p.y + 2))
        b.line(to: CGPoint(x: p.x - 3.5, y: p.y + 5))
        b.line(to: CGPoint(x: p.x - 3.5, y: p.y + 2))
        b.line(to: CGPoint(x: p.x - 5, y: p.y + 2))
        b.close()
        b.lineWidth = 1.4
        b.lineJoinStyle = .round
        if filled {
            NSColor.white.setFill()
            b.fill()
        } else {
            NSColor(white: 0.2, alpha: 1).setStroke()
            b.stroke()
        }
    }

    static func words(_ m: Mark) {
        guard let t = m.tool else { return }
        switch t.shape {
        case .box, .oval: drawWords(m, tool: t)
        case .text: bubble(m.text, at: m.rect.origin, color: m.color)
        case .popup: popupWords(m)
        case .dots: menuWords(m, tool: t)
        case .checkbox: checkboxWords(m)
        case .strike: drawStrikeWords(m)
        default: break
        }
    }

    /// Strike's new words: a callout just above the struck words, its tail pointing down at them; under them when
    /// there is no room above. Nil while there are no new words (the words are only crossed out).
    static func strikeCallout(_ m: Mark) -> (box: CGRect, below: Bool)? {
        guard !m.text.isEmpty else { return nil }
        let a = m.area
        let b = (m.text as NSString).boundingRect(with: CGSize(width: 320, height: 1000), options: [.usesLineFragmentOrigin],
                                                  attributes: [.font: calloutFont])
        var box = CGRect(x: a.minX - 2, y: a.minY - 9 - (ceil(b.height) + 10), width: ceil(b.width) + 18, height: ceil(b.height) + 10)
        var below = false
        if let f = frame {
            if box.minY < f.minY + 4 { box.origin.y = a.maxY + 9; below = true }
            if box.maxX > f.maxX - 4 { box.origin.x = max(f.minX + 4, f.maxX - 4 - box.width) }
        }
        return (box, below)
    }

    private static func drawStrikeWords(_ m: Mark) {
        guard let c = strikeCallout(m) else { return }
        let box = c.box, below = c.below
        let a = m.area, color = m.color
        color.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        let tail = NSBezierPath(), x = min(max(box.minX + 8, a.minX + 4), box.maxX - 16)
        tail.move(to: CGPoint(x: x, y: below ? box.minY + 1 : box.maxY - 1))
        tail.line(to: CGPoint(x: x + 8, y: below ? box.minY + 1 : box.maxY - 1))
        tail.line(to: CGPoint(x: x + 1, y: below ? a.maxY + 1 : a.minY - 1))
        tail.close()
        tail.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: calloutFont, .foregroundColor: color.isLight ? NSColor.black : .white]
        (m.text as NSString).draw(with: CGRect(x: box.minX + 9, y: box.minY + 5, width: 320, height: box.height - 8),
                                  options: [.usesLineFragmentOrigin], attributes: attrs)
    }

    /// The ⋯ menu's circle: as wide as the drawn box's short side, in its middle.
    static func circle(in r: CGRect) -> CGRect {
        let d = min(r.width, r.height)
        return CGRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d)
    }

    static let labelFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    static let itemFont = NSFont.systemFont(ofSize: 13)
    static let itemHeight: CGFloat = 20

    /// The words of a popup or checkbox that a click edits in place, and a checkbox's square, with where each is.
    static func parts(_ m: Mark) -> [(part: MarkPart, rect: CGRect)] {
        guard let t = m.tool else { return [] }
        let r = m.rect
        switch t.shape {
        case .popup:
            let w = max(50, (labelText(m) as NSString).size(withAttributes: [.font: labelFont]).width + 6)
            var all: [(MarkPart, CGRect)] = [(.label, CGRect(x: r.minX - 8 - w, y: r.midY - 11, width: w, height: 22))]
            let card = popupCard(m)
            for i in m.items.indices {
                all.append((.item(i), CGRect(x: card.minX + 11, y: card.minY + 4 + CGFloat(i) * itemHeight, width: card.width - 17,
                                             height: itemHeight)))
            }
            if !m.items.isEmpty { all.append((.item(0), CGRect(x: r.minX + 6, y: r.minY, width: max(10, r.width - 32), height: r.height))) }
            return all
        case .checkbox:
            let sq = checkSquare(m)
            return [(.check, sq.insetBy(dx: -4, dy: -4)),
                    (.label, CGRect(x: sq.maxX + 6, y: r.minY, width: max(10, r.maxX - sq.maxX - 10), height: r.height))]
        default: return []
        }
    }

    static func part(of m: Mark, at p: CGPoint) -> MarkPart? { parts(m).first { $0.rect.contains(p) }?.part }

    /// A popup's title as drawn: “Color:”.
    static func labelText(_ m: Mark) -> String {
        let l = m.label.trimmingCharacters(in: .whitespaces)
        return l.isEmpty || l.hasSuffix(":") ? l : l + ":"
    }

    /// The open list under a popup.
    static func popupCard(_ m: Mark) -> CGRect {
        let a: [NSAttributedString.Key: Any] = [.font: itemFont]
        let w = max(m.rect.width, (m.items.map { ($0 as NSString).size(withAttributes: a).width }.max() ?? 0) + 26)
        return CGRect(x: m.rect.minX, y: m.rect.maxY + 5, width: ceil(w), height: CGFloat(max(1, m.items.count)) * itemHeight + 8)
    }

    static func checkSquare(_ m: Mark) -> CGRect {
        let d = min(16, max(10, m.rect.height - 10))
        return CGRect(x: m.rect.minX + 10, y: m.rect.midY - d / 2, width: d, height: d)
    }

    private static func checkboxWords(_ m: Mark) {
        let ink = m.color.isLight ? NSColor.black : m.color.blended(withFraction: 0.3, of: .black)!
        let sq = checkSquare(m), box = NSBezierPath(roundedRect: sq, xRadius: 4, yRadius: 4)
        (m.checked ? m.color : .white).setFill()
        box.fill()
        stroke(box, color: m.checked ? m.color : ink, width: 2, dashed: false)
        if m.checked {
            let v = NSBezierPath()
            v.move(to: CGPoint(x: sq.minX + sq.width * 0.24, y: sq.midY))
            v.line(to: CGPoint(x: sq.minX + sq.width * 0.43, y: sq.maxY - sq.height * 0.26))
            v.line(to: CGPoint(x: sq.maxX - sq.width * 0.22, y: sq.minY + sq.height * 0.26))
            v.lineCapStyle = .round
            v.lineJoinStyle = .round
            stroke(v, color: .white, width: 2, dashed: false)
        }
        let a: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: ink]
        let h = (m.text as NSString).size(withAttributes: a).height
        (m.text as NSString).draw(with: CGRect(x: sq.maxX + 8, y: m.rect.midY - h / 2, width: max(10, m.rect.maxX - sq.maxX - 14), height: h),
                                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
    }

    /// A popup is drawn open: its title to the left, its first choice in it, and every choice listed under it.
    private static func popupWords(_ m: Mark) {
        let ink = m.color.isLight ? NSColor.black : m.color.blended(withFraction: 0.3, of: .black)!
        let r = m.rect, items = m.items
        let la: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: ink]
        let title = labelText(m) as NSString, ts = title.size(withAttributes: la)
        title.draw(at: CGPoint(x: r.minX - 8 - ts.width, y: r.midY - ts.height / 2), withAttributes: la)
        if let first = items.first {
            let h = (first as NSString).size(withAttributes: la).height
            (first as NSString).draw(with: CGRect(x: r.minX + 10, y: r.midY - h / 2, width: max(10, r.width - 36), height: h),
                                     options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: la)
        }
        let card = popupCard(m)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowBlurRadius = 8
        sh.shadowOffset = NSSize(width: 0, height: -2)
        sh.shadowColor = NSColor.black.withAlphaComponent(0.25)
        sh.set()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: card, xRadius: 7, yRadius: 7).fill()
        NSGraphicsContext.restoreGraphicsState()
        let a: [NSAttributedString.Key: Any] = [.font: itemFont, .foregroundColor: NSColor.black]
        for (i, l) in items.enumerated() {
            (l as NSString).draw(at: CGPoint(x: card.minX + 13, y: card.minY + 4 + CGFloat(i) * itemHeight + 2), withAttributes: a)
        }
    }

    /// A ⋯ menu shows its dots; under it, a menu lists every line.
    private static func menuWords(_ m: Mark, tool t: ToolDef) {
        let lines = m.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let ink = m.color.isLight ? NSColor.black : m.color.blended(withFraction: 0.3, of: .black)!
        let r = t.shape == .dots ? circle(in: m.rect) : m.rect
        if t.shape == .popup, let first = lines.first {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: ink]
            let h = (first as NSString).size(withAttributes: a).height
            (first as NSString).draw(with: CGRect(x: r.minX + 10, y: r.midY - h / 2, width: max(10, r.width - 36), height: h),
                                     options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
        }
        guard !lines.isEmpty else { return }
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.black]
        let lineH: CGFloat = 20
        let w = max(t.shape == .popup ? r.width : 110, (lines.map { ($0 as NSString).size(withAttributes: a).width }.max() ?? 0) + 26)
        let card = CGRect(x: r.minX, y: r.maxY + 5, width: ceil(w), height: CGFloat(lines.count) * lineH + 8)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowBlurRadius = 8
        sh.shadowOffset = NSSize(width: 0, height: -2)
        sh.shadowColor = NSColor.black.withAlphaComponent(0.25)
        sh.set()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: card, xRadius: 7, yRadius: 7).fill()
        NSGraphicsContext.restoreGraphicsState()
        for (i, l) in lines.enumerated() {
            (l as NSString).draw(at: CGPoint(x: card.minX + 13, y: card.minY + 4 + CGFloat(i) * lineH + 2), withAttributes: a)
        }
    }

    static func draw(_ m: Mark, number: Int?, selected: Bool, words showWords: Bool = true) {
        let color = m.color
        switch m.kind {
        case .pasted(let img, _):
            img.draw(in: m.rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            stroke(NSBezierPath(rect: m.rect), color: color, width: 2, dashed: true)
        case .filled(let c):
            c.setFill()
            m.rect.fill()
            if selected { stroke(NSBezierPath(rect: m.rect), color: color, width: 1, dashed: true) }
        case .tool(let t):
            switch t.shape {
            case .box where t.id == "wording" && !m.text.isEmpty:
                break   // just the new words, drawn by words(m)
            case .box where t.placement == .inside && t.ask != nil:
                // The box is the button: slightly rounded, the words in it.
                let path = NSBezierPath(roundedRect: m.rect, xRadius: 7, yRadius: 7)
                fill(path, rect: m.rect, color: color, fill: t.fill)
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
            case .loupe:
                loupe(m, color: color, width: t.lineWidth)
            case .checkbox:
                let path = NSBezierPath(roundedRect: m.rect, xRadius: 7, yRadius: 7)
                fill(path, rect: m.rect, color: color, fill: t.fill)
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
            case .popup:
                let path = NSBezierPath(roundedRect: m.rect, xRadius: 7, yRadius: 7)
                fill(path, rect: m.rect, color: color, fill: t.fill)
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
                let c = CGPoint(x: m.rect.maxX - 16, y: m.rect.midY), v = NSBezierPath()
                v.move(to: CGPoint(x: c.x - 5, y: c.y - 2.5))
                v.line(to: CGPoint(x: c.x, y: c.y + 2.5))
                v.line(to: CGPoint(x: c.x + 5, y: c.y - 2.5))
                v.lineCapStyle = .round
                v.lineJoinStyle = .round
                stroke(v, color: color.blended(withFraction: 0.2, of: .black)!, width: 2, dashed: false)
            case .dots:
                let r = circle(in: m.rect), path = NSBezierPath(ovalIn: r)
                fill(path, rect: r, color: color, fill: t.fill)
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
                let dot = max(2.5, r.width * 0.09)
                color.blended(withFraction: 0.2, of: .black)!.setFill()
                for k in -1...1 {
                    let x = r.midX + CGFloat(k) * dot * 2.6
                    NSBezierPath(ovalIn: CGRect(x: x - dot / 2, y: r.midY - dot / 2, width: dot, height: dot)).fill()
                }
            case .box, .oval:
                let path = t.shape == .box ? NSBezierPath(rect: m.rect) : NSBezierPath(ovalIn: m.rect)
                fill(path, rect: m.rect, color: color, fill: t.fill)
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
            case .boxArrow:
                let path = NSBezierPath(rect: m.rect)
                fill(path, rect: m.rect, color: color, fill: t.fill)
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
                if m.end != .zero {
                    let ghost = NSBezierPath(rect: m.target)
                    color.withAlphaComponent(0.12).setFill()
                    ghost.fill()
                    stroke(ghost, color: color, width: t.lineWidth, dashed: true)
                    arrow(from: edgePoint(of: m.rect, toward: m.end), to: edgePoint(of: m.target, toward: m.rect.center),
                          color: color, width: t.lineWidth + 0.5)
                }
            case .arrow:
                arrow(from: m.start, to: m.end, color: color, width: t.lineWidth + 0.5)
            case .line, .strike:
                let path = NSBezierPath()
                path.move(to: m.start)
                path.line(to: t.shape == .strike ? CGPoint(x: m.end.x, y: m.start.y) : m.end)
                path.lineCapStyle = .round
                stroke(path, color: color, width: t.lineWidth, dashed: t.dashed)
            case .pen:
                guard m.points.count > 1 else { break }
                let path = NSBezierPath()
                path.move(to: m.points[0])
                for p in m.points.dropFirst() { path.line(to: p) }
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                stroke(path, color: color, width: t.lineWidth, dashed: false)
            case .text:
                break
            }
        }
        if showWords { words(m) }
        if let n = number { tag(n, at: tagPoint(m), color: color) }
        if selected { handles(m) }
    }

    private static func tagPoint(_ m: Mark) -> CGPoint {
        if m.tool?.shape == .strike {
            // On the new words' corner; with none, just above the struck words' top-left corner.
            if let c = strikeCallout(m) { return c.box.origin }
            return CGPoint(x: m.area.minX, y: m.area.minY - 6)
        }
        if let t = m.tool, t.shape.isLine { return m.start }
        let a = m.area
        return CGPoint(x: a.minX, y: a.minY)
    }

    private static func drawWords(_ m: Mark, tool t: ToolDef) {
        if m.isButton, let icon = m.icon {
            buttonWithIcon(m, icon: icon)
            return
        }
        guard !m.text.isEmpty else { return }
        if t.id == "wording" {
            plainText(m.text, in: m.rect, color: m.color)
        } else if t.placement == .inside {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium),
                                                        .foregroundColor: m.color.isLight ? NSColor.black : m.color.blended(withFraction: 0.3, of: .black)!]
            let s = m.text as NSString
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            var a = attrs
            a[.paragraphStyle] = para
            let wrap = max(20, m.rect.width - 34)
            let sz = s.boundingRect(with: CGSize(width: wrap, height: 10_000),
                                    options: [.usesLineFragmentOrigin], attributes: a).size
            let h = ceil(sz.height) + 12
            let b = CGRect(x: m.rect.midX - wrap / 2, y: m.rect.midY - h / 2, width: wrap, height: h)
            s.draw(with: CGRect(x: b.midX - wrap / 2, y: b.minY + 6, width: wrap, height: ceil(sz.height) + 2),
                   options: [.usesLineFragmentOrigin], attributes: a)
        } else {
            bubble("“\(m.text)”", at: CGPoint(x: m.rect.minX, y: m.rect.maxY + 6), color: m.color, above: m.rect.minY - 6)
        }
    }

    /// A button's icon left of its words, the two centered together on one line (the icon alone without words).
    private static func buttonWithIcon(_ m: Mark, icon: String) {
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14, weight: .medium),
                                                .foregroundColor: m.color.isLight ? NSColor.black : m.color.blended(withFraction: 0.3, of: .black)!]
        let words = m.text.replacingOccurrences(of: "\n", with: " ") as NSString
        let iconW = LeapIcons.image(icon)?.size.width ?? 24, gap: CGFloat = words.length == 0 ? 0 : 7
        let room = max(0, m.rect.width - 20 - iconW - gap)
        let tw = min(room, ceil(words.size(withAttributes: a).width))
        let x0 = m.rect.midX - (iconW + gap + tw) / 2
        LeapIcons.draw(icon, centeredAt: CGPoint(x: x0 + iconW / 2, y: m.rect.midY))
        guard words.length > 0 else { return }
        let h = ceil(words.size(withAttributes: a).height)
        words.draw(with: CGRect(x: x0 + iconW + gap, y: m.rect.midY - h / 2, width: tw, height: h),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
    }

    /// Wording's new words, as plain text in the box: as big as the box's height allows, with a light halo to read on anything.
    private static func plainText(_ text: String, in r: CGRect, color: NSColor) {
        var size = min(48, max(11, r.height * 0.62))
        var a: [NSAttributedString.Key: Any] = [:]
        var h: CGFloat = 0
        repeat {
            a = [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: color]
            h = ceil((text as NSString).boundingRect(with: CGSize(width: max(20, r.width), height: 10_000),
                                                     options: [.usesLineFragmentOrigin], attributes: a).height)
            size -= 1
        } while h > max(r.height, 16) && size > 11
        NSGraphicsContext.saveGraphicsState()
        let halo = NSShadow()
        halo.shadowBlurRadius = 3
        halo.shadowOffset = .zero
        halo.shadowColor = (color.isLight ? NSColor.black : .white).withAlphaComponent(0.9)
        halo.set()
        (text as NSString).draw(with: CGRect(x: r.minX, y: r.midY - h / 2, width: max(20, r.width), height: h + 2),
                                options: [.usesLineFragmentOrigin], attributes: a)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// `above`: where a callout's bottom goes when there is no room under the mark.
    static func bubble(_ text: String, at p: CGPoint, color: NSColor, above: CGFloat? = nil) {
        let attrs: [NSAttributedString.Key: Any] = [.font: calloutFont, .foregroundColor: color.isLight ? NSColor.black : .white]
        let s = (text.isEmpty ? " " : text) as NSString
        let b = s.boundingRect(with: CGSize(width: 320, height: 1000), options: [.usesLineFragmentOrigin], attributes: attrs)
        var box = CGRect(x: p.x, y: p.y, width: ceil(b.width) + 18, height: ceil(b.height) + 10)
        if let f = frame, above != nil {
            if box.maxX > f.maxX - 4 { box.origin.x = max(f.minX + 4, f.maxX - 4 - box.width) }
            if box.maxY > f.maxY - 4, let top = above { box.origin.y = max(f.minY + 4, top - box.height) }
        }
        color.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        // Drawn at the measured wrap width, so the lines break exactly as they were measured.
        s.draw(with: CGRect(x: box.minX + 9, y: box.minY + 5, width: 320, height: ceil(b.height) + 2),
               options: [.usesLineFragmentOrigin], attributes: attrs)
    }

    static func tag(_ n: Int, at p: CGPoint, color: NSColor) {
        let r = CGRect(x: p.x - 12, y: p.y - 12, width: 24, height: 24)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowBlurRadius = 3
        sh.shadowOffset = NSSize(width: 0, height: -1)
        sh.shadowColor = NSColor.black.withAlphaComponent(0.4)
        sh.set()
        color.setFill()
        NSBezierPath(ovalIn: r).fill()
        NSGraphicsContext.restoreGraphicsState()
        let attrs: [NSAttributedString.Key: Any] = [.font: tagFont, .foregroundColor: color.isLight ? NSColor.black : .white]
        let s = "\(n)" as NSString
        let sz = s.size(withAttributes: attrs)
        s.draw(at: CGPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2), withAttributes: attrs)
    }

    /// What is under the marks, for the magnifying circle: the picture, its pixels per point, and the screen point at its
    /// top-left. Set while marks are drawn.
    static var backdrop: (image: CGImage, scale: CGFloat, origin: CGPoint)?

    /// The magnifying circle: as wide as the drawn box's short side, in its middle.
    static func loupeCircle(_ m: Mark) -> CGRect { circle(in: m.rect) }

    /// The small circle on the spot it enlarges: the big one's size divided by the zoom.
    static func spotCircle(_ m: Mark) -> CGRect {
        let c = loupeCircle(m), r = c.width / 2 / max(1, m.zoom)
        let p = m.spot ?? CGPoint(x: c.midX, y: c.midY)
        return CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
    }

    /// On the small circle, outside the big one.
    static func onSpot(_ m: Mark, _ p: CGPoint) -> Bool {
        let s = spotCircle(m), c = loupeCircle(m)
        return hypot(p.x - s.midX, p.y - s.midY) < s.width / 2 + 5 && hypot(p.x - c.midX, p.y - c.midY) > c.width / 2
    }

    /// The dot on the circle's rim that changes the zoom.
    static func zoomHandle(_ m: Mark) -> CGPoint {
        let c = loupeCircle(m), r = c.width / 2
        return CGPoint(x: c.midX + r * 0.7071, y: c.midY + r * 0.7071)
    }

    private static func loupe(_ m: Mark, color: NSColor, width: Double) {
        let c = loupeCircle(m), s = spotCircle(m)
        let rc = c.width / 2, rs = s.width / 2
        let dx = c.midX - s.midX, dy = c.midY - s.midY, d = hypot(dx, dy)
        // The small circle and the two lines that join it to the big one, as in Preview.
        if d > rc - rs + 2 {
            let a = atan2(dy, dx), b = acos(max(-1, min(1, (rs - rc) / d)))
            let lines = NSBezierPath()
            for t in [a + b, a - b] {
                lines.move(to: CGPoint(x: s.midX + rs * cos(t), y: s.midY + rs * sin(t)))
                lines.line(to: CGPoint(x: c.midX + rc * cos(t), y: c.midY + rc * sin(t)))
            }
            stroke(lines, color: color, width: width, dashed: false)
            stroke(NSBezierPath(ovalIn: s), color: color, width: width, dashed: false)
        }
        let path = NSBezierPath(ovalIn: c)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowBlurRadius = 10
        sh.shadowOffset = NSSize(width: 0, height: -3)
        sh.shadowColor = NSColor.black.withAlphaComponent(0.35)
        sh.set()
        NSColor.white.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        if let b = backdrop {
            let src = CGRect(x: (s.minX - b.origin.x) * b.scale, y: (s.minY - b.origin.y) * b.scale,
                             width: s.width * b.scale, height: s.height * b.scale).integral
            if let piece = b.image.cropping(to: src) {
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSImage(cgImage: piece, size: src.size).draw(in: c, from: .zero, operation: .sourceOver, fraction: 1,
                                                             respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        stroke(path, color: color, width: width + 1, dashed: false)
    }

    static func handles(_ m: Mark) {
        if m.tool?.shape == .loupe {
            let z = zoomHandle(m), r = CGRect(x: z.x - 6, y: z.y - 6, width: 12, height: 12)
            NSColor(hex: "#28C840")!.setFill()
            NSBezierPath(ovalIn: r).fill()
            NSColor.white.setStroke()
            let p = NSBezierPath(ovalIn: r)
            p.lineWidth = 2
            p.stroke()
        }
        var pts: [CGPoint]
        if let t = m.tool, t.shape.isLine {
            pts = [m.start, m.end]
        } else {
            let a = m.area
            pts = [CGPoint(x: a.minX, y: a.minY), CGPoint(x: a.maxX, y: a.minY),
                   CGPoint(x: a.minX, y: a.maxY), CGPoint(x: a.maxX, y: a.maxY)]
            if m.isBoxArrow, m.end != .zero { pts += m.target.corners }
        }
        for p in pts {
            let r = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
            NSColor.white.setFill()
            r.fill()
            NSColor.darkGray.setStroke()
            NSBezierPath(rect: r).stroke()
        }
    }

    static func fill(_ path: NSBezierPath, rect: CGRect, color: NSColor, fill: ToolFill) {
        switch fill {
        case .none: break
        case .tint:
            color.withAlphaComponent(0.12).setFill()
            path.fill()
        case .stripes:
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            color.withAlphaComponent(0.08).setFill()
            path.fill()
            let stripes = NSBezierPath()
            stripes.lineWidth = 6
            var x = rect.minX - rect.height
            while x < rect.maxX {
                stripes.move(to: CGPoint(x: x, y: rect.maxY))
                stripes.line(to: CGPoint(x: x + rect.height, y: rect.minY))
                x += 14
            }
            color.withAlphaComponent(0.28).setStroke()
            stripes.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func stroke(_ path: NSBezierPath, color: NSColor, width: Double, dashed: Bool) {
        path.lineWidth = width
        if dashed { path.setLineDash([8, 5], count: 2, phase: 0) }
        color.setStroke()
        path.stroke()
    }

    static func arrow(from a: CGPoint, to b: CGPoint, color: NSColor, width: Double) {
        let len = hypot(b.x - a.x, b.y - a.y)
        guard len > 2 else { return }
        let ang = atan2(b.y - a.y, b.x - a.x)
        let head = max(12, width * 4)
        let base = CGPoint(x: b.x - cos(ang) * head * 0.8, y: b.y - sin(ang) * head * 0.8)
        let line = NSBezierPath()
        line.move(to: a)
        line.line(to: base)
        line.lineCapStyle = .round
        stroke(line, color: color, width: width, dashed: false)
        let tip = NSBezierPath()
        tip.move(to: b)
        tip.line(to: CGPoint(x: b.x - cos(ang - 0.45) * head, y: b.y - sin(ang - 0.45) * head))
        tip.line(to: CGPoint(x: b.x - cos(ang + 0.45) * head, y: b.y - sin(ang + 0.45) * head))
        tip.close()
        color.setFill()
        tip.fill()
    }

    /// Where a line from the box's center toward `p` leaves the box.
    static func edgePoint(of r: CGRect, toward p: CGPoint) -> CGPoint {
        let c = r.center
        let dx = p.x - c.x, dy = p.y - c.y
        guard dx != 0 || dy != 0 else { return c }
        let sx = dx == 0 ? CGFloat.infinity : (r.width / 2) / abs(dx)
        let sy = dy == 0 ? CGFloat.infinity : (r.height / 2) / abs(dy)
        let s = min(sx, sy, 1)
        return CGPoint(x: c.x + dx * s, y: c.y + dy * s)
    }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
