import AppKit
import Vision

/// Reads the text on a frozen screen away from the main thread. The first read after a quiet spell loads macOS's
/// text model, which can take many seconds; done on the main thread while the markup covers the screen, it stopped
/// the whole Mac before the Send window came up. So the whole screen is read as soon as it freezes, while the user
/// marks it up, and later reads queue behind that one and find the model loaded.
final class TextReader {
    private let frozen: Frozen
    private let queue = DispatchQueue(label: "screenvibe.text", qos: .userInitiated)
    private var whole: [Seen]?   // only touched on `queue`

    init(frozen: Frozen) {
        self.frozen = frozen
        let all = Self.wholeScreen(frozen)
        queue.async { [self] in whole = Output.read(frozen: frozen, crop: all) }
    }

    /// The text in `crop`, handed back on the main thread.
    func read(_ crop: CGRect, then done: @escaping ([Seen]) -> Void) {
        let frozen = frozen, all = Self.wholeScreen(frozen)
        queue.async { [self] in
            let seen = crop == all ? whole ?? Output.read(frozen: frozen, crop: crop) : Output.read(frozen: frozen, crop: crop)
            DispatchQueue.main.async { done(seen) }
        }
    }

    private static func wholeScreen(_ f: Frozen) -> CGRect {
        CGRect(x: 0, y: 0, width: CGFloat(f.image.width) / f.scale, height: CGFloat(f.image.height) / f.scale)
    }
}

/// A finished markup on disk: the two pictures and the words Claude reads.
struct MarkupOutput {
    let folder: URL
    let marked: NSImage
    let prompt: String
}

enum Output {
    /// ~/.screenvibe. Test runs name another folder with `SCREENVIBE_HOME`, so they never see his chats or leave files there.
    static var root: URL {
        if let t = ProcessInfo.processInfo.environment["SCREENVIBE_HOME"] { return URL(fileURLWithPath: t) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".screenvibe")
    }

    /// A test run (`--demo`, `--clip-demo`, …): it never writes his clipboard.
    static let isTestRun = CommandLine.arguments.contains { $0 == "--demo" || $0.hasSuffix("-demo") }

    static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")   // the same digits on every calendar
        f.dateFormat = "yyyy-MM-dd_HHmmss.SSS"           // two sends in one second stay apart
        return f.string(from: Date())
    }

    static func cleanPicture(frozen: Frozen, crop: CGRect) -> CGImage? {
        let s = frozen.scale
        return frozen.image.cropping(to: CGRect(x: crop.minX * s, y: crop.minY * s, width: crop.width * s,
                                                height: crop.height * s).integral)
    }

    /// The text on the picture, read once.
    static func read(frozen: Frozen, crop: CGRect) -> [Seen] {
        guard let clean = cleanPicture(frozen: frozen, crop: crop) else { return [] }
        return read(clean, crop: crop, scale: frozen.scale)
    }

    /// The marked picture alone, for the Send window, with `hidden` covered.
    static func preview(frozen: Frozen, crop: CGRect, marks: [Mark], hidden: [CGRect] = []) -> NSImage? {
        guard let raw = cleanPicture(frozen: frozen, crop: crop) else { return nil }
        let clean = Private.cover(raw, spots: hidden, crop: crop, scale: frozen.scale)
        guard let marked = render(clean: clean, crop: crop, scale: frozen.scale, marks: marks) else { return nil }
        return NSImage(cgImage: marked, size: crop.size)
    }

    /// `briefed`: this chat has already been pointed at the guide.
    /// `spots`: nil when Blur private info is off; otherwise the spots to cover (the user may have shown some again),
    /// and the window title, address and document are cleaned too.
    static func make(frozen: Frozen, crop: CGRect, marks: [Mark], note: String = "", briefed: Bool = false,
                     seen: [Seen]? = nil, spots: [Spot]? = nil) -> MarkupOutput? {
        let s = frozen.scale
        let hidden = (spots ?? []).filter(\.isOn)
        guard let raw = cleanPicture(frozen: frozen, crop: crop) else { return nil }
        let clean = Private.cover(raw, spots: hidden.map(\.rect), crop: crop, scale: s)
        guard let marked = render(clean: clean, crop: crop, scale: s, marks: marks) else { return nil }

        let folder = root.appendingPathComponent("markups").appendingPathComponent(stamp())
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let markedURL = folder.appendingPathComponent("marked.png")
        let cleanURL = folder.appendingPathComponent("clean.png")
        try? png(marked)?.write(to: markedURL)
        try? png(clean)?.write(to: cleanURL)

        let words = recognize(seen ?? read(raw, crop: crop, scale: s), marks: marks, hidden: hidden.map(\.rect))
        let prompt = describe(frozen: frozen, crop: crop, marks: marks, words: words, markedURL: markedURL, cleanURL: cleanURL,
                              note: note, briefed: briefed, hidden: spots.map { _ in hidden.map(\.why) })
        try? prompt.write(to: folder.appendingPathComponent("prompt.txt"), atomically: true, encoding: .utf8)
        return MarkupOutput(folder: folder, marked: NSImage(cgImage: marked, size: crop.size), prompt: prompt)
    }

    // MARK: pictures

    static func render(clean: CGImage, crop: CGRect, scale: CGFloat, marks: [Mark]) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: clean.width, height: clean.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(clean, in: CGRect(x: 0, y: 0, width: clean.width, height: clean.height))
        ctx.translateBy(x: 0, y: CGFloat(clean.height))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -crop.minX, y: -crop.minY)
        MarkDrawing.backdrop = (clean, scale, crop.origin)
        defer { MarkDrawing.backdrop = nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        MarkDrawing.drawAll(marks, within: crop)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    static func png(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    // MARK: words under each mark

    /// Reads the whole clean picture once: each line of text and where it sits, in screen points.
    static func read(_ clean: CGImage, crop: CGRect, scale: CGFloat) -> [Seen] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true   // not only English
        try? VNImageRequestHandler(cgImage: clean).perform([req])
        let w = CGFloat(clean.width) / scale, h = CGFloat(clean.height) / scale
        func onScreen(_ b: CGRect) -> CGRect {
            CGRect(x: crop.minX + b.minX * w, y: crop.minY + (1 - b.maxY) * h, width: b.width * w, height: b.height * h)
        }
        return (req.results ?? []).compactMap { r in
            guard let c = r.topCandidates(1).first else { return nil }
            let whole = onScreen(r.boundingBox)
            return Seen(text: c.string, rect: whole, part: { range in
                (try? c.boundingBox(for: range)).map { onScreen($0.boundingBox) } ?? whole
            }, confidence: c.confidence)
        }
    }

    /// Gives each mark the words whose middle sits inside it. A line under a covered spot has its private part hidden.
    static func recognize(_ seen: [Seen], marks: [Mark], hidden: [CGRect] = []) -> [String] {
        let found: [(String, CGPoint)] = seen.map { s in
            var t = s.text
            if hidden.contains(where: { $0.intersects(s.rect) }) {
                let cleaned = Private.scrub(t)
                t = cleaned == t ? "[hidden]" : cleaned
            }
            return (t, CGPoint(x: s.rect.midX, y: s.rect.midY))
        }
        return marks.map { m in
            guard m.tool != nil, m.tool?.shape != .text else { return "" }
            if m.tool?.shape == .strike { return struck(seen, by: m, hidden: hidden) }
            let a = m.area.insetBy(dx: -2, dy: -2)
            // A big box holds a whole screen of words; the first few are enough to find it.
            let inside = found.filter { a.contains($0.1) }.map { $0.0 }
            let joined = inside.prefix(5).joined(separator: " / ")
            return joined.count > 100 ? String(joined.prefix(100)) + "…" : joined + (inside.count > 5 ? " / …" : "")
        }
    }

    /// The words a strike's line goes through: in each line of text it crosses, the words whose middle is on it.
    static func struck(_ seen: [Seen], by m: Mark, hidden: [CGRect]) -> String {
        let a = m.area, y = a.midY
        var out: [String] = []
        for s in seen where s.rect.minY - 2 <= y && y <= s.rect.maxY + 2 && s.rect.maxX > a.minX && s.rect.minX < a.maxX {
            let t = s.text
            var words: [String] = []
            var i = t.startIndex
            while let start = t[i...].firstIndex(where: { !$0.isWhitespace }) {
                let end = t[start...].firstIndex(where: \.isWhitespace) ?? t.endIndex
                let b = s.part(start..<end)
                if b.midX >= a.minX && b.midX <= a.maxX { words.append(String(t[start..<end])) }
                i = end
            }
            var w = words.joined(separator: " ")
            if !w.isEmpty, hidden.contains(where: { $0.intersects(s.rect) }) {
                let cleaned = Private.scrub(w)
                w = cleaned == w ? "[hidden]" : cleaned
            }
            if !w.isEmpty { out.append(w) }
        }
        return out.joined(separator: " / ")
    }

    // MARK: the message

    static func name(of m: Mark) -> String {
        if case .filled = m.kind { return "Erased" }
        return m.tool?.name ?? "Pasted piece"
    }

    static func describe(frozen: Frozen, crop: CGRect, marks: [Mark], words: [String], markedURL: URL, cleanURL: URL,
                         note: String, briefed: Bool, hidden: [Spot.Why]? = nil) -> String {
        func n(_ v: CGFloat) -> Int { Int(v.rounded()) }
        func pt(_ p: CGPoint) -> String { "\(n(p.x - crop.minX)),\(n(p.y - crop.minY))" }
        func box(_ r: CGRect) -> String { "\(pt(r.origin)) \(n(r.width))×\(n(r.height))" }
        var lines: [String] = []
        lines.append(briefed
            ? "ScreenVibe markup (guide: \(Guide.url.path))."
            : "ScreenVibe markup. Read the guide once first: \(Guide.url.path).")
        var c = frozen.context
        if hidden != nil {
            c.window = Private.scrub(c.window)
            c.url = c.url.map(Private.scrubURL)
            c.document = c.document.map(Private.scrub)
        }
        // Where it was: the app, its window, the page or file, on one line; each part only when known and new.
        var place = [c.app, c.window == c.app ? "" : c.window, c.url ?? "", c.document ?? ""].filter { !$0.isEmpty }
        if let w = window(under: crop, frozen: frozen), w.app != c.app {
            let title = hidden == nil ? w.title : Private.scrub(w.title)
            place.append("under the picture: \(title.isEmpty ? w.app : "\(w.app) — \(title)")")
        }
        if !place.isEmpty { lines.append("In: " + place.joined(separator: " — ")) }
        lines.append("Pictures (\(Int(frozen.scale.rounded()))×): \(markedURL.path), and \(cleanURL.lastPathComponent) beside it.")
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { lines.append("Note: \(note)") }
        lines.append("")
        if marks.isEmpty { lines.append("No marks: the picture\(note.isEmpty ? "" : " and the note") is the whole message.") }
        for (i, m) in marks.enumerated() {
            // The tool's name says what it means (the guide has each one); only the user's own words follow it.
            let said = m.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                .joined(separator: " / ")
            var what = name(of: m)
            if m.tool?.shape == .popup, !m.label.isEmpty { what += " “\(m.label)”" }
            if m.tool?.shape == .checkbox { what += m.checked ? ", on" : ", off" }
            if m.isButton, let icon = m.icon {
                what += " with the LEAP \(LeapIcons.name(icon)) icon (\(LeapIcons.url(icon)?.path ?? icon + ".png"))"
            }
            var line = "\(i + 1). \(what)\(m.paint.map { ", \($0.name)" } ?? "")"
            let struck = m.tool?.shape == .strike ? (i < words.count ? words[i] : "") : nil
            if let old = struck {
                // Strike says the change itself: which words go, and what takes their place.
                line += ": " + (said.isEmpty ? (old.isEmpty ? "delete the crossed-out words." : "delete “\(old)”.")
                    : old.isEmpty ? "replace the crossed-out words with “\(said)”." : "replace “\(old)” with “\(said)”.")
            } else {
                line += said.isEmpty ? "." : ": “\(said)”."
            }
            switch m.kind {
            case .pasted(_, let source):
                line += " Area \(box(m.rect))."
                if !source.isNull { line += " Copied from \(box(source))\(crop.contains(source) ? "" : ", outside the picture")." }
            case .filled(let c):
                line += " Area \(box(m.rect)), covered with the color around it (\(c.hexString))."
            case .tool(let t):
                switch t.shape {
                case .arrow: line += " Arrow \(pt(m.start)) → \(pt(m.end))."
                case .line: line += " Line \(pt(m.start)) to \(pt(m.end))."
                case .strike:
                    let a = m.area
                    line += " Line \(pt(CGPoint(x: a.minX, y: a.midY))) to \(pt(CGPoint(x: a.maxX, y: a.midY)))."
                case .boxArrow: line += " Area \(box(m.rect)) → \(box(m.target))."
                case .text: line += " At \(pt(m.rect.origin))."
                case .loupe:
                    line += " The spot \(box(MarkDrawing.spotCircle(m))), shown \(String(format: "%.1f", Double(m.zoom)))×"
                        + " in the circle at \(box(MarkDrawing.loupeCircle(m)))."
                default: line += " Area \(box(m.area))."
                }
            }
            if struck == nil, i < words.count, !words[i].isEmpty { line += " Words there: “\(words[i])”." }
            let extra = m.extra.trimmingCharacters(in: .whitespacesAndNewlines)
            if !extra.isEmpty { line += " Note: \(extra)\(extra.hasSuffix(".") || extra.hasSuffix("?") || extra.hasSuffix("!") ? "" : ".")" }
            lines.append(line)
        }
        var whys = hidden ?? []
        let context = [frozen.context.window, frozen.context.url ?? "", frozen.context.document ?? ""].joined()
        if hidden != nil, [c.window, c.url ?? "", c.document ?? ""].joined() != context { whys.append(.key) }
        if let said = Private.summary(whys) { lines += ["", said] }
        return lines.joined(separator: "\n")
    }

    static func window(under crop: CGRect, frozen: Frozen) -> WindowInfo? {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frozen.screen.frame.height
        let f = frozen.screen.frame
        let center = CGPoint(x: f.minX + crop.midX, y: primaryHeight - f.maxY + crop.midY)
        return frozen.windows.first { $0.frame.contains(center) }
    }

    // MARK: copy

    /// The message alone on the clipboard. Its words say where the picture files are, so one paste into a chat carries
    /// everything: Clipboard in the Send window.
    static func copyWords(_ out: MarkupOutput) {
        if isTestRun { print("would copy:\n\(out.prompt)"); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(out.prompt, forType: .string)
    }

    /// The marked picture and the message together: the Copy tile.
    static func copyToPasteboard(_ out: MarkupOutput) {
        if isTestRun { print("would copy the picture and:\n\(out.prompt)"); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        if let tiff = out.marked.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let data = rep.representation(using: .png, properties: [:]) {
            item.setData(data, forType: .png)
        }
        item.setString(out.prompt, forType: .string)
        pb.writeObjects([item])
    }
}

/// A Claude Code session that has the ScreenVibe add-on loaded.
struct SessionInfo {
    let sessionId: String
    let label: String
    let cwd: String
    let name: String?
    let status: String?

    var menuTitle: String {
        var t = label
        if let name, !name.isEmpty { t += " — \(name)" }
        if let status, status == "busy" { t += " (working)" }
        return t
    }
}

enum Sessions {
    static var lastId: String? {
        get { UserDefaults.standard.string(forKey: "lastSession") }
        set { UserDefaults.standard.set(newValue, forKey: "lastSession") }
    }

    /// Sessions whose add-on wrote its card in the last 15 seconds.
    static func alive() -> [SessionInfo] {
        let fm = FileManager.default
        let dir = Output.root.appendingPathComponent("sessions")
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let claude = claudeSessions()
        return files.compactMap { url -> (SessionInfo, Date)? in
            guard url.pathExtension == "json",
                  let mod = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  Date().timeIntervalSince(mod) < 15,
                  let data = try? Data(contentsOf: url),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sid = j["sessionId"] as? String else { return nil }
            let c = claude[sid]
            return (SessionInfo(sessionId: sid, label: j["label"] as? String ?? "Session", cwd: j["cwd"] as? String ?? "",
                                name: c?["name"] as? String, status: c?["status"] as? String), mod)
        }
        .sorted { $0.1 > $1.1 }
        .map { $0.0 }
    }

    static func lastAlive() -> SessionInfo? {
        guard let id = lastId else { return nil }
        return alive().first { $0.sessionId == id }
    }

    /// Claude Code's own session cards, for the session's name and whether it is working.
    private static func claudeSessions() -> [String: [String: Any]] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
        var out: [String: [String: Any]] = [:]
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sid = j["sessionId"] as? String { out[sid] = j }
        }
        return out
    }

    /// Whether this chat has already been pointed at the guide.
    static func isBriefed(_ s: SessionInfo) -> Bool {
        FileManager.default.fileExists(atPath: briefedURL(s).path)
    }

    private static func briefedURL(_ s: SessionInfo) -> URL {
        Output.root.appendingPathComponent("briefed").appendingPathComponent(s.sessionId)
    }

    static func deliver(_ out: MarkupOutput, to s: SessionInfo) throws {
        let dir = Output.root.appendingPathComponent("inbox").appendingPathComponent(s.sessionId)
            .appendingPathComponent(out.folder.lastPathComponent)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try out.prompt.write(to: dir.appendingPathComponent("prompt.txt"), atomically: true, encoding: .utf8)
        try Data().write(to: dir.appendingPathComponent("ready"))
        try? FileManager.default.createDirectory(at: briefedURL(s).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: briefedURL(s))
    }
}
