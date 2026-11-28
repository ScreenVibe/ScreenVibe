import AppKit

/// A panel that takes the keyboard without making ScreenVibe the active app, so Esc and the tool keys always reach it.
final class OverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Owns one markup session: the frozen screen, its canvas and the two palettes.
final class OverlayController {
    let frozen: Frozen
    let window: OverlayWindow
    let canvas: Canvas
    let toolsPalette = Palette(key: "tools")
    let actionsPalette = Palette(key: "actions")
    var onClose: (() -> Void)?
    private var toolsObserver: Any?
    private var sendWindow: SendWindow?
    private let text: TextReader
    private var reading = false   // Send or Copy is waiting for the text
    private var closed = false
    private(set) weak var swatches: Swatches?
    private var toolTileList: [(tool: ToolDef, tile: Tile)] = []

    init(frozen: Frozen) {
        self.frozen = frozen
        text = TextReader(frozen: frozen)   // starts reading now, while the user marks up
        window = OverlayWindow(contentRect: frozen.screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.level = .screenSaver
        window.isOpaque = true
        window.hasShadow = false
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        canvas = Canvas(frozen: frozen)
        window.contentView = canvas
        canvas.controller = self

        for p in [toolsPalette, actionsPalette] {
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.onSettingsChanged = { [weak self] in self?.placePalettes() }
        }
        toolsPalette.makeTiles = { [weak self] large in self?.toolTiles(large: large) ?? [] }
        actionsPalette.makeTiles = { [weak self] large in self?.actionTiles(large: large) ?? [] }
        toolsObserver = NotificationCenter.default.addObserver(forName: ToolStore.didChange, object: nil, queue: .main) {
            [weak self] _ in
            self?.canvas.toolsChanged()
            self?.toolsPalette.rebuild()
        }
    }

    deinit {
        if let toolsObserver { NotificationCenter.default.removeObserver(toolsObserver) }
    }

    func show() {
        window.setFrame(frozen.screen.frame, display: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        NSApp.activate(ignoringOtherApps: true)
        toolsPalette.rebuild()
        actionsPalette.rebuild()
        placePalettes()
        toolsPalette.orderFront(nil)
        actionsPalette.orderFront(nil)
    }

    func close() {
        closed = true
        sendWindow?.close()
        sendWindow = nil
        toolsPalette.orderOut(nil)
        actionsPalette.orderOut(nil)
        window.orderOut(nil)
        onClose?()
    }

    // MARK: palettes

    func refreshTools() { toolsPalette.rebuild() }

    /// Each Draw symbol shows the color its next mark gets: the picked color, else the tool's own.
    func refreshToolColors() {
        for (t, tile) in toolTileList { tile.tint = Self.tint(t.isDraw ? canvas.nextColor ?? t.color : t.color) }
    }

    /// What a Draw tile shows: its tool in use, else the one of its pair used last.
    private func currentDrawTool(group g: Int) -> ToolDef? {
        let group = ToolStore.shared.drawTools(group: g)
        if let t = canvas.tool, t.drawGroup == g { return t }
        let saved = UserDefaults.standard.string(forKey: "drawTool.\(g)")
        return group.first { $0.id == saved } ?? group.first
    }

    private func toolTile(_ t: ToolDef, large: Bool) -> Tile {
        let tile = Tile(symbol: t.symbol, label: t.name, tint: Self.tint(t.isDraw ? canvas.nextColor ?? t.color : t.color),
                        large: large)
        toolTileList.append((t, tile))
        tile.toolTip = t.shortcut.isEmpty ? t.name : "\(t.name) (\(t.shortcut.uppercased()))"
        tile.isOn = canvas.tool?.id == t.id
        tile.onClick = { [weak self] in self?.canvas.setTool(t) }
        return tile
    }

    private var flyout: NSPanel?
    private var flyoutWatch: Any?

    /// A tile's pair (Rect and Oval, or Arrow and Line) in a row beside it (under it when the palette is horizontal).
    private func showDrawShapes(from anchor: Tile, group g: Int, large: Bool) {
        closeFlyout()
        guard let win = anchor.window else { return }
        let tiles = ToolStore.shared.drawTools(group: g).map { t -> Tile in
            let tile = toolTile(t, large: large)
            tile.onClick = { [weak self] in self?.closeFlyout(); self?.canvas.setTool(t) }
            return tile
        }
        let stack = NSStackView(views: tiles)
        stack.orientation = toolsPalette.vertical ? .horizontal : .vertical
        stack.spacing = large ? 3 : 1
        let edge: CGFloat = large ? 6 : 4
        stack.edgeInsets = NSEdgeInsets(top: edge, left: edge, bottom: edge, right: edge)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(hex: "#262629")!.cgColor
        bg.layer?.cornerRadius = large ? 12 : 9
        bg.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
                                     stack.topAnchor.constraint(equalTo: bg.topAnchor)])
        let size = stack.fittingSize
        let p = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.contentView = bg
        let r = win.convertToScreen(anchor.convert(anchor.bounds, to: nil)), pal = toolsPalette.frame
        p.setFrameOrigin(toolsPalette.vertical ? CGPoint(x: pal.maxX + 6, y: r.midY - size.height / 2)
                                               : CGPoint(x: r.midX - size.width / 2, y: pal.minY - 6 - size.height))
        toolsPalette.addChildWindow(p, ordered: .above)
        flyout = p
        // Any click elsewhere, or a key, puts it away.
        flyoutWatch = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] e in
            if e.window !== self?.flyout { self?.closeFlyout() }
            return e
        }
    }

    /// For checking the look: opens the Draw shapes and writes a picture of only that row.
    func dumpDrawShapes(to path: String) {
        guard let (t, tile) = toolTileList.first(where: { $0.tile.hasMore }), let g = t.drawGroup else { return }
        showDrawShapes(from: tile, group: g, large: toolsPalette.large)
        if let v = flyout?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    private func closeFlyout() {
        if let flyoutWatch { NSEvent.removeMonitor(flyoutWatch) }
        flyoutWatch = nil
        guard let f = flyout else { return }
        toolsPalette.removeChildWindow(f)
        f.orderOut(nil)
        flyout = nil
    }

    /// Lighter, so it reads on the dark palette; black and other dark colors become a gray.
    private static func tint(_ c: NSColor) -> NSColor {
        let b = c.usingColorSpace(.sRGB)?.brightnessComponent ?? 1
        return c.blended(withFraction: b < 0.3 ? 0.55 : 0.35, of: .white)!
    }

    private func toolTiles(large: Bool) -> [NSView] {
        var tiles: [NSView] = []
        toolTileList = []
        let select = Tile(symbol: "cursorarrow", label: "Select", large: large)
        select.toolTip = "Select (V)"
        select.isOn = canvas.tool == nil && !canvas.cropping
        select.onClick = { [weak self] in self?.canvas.setTool(nil) }
        tiles.append(select)
        let crop = Tile(symbol: "crop", label: "Crop", large: large)
        crop.toolTip = "Crop (K). Space + drag moves the box with any tool."
        crop.isOn = canvas.cropping
        crop.onClick = { [weak self] in self?.canvas.setCrop() }
        tiles.append(crop)
        var drawShown = false
        for t in ToolStore.shared.tools {
            if t.isDraw {
                // Four Draw tiles where the first Draw tool sits. A pair's tile shows the one used last;
                // a click while it is in use, or a hold, shows the pair.
                guard !drawShown else { continue }
                drawShown = true
                for g in ToolDef.drawGroups.indices {
                    guard let d = currentDrawTool(group: g) else { continue }
                    let tile = toolTile(d, large: large)
                    tile.isOn = canvas.tool?.drawGroup == g
                    let pair = ToolStore.shared.drawTools(group: g)
                    if pair.count > 1 {
                        tile.hasMore = true
                        tile.toolTip = "\(d.name) (\(d.shortcut.uppercased())). Click again, or hold, for "
                            + pair.map(\.name).joined(separator: " or ") + "."
                        tile.onHold = { [weak self, weak tile] in if let tile { self?.showDrawShapes(from: tile, group: g, large: large) } }
                        tile.onClick = { [weak self, weak tile] in
                            guard let self else { return }
                            if self.canvas.tool?.drawGroup == g, let tile { self.showDrawShapes(from: tile, group: g, large: large) }
                            else { self.canvas.setTool(d) }
                        }
                    }
                    tiles.append(tile)
                }
                continue
            }
            tiles.append(toolTile(t, large: large))
        }
        let edit = Tile(symbol: "slider.horizontal.3", label: "Edit tools", tint: NSColor.white.withAlphaComponent(0.7),
                        large: large)
        edit.onClick = { ToolEditorWindow.show() }
        tiles.append(edit)
        let colors = Swatches(large: large, vertical: toolsPalette.vertical)
        colors.current = { [weak self] in self?.canvas.currentPaint }
        colors.onPick = { [weak self] in self?.canvas.pick($0) }
        swatches = colors
        tiles.append(colors)
        return tiles
    }

    private func actionTiles(large: Bool) -> [NSView] {
        let discard = Tile(symbol: large ? "" : "xmark", label: "Discard", large: large, wide: true)
        discard.fillColor = NSColor.white.withAlphaComponent(0.14)
        discard.onClick = { [weak self] in self?.close() }
        let copy = Tile(symbol: large ? "" : "doc.on.doc", label: "Copy", large: large, wide: true)
        copy.fillColor = NSColor.white.withAlphaComponent(0.14)
        copy.onClick = { [weak self] in self?.copyMarkup() }
        let send = Tile(symbol: "paperplane.fill", label: "Send", large: large, wide: true)
        send.fillColor = NSColor(hex: "#D6342C")
        send.onClick = { [weak self] in self?.openSend() }
        return [discard, copy, send]
    }

    func placePalettes() {
        let screen = frozen.screen.frame
        let visible = frozen.screen.visibleFrame
        func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: screen.minX + p.x, y: screen.maxY - p.y) }
        let tw = toolsPalette.frame.size, aw = actionsPalette.frame.size
        // A saved place counts only while the whole palette is still on this screen.
        func onScreen(_ topLeft: CGPoint, _ size: CGSize) -> Bool {
            visible.contains(CGRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height))
        }

        if let p = toolsPalette.placedTopLeft, onScreen(p, toolsPalette.frame.size) {
            toolsPalette.moveTopLeft(to: p)
        } else if let crop = canvas.crop {
            var p: CGPoint
            if toolsPalette.vertical {
                p = CGPoint(x: crop.minX - tw.width - 12, y: crop.minY)
                if p.x < 8 { p.x = crop.maxX + 12 }
                if p.x + tw.width > screen.width - 8 { p.x = 8 }
                p.y = min(p.y, screen.height - tw.height - 8)
            } else {
                p = CGPoint(x: crop.minX, y: crop.minY - tw.height - 12)
                if p.y < screen.maxY - visible.maxY + 8 { p.y = crop.maxY + 12 }
                if p.y + tw.height > screen.height - 8 { p.y = screen.maxY - visible.maxY + 8 }
                p.x = min(max(8, p.x), screen.width - tw.width - 8)
            }
            toolsPalette.moveTopLeft(to: toScreen(p))
        } else {
            let p = toolsPalette.vertical
                ? CGPoint(x: 16, y: (screen.height - tw.height) / 2)
                : CGPoint(x: (screen.width - tw.width) / 2, y: screen.maxY - visible.maxY + 12)
            toolsPalette.moveTopLeft(to: toScreen(p))
        }

        if let p = actionsPalette.placedTopLeft, onScreen(p, actionsPalette.frame.size) {
            actionsPalette.moveTopLeft(to: p)
        } else if let crop = canvas.crop {
            var p = CGPoint(x: crop.maxX - aw.width, y: crop.maxY + 12)
            if p.y + aw.height > screen.height - 8 { p.y = crop.maxY - aw.height - 12 }
            p.x = min(max(8, p.x), screen.width - aw.width - 8)
            actionsPalette.moveTopLeft(to: toScreen(p))
        } else {
            actionsPalette.moveTopLeft(to: toScreen(CGPoint(x: (screen.width - aw.width) / 2, y: screen.height - aw.height - 40)))
        }
    }

    // MARK: actions

    func copyMarkup() {
        whenRead { [weak self] crop, seen in
            guard let self else { return }
            guard let out = Output.make(frozen: frozen, crop: crop, marks: canvas.marks, seen: seen,
                                        spots: Private.isOn ? Private.find(seen) : nil) else { return }
            Output.copyToPasteboard(out)
            MarkupFile.save(frozen: frozen, crop: crop, marks: canvas.marks, marked: out.marked, how: "copied")
            close()
            Toast.show("Copied the markup and its words", on: frozen.screen)
        }
    }

    /// Hands over the text in the markup's area once it is read, without holding the main thread. A second press while
    /// waiting does nothing; closing the markup meanwhile drops it; a new crop meanwhile is read again.
    private func whenRead(_ then: @escaping (CGRect, [Seen]) -> Void) {
        guard !reading else { return }
        canvas.commitEditor()  // words still being typed go with the markup
        let crop = canvas.outputArea
        reading = true
        text.read(crop) { [weak self] seen in
            guard let self else { return }
            reading = false
            guard !closed else { return }
            if canvas.outputArea != crop { whenRead(then); return }
            canvas.commitEditor()  // typed while waiting
            then(crop, seen)
        }
    }

    /// Shows the Send window over the markup. Return there sends, Esc comes back here. `opened`: for the test hooks.
    func openSend(opened: ((SendWindow) -> Void)? = nil) {
        if let w = sendWindow { w.makeKeyAndOrderFront(nil); opened?(w); return }
        whenRead { [weak self] crop, seen in
            guard let self, sendWindow == nil else { return }
            showSend(crop: crop, seen: seen)
            if let w = sendWindow { opened?(w) }
        }
    }

    private func showSend(crop: CGRect, seen: [Seen]) {
        let marks = canvas.marks, frozen = frozen
        guard Output.preview(frozen: frozen, crop: crop, marks: marks) != nil else { return }
        let w = SendWindow(marks: marks, found: Output.recognize(seen, marks: marks), spots: Private.find(seen), origin: crop.origin,
                           picture: { Output.preview(frozen: frozen, crop: crop, marks: marks, hidden: $0) })
        w.onCancel = { [weak self] in self?.closeSendWindow() }
        w.onQuit = { [weak self] in self?.closeSendWindow(); self?.close() }
        w.onSend = { [weak self] words, markNotes, note, session, spots in
            self?.send(to: session, words: words, markNotes: markNotes, note: note, seen: seen, spots: spots)
        }
        sendWindow = w
        w.present(on: frozen.screen)
    }

    private func closeSendWindow() {
        sendWindow?.close()
        sendWindow = nil
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
    }

    private func send(to s: SessionInfo, words: [String], markNotes: [String?], note: String, seen: [Seen], spots: [Spot]?) {
        var marks = canvas.marks
        for i in marks.indices where i < words.count {
            if marks[i].asksForWords {
                marks[i].text = words[i]
                if i < markNotes.count, let n = markNotes[i] { marks[i].extra = n }
            } else {
                marks[i].extra = words[i]
            }
        }
        guard let out = Output.make(frozen: frozen, crop: canvas.outputArea, marks: marks, note: note,
                                    briefed: Sessions.isBriefed(s), seen: seen, spots: spots) else { return }
        do {
            try Sessions.deliver(out, to: s)
            Sessions.lastId = s.sessionId
            MarkupFile.save(frozen: frozen, crop: canvas.outputArea, marks: marks, marked: out.marked, how: "sent")
            close()
            Toast.show("Sent to \(s.label)", on: frozen.screen)
        } catch {
            let a = NSAlert()
            a.messageText = "The markup could not be sent to \(s.label)."
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }
}

/// The frozen screen and everything drawn on it.
final class Canvas: NSView, NSTextFieldDelegate {
    weak var controller: OverlayController?
    let frozen: Frozen
    private let background: NSImage

    private(set) var crop: CGRect?
    private(set) var marks: [Mark] = []
    private(set) var tool: ToolDef?
    private var selected: Int? { didSet { controller?.swatches?.needsDisplay = true } }
    /// The selected mark was clicked, not just drawn.
    private var selectedByHand = false
    /// The color for the next marks, picked with nothing selected. Lasts for this markup.
    private var nextPaint: Swatch? {
        didSet { controller?.swatches?.needsDisplay = true; controller?.refreshToolColors() }
    }
    var nextColor: NSColor? { nextPaint?.color }
    private var pixelSelection: CGRect?
    private var clip: (image: NSImage, source: CGRect)?
    private var undoStack: [(marks: [Mark], crop: CGRect?)] = []
    private var iconPicker: IconPicker?

    private enum Drag {
        case none
        case makingCrop(CGPoint)
        case drawing(Mark, CGPoint)
        case moving(Int, CGPoint)
        case resizing(Int, corner: Int)
        case resizingTarget(Int, corner: Int)
        case movingStart(Int)
        case movingEnd(Int)
        case movingTarget(Int, CGPoint)
        case movingSpot(Int, CGPoint)
        case resizingCrop(handle: Int)
        case zooming(Int, from: CGPoint, start: CGFloat)
        case movingCrop(CGPoint)
        case marquee(CGPoint)
    }
    private var drag: Drag = .none
    private var aiming: Int?              // a box+arrow mark waiting for the click where it goes
    private var editor: TextPrompt?
    /// A word of a popup or checkbox being edited right on the mark.
    private var inline: (field: NSTextField, index: Int, part: MarkPart)?
    /// A click on a word inside a popup or checkbox: edited on mouse up, unless the mark was dragged.
    private var pendingPart: (index: Int, part: MarkPart, at: CGPoint)?
    private(set) var cropping = false      // the Crop tool: the only way to resize the picture
    private var spaceDown = false          // space + drag moves the picture's box with any tool

    /// What the picture covers: the box, or the whole screen when no box was drawn.
    var outputArea: CGRect { crop ?? bounds }

    init(frozen: Frozen) {
        self.frozen = frozen
        background = NSImage(cgImage: frozen.image, size: frozen.screen.frame.size)
        super.init(frame: CGRect(origin: .zero, size: frozen.screen.frame.size))
        crop = bounds  // the whole screen, until Crop makes it smaller
        cropping = true  // Crop is always the tool ScreenVibe opens with
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
                                       owner: self))
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor(at: point(event)) }

    /// A finished mark: back to Select with the new mark selected, ready to adjust.
    private func finishMark(_ i: Int) {
        selectedByHand = false
        tool = nil
        cropping = false
        selected = i
        controller?.refreshTools()
    }

    /// Resize over a handle, move over a mark, a hand over a note button or while Space is down; else the crosshair.
    private func updateCursor(at p: CGPoint) {
        if spaceDown { NSCursor.openHand.set(); return }
        if aiming != nil { NSCursor.crosshair.set(); return }
        if marks.indices.contains(where: { near(p, MarkDrawing.badgePoint(marks[$0]), 12) }) { NSCursor.pointingHand.set(); return }
        if marks.contains(where: { $0.isButton && near(p, MarkDrawing.iconBadgePoint($0), 11) }) { NSCursor.pointingHand.set(); return }
        if tool == nil, let s = selected, s < marks.count, marks[s].tool?.shape == .loupe, near(p, MarkDrawing.zoomHandle(marks[s]), 9) {
            NSCursor.pointingHand.set(); return
        }
        if tool == nil, marks.contains(where: { $0.tool?.shape == .loupe && MarkDrawing.onSpot($0, p) }) {
            NSCursor.openHand.set(); return
        }
        if cropping, let c = crop {
            if let k = cropHandles(c).firstIndex(where: { near(p, $0) }) { Cursors.resize(handle: k).set() }
            else { NSCursor.crosshair.set() }
            return
        }
        guard tool == nil else { NSCursor.crosshair.set(); return }
        if let i = marks.indices.reversed().first(where: { MarkDrawing.part(of: marks[$0], at: p) != nil }),
           let part = MarkDrawing.part(of: marks[i], at: p) {
            (part == .check ? NSCursor.pointingHand : NSCursor.iBeam).set()
            return
        }
        if let s = selected, s < marks.count {
            let m = marks[s]
            if m.isBoxArrow, let k = m.target.corners.firstIndex(where: { near(p, $0) }) { Cursors.resize(handle: k).set(); return }
            if m.tool?.shape.isLine == true || m.isBoxArrow, near(p, m.end) { Cursors.move.set(); return }
            if m.tool?.shape != .pen, m.tool?.shape != .text, m.tool?.shape.isLine != true,
               let k = m.area.corners.firstIndex(where: { near(p, $0) }) { Cursors.resize(handle: k).set(); return }
        }
        if marks.contains(where: { $0.hit(p) }) { Cursors.move.set(); return }
        NSCursor.crosshair.set()
    }


    /// The color the palette shows as picked: the one the next Draw marks get. It stays picked.
    var currentPaint: Swatch? { nextPaint }

    /// Sets the color of the next Draw marks (and of the Draw symbols). A Draw mark you selected yourself takes it too;
    /// the one just drawn, selected by itself, keeps its color.
    func pick(_ w: Swatch) {
        commitEditor()
        if let s = selected, s < marks.count, marks[s].isDraw, selectedByHand, marks[s].paint != w {
            pushUndo()
            marks[s].paint = w
        }
        nextPaint = w
        controller?.swatches?.needsDisplay = true
        needsDisplay = true
    }

    func setCrop() {
        commitEditor()
        tool = nil
        cropping = true
        selected = nil
        controller?.refreshTools()
        needsDisplay = true
    }

    func setTool(_ t: ToolDef?) {
        commitEditor()
        cropping = false
        tool = t
        if let t, let g = t.drawGroup { UserDefaults.standard.set(t.id, forKey: "drawTool.\(g)") }
        if t != nil { selected = nil }
        controller?.refreshTools()
        needsDisplay = true
    }

    /// For `--demo`: a box and one mark of each kind, so the look can be checked without clicking.
    func loadDemo() {
        let c = CGRect(x: bounds.width * 0.25, y: bounds.height * 0.22, width: bounds.width * 0.5, height: bounds.height * 0.5)
        crop = c
        let tools = ToolStore.shared.tools
        func tool(_ id: String) -> ToolDef? { tools.first { $0.id == id } }
        if let t = tool("remove") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 30, y: c.minY + 40, width: 260, height: 50); marks.append(m) }
        if let t = tool("wording") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 30, y: c.minY + 130, width: 140, height: 40); m.text = "Save changes"; marks.append(m) }
        if let t = tool("button") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 220, y: c.minY + 130, width: 130, height: 44); m.text = ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_LABEL"] ?? "Export"; m.icon = ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_ICON"]; marks.append(m) }
        if let t = tool("move") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 30, y: c.minY + 230, width: 110, height: 40); m.end = CGPoint(x: c.maxX - 90, y: c.minY + 250); marks.append(m) }
        if let t = tool("note") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 400, y: c.minY + 40, width: 0, height: 0); m.text = "Too much space up here"; marks.append(m) }
        let paints = Dictionary(uniqueKeysWithValues: Swatch.all.map { ($0.name, $0) })
        if let t = tool("rect") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 420, y: c.minY + 120, width: 120, height: 70); m.paint = paints["green"]; marks.append(m) }
        if let t = tool("loupe") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 440, y: c.minY + 160, width: 150, height: 150); m.zoom = 3; m.spot = CGPoint(x: c.minX + 335, y: c.minY + 33); marks.append(m) }
        if let t = tool("oval") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 570, y: c.minY + 120, width: 120, height: 70); m.paint = paints["yellow"]; marks.append(m) }
        if let t = tool("line") { var m = Mark(kind: .tool(t)); m.start = CGPoint(x: c.minX + 420, y: c.minY + 230); m.end = CGPoint(x: c.minX + 560, y: c.minY + 290); m.paint = paints["cyan"]; marks.append(m) }
        if let t = tool("arrow") { var m = Mark(kind: .tool(t)); m.start = CGPoint(x: c.minX + 590, y: c.minY + 300); m.end = CGPoint(x: c.minX + 690, y: c.minY + 220); m.paint = paints["white"]; marks.append(m) }
        if let t = tool("popup") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.maxX - 260, y: c.maxY - 170, width: 170, height: 32); m.text = "Team color\nAlt color\nOther"; m.label = "Color"; marks.append(m) }
        if let t = tool("checkbox") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.minX + 30, y: c.maxY - 120, width: 190, height: 34); m.text = "Show grid"; marks.append(m)
            m.rect = m.rect.offsetBy(dx: 0, dy: 50); m.text = "Snap to guides"; m.checked = true; marks.append(m) }
        if let t = tool("dots") { var m = Mark(kind: .tool(t)); m.rect = CGRect(x: c.maxX - 60, y: c.maxY - 170, width: 34, height: 34); m.text = "Rename\nDuplicate\nDelete"; marks.append(m) }
        controller?.placePalettes()
        needsDisplay = true
        let env = ProcessInfo.processInfo.environment
        if let n = env["SCREENVIBE_DEMO_NOTE"], let i = marks.firstIndex(where: { $0.tool?.id == "wording" }) { marks[i].extra = n }
        if env["SCREENVIBE_DEMO_CROP"] != nil { setCrop() }
        if let name = env["SCREENVIBE_DEMO_PICK"], let w = Swatch.all.first(where: { $0.name == name }) { selected = nil; pick(w) }
        if let typed = env["SCREENVIBE_DEMO_TYPED"], let t = tools.first(where: { $0.shape == .text }) {
            // Test only: a new note whose words are typed but not yet committed with Return.
            var m = Mark(kind: .tool(t))
            m.rect = CGRect(x: c.minX + 60, y: c.maxY - 60, width: 0, height: 0)
            marks.append(m)
            openEditor(for: marks.count - 1, isNew: true)
            (editor?.field.currentEditor() as? NSTextView)?.insertText(typed, replacementRange: NSRange(location: 0, length: 0))
        }
        if let typed = env["SCREENVIBE_DEMO_INLINE"], let i = marks.firstIndex(where: { $0.tool?.shape == .popup }) {
            // Test only: edit the second choice, Return, type a new one, and leave it open.
            editPart(i, .item(1))
            let parts = typed.components(separatedBy: "|")
            (inline?.field.currentEditor() as? NSTextView)?.insertText(parts[0], replacementRange: NSRange(location: NSNotFound, length: 0))
            if parts.count > 1, let tv = inline?.field.currentEditor() as? NSTextView, let f = inline?.field {
                _ = control(f, textView: tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                (inline?.field.currentEditor() as? NSTextView)?.insertText(parts[1], replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
        if let f = env["SCREENVIBE_DEMO_FILL"] {
            // Test only: select x,y,w,h of the screen and press Option-Delete.
            let v = f.split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
            if v.count == 4, let w = window,
               let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0, windowNumber: w.windowNumber,
                                        context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) {
                pixelSelection = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
                keyDown(with: e)
                if case .filled(let c) = marks.last?.kind { print("filled \(c.hexString)") }
            }
        }
        if env["SCREENVIBE_DEMO_TARGET"] != nil, let i = marks.firstIndex(where: { $0.isBoxArrow }) {
            marks[i].targetSize = CGSize(width: marks[i].rect.width * 1.8, height: marks[i].rect.height * 2.2)
            selected = i
            self.tool = nil
        }
        if let words = env["SCREENVIBE_DEMO_ASK"] ?? env["SCREENVIBE_DEMO_WORDS"], let i = marks.firstIndex(where: { $0.tool?.id == "wording" }) {
            marks[i].text = words
            guard env["SCREENVIBE_DEMO_ASK"] != nil else { return }
            openEditor(for: i, isNew: false)
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
    }

    /// A saved markup, opened again: its box and its marks, ready to change.
    func restore(crop c: CGRect, marks saved: [Mark]) {
        crop = c
        marks = saved
        cropping = false
        tool = nil
        controller?.refreshTools()
        controller?.placePalettes()
        needsDisplay = true
    }

    func toolsChanged() {
        if let t = tool { tool = ToolStore.shared.tools.first { $0.id == t.id } }
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        background.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        MarkDrawing.backdrop = (frozen.image, frozen.scale, .zero)
        defer { MarkDrawing.backdrop = nil }
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        if let c = crop {
            let dim = NSBezierPath(rect: bounds)
            dim.append(NSBezierPath(rect: c))
            dim.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.38).setFill()
            dim.fill()
            let border = NSBezierPath(rect: c.insetBy(dx: -0.75, dy: -0.75))
            border.lineWidth = 1.5
            NSColor.white.setStroke()
            border.stroke()
            if cropping {
                for h in cropHandles(c) { drawHandle(h) }
                switch drag {
                case .makingCrop, .resizingCrop: drawSize(of: c)
                default: break
                }
            }
        } else {
            NSColor.black.withAlphaComponent(0.12).setFill()
            bounds.fill()
        }
        // The open question box shows its mark's words, so the mark's own bubble stays hidden.
        MarkDrawing.drawAll(marks, selected: tool == nil && !cropping ? selected : nil,
                            hideWordsOf: editor?.isNote == false ? editor?.index : nil, badges: true, within: crop)
        if case .drawing(let m, _) = drag { MarkDrawing.draw(m, number: nil, selected: false) }
        if case .marquee = drag, let r = pixelSelection { drawMarquee(r) }
        else if let r = pixelSelection { drawMarquee(r) }
    }

    private func drawSize(of c: CGRect) {
        let s = "\(Int(c.width.rounded())) × \(Int(c.height.rounded()))" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let sz = s.size(withAttributes: attrs)
        var r = CGRect(x: c.maxX - sz.width - 18, y: c.maxY + 8, width: sz.width + 18, height: sz.height + 8)
        if r.maxY > bounds.height - 4 { r.origin.y = c.maxY - r.height - 8 }
        NSColor(hex: "#1A73E8")!.setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        s.draw(at: CGPoint(x: r.minX + 9, y: r.minY + 4), withAttributes: attrs)
    }

    private func drawMarquee(_ r: CGRect) {
        let p = NSBezierPath(rect: r)
        p.lineWidth = 1.5
        NSColor.black.setStroke()
        p.stroke()
        p.setLineDash([5, 4], count: 2, phase: 0)
        NSColor.white.setStroke()
        p.stroke()
    }

    private func drawHandle(_ p: CGPoint) {
        let r = CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: r).fill()
        NSColor.darkGray.setStroke()
        NSBezierPath(ovalIn: r).stroke()
    }

    /// Corners first (0-3: tl, tr, bl, br), then edge middles (4-7: top, bottom, left, right).
    private func cropHandles(_ c: CGRect) -> [CGPoint] {
        [CGPoint(x: c.minX, y: c.minY), CGPoint(x: c.maxX, y: c.minY), CGPoint(x: c.minX, y: c.maxY),
         CGPoint(x: c.maxX, y: c.maxY), CGPoint(x: c.midX, y: c.minY), CGPoint(x: c.midX, y: c.maxY),
         CGPoint(x: c.minX, y: c.midY), CGPoint(x: c.maxX, y: c.midY)]
    }

    // MARK: mouse

    private func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }
    private func near(_ a: CGPoint, _ b: CGPoint, _ d: CGFloat = 8) -> Bool { hypot(a.x - b.x, a.y - b.y) < d }

    override func mouseMoved(with event: NSEvent) {
        if let i = aiming {
            marks[i].end = point(event)
            needsDisplay = true
        }
        updateCursor(at: point(event))
    }

    private var mouse: CGPoint {
        window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
    }

    override func mouseDown(with event: NSEvent) {
        let p = point(event)
        if editor != nil || inline != nil { commitEditor() }
        if let i = aiming {
            marks[i].end = p
            aiming = nil
            finishMark(i)
            needsDisplay = true
            return
        }
        if spaceDown, crop != nil {
            pushUndo()
            drag = .movingCrop(p)
            NSCursor.closedHand.set()
            return
        }
        if let picker = iconPicker {
            picker.removeFromSuperview()
            iconPicker = nil
            return
        }
        if let i = marks.indices.reversed().first(where: { marks[$0].isButton && near(p, MarkDrawing.iconBadgePoint(marks[$0]), 11) }) {
            openIconPicker(for: i)
            return
        }
        if let i = marks.indices.reversed().first(where: { near(p, MarkDrawing.badgePoint(marks[$0]), 12) }) {
            openEditor(for: i, isNew: false, note: true)
            return
        }
        guard let c = crop else {
            drag = .makingCrop(p)
            return
        }
        if cropping {
            pushUndo()
            if let k = cropHandles(c).firstIndex(where: { near(p, $0) }) { drag = .resizingCrop(handle: k) }
            else { drag = .makingCrop(p) }
            return
        }
        guard let t = tool else {
            selectDown(at: p, crop: c, clicks: event.clickCount)
            return
        }
        var m = Mark(kind: .tool(t))
        m.paint = t.isDraw ? nextPaint : nil
        switch t.shape {
        case .box, .oval, .boxArrow, .popup, .dots, .checkbox, .loupe: m.rect = CGRect(origin: p, size: .zero)
        case .arrow, .line: m.start = p; m.end = p
        case .pen: m.points = [p]
        case .text:
            m.rect = CGRect(origin: p, size: .zero)
            pushUndo()
            marks.append(m)
            finishMark(marks.count - 1)
            openEditor(for: marks.count - 1, isNew: true)
            needsDisplay = true
            return
        }
        drag = .drawing(m, p)
    }

    private func selectDown(at p: CGPoint, crop c: CGRect, clicks: Int) {
        if let s = selected, s < marks.count {
            let m = marks[s]
            if m.isBoxArrow, let k = m.target.corners.firstIndex(where: { near(p, $0) }) {
                pushUndo()
                marks[s].targetSize = m.target.size
                drag = .resizingTarget(s, corner: k)
                return
            }
            if m.isBoxArrow, near(p, m.end) { pushUndo(); drag = .movingEnd(s); return }
            if let t = m.tool, t.shape.isLine {
                if near(p, m.start) { pushUndo(); drag = .movingStart(s); return }
                if near(p, m.end) { pushUndo(); drag = .movingEnd(s); return }
            } else if m.tool?.shape == .loupe, near(p, MarkDrawing.zoomHandle(m), 9) {
                pushUndo()
                drag = .zooming(s, from: p, start: m.zoom)
                return
            } else if m.tool?.shape != .pen && m.tool?.shape != .text {
                let a = m.area
                let corners = [CGPoint(x: a.minX, y: a.minY), CGPoint(x: a.maxX, y: a.minY),
                               CGPoint(x: a.minX, y: a.maxY), CGPoint(x: a.maxX, y: a.maxY)]
                if let k = corners.firstIndex(where: { near(p, $0) }) {
                    pushUndo()
                    if m.isBoxArrow { marks[s].targetSize = m.target.size }  // the destination keeps its own size
                    drag = .resizing(s, corner: k)
                    return
                }
            }
        }
        if let i = marks.indices.reversed().first(where: { marks[$0].hit(p) }) {
            selected = i
            selectedByHand = true
            pixelSelection = nil
            if let part = MarkDrawing.part(of: marks[i], at: p) {
                if part == .check {
                    pushUndo()
                    marks[i].checked.toggle()
                    needsDisplay = true
                    return
                }
                if !marks[i].rect.contains(p) { editPart(i, part); return }  // the title or the open list: edit at once
                pendingPart = (i, part, p)
            }
            if clicks == 2, marks[i].tool?.shape != .popup, marks[i].tool?.shape != .checkbox, marks[i].tool?.ask != nil {
                openEditor(for: i, isNew: false)
            } else if marks[i].isBoxArrow, !marks[i].rect.insetBy(dx: -6, dy: -6).contains(p), marks[i].target.contains(p) {
                pushUndo()
                drag = .movingTarget(i, p)  // dragging the destination moves only the destination
            } else if marks[i].tool?.shape == .loupe, MarkDrawing.onSpot(marks[i], p) {
                pushUndo()
                drag = .movingSpot(i, p)    // the small circle moves alone; the big one shows what is under it now
            } else {
                pushUndo()
                drag = .moving(i, p)
            }
            needsDisplay = true
            return
        }
        selected = nil
        pixelSelection = nil
        drag = .marquee(p)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(event)
        switch drag {
        case .none: return
        case .makingCrop(let s):
            crop = CGRect(p1: s, p2: p).intersection(bounds)
            controller?.placePalettes()
        case .movingCrop(let last):
            guard var c = crop else { return }
            c.origin.x = min(max(0, c.minX + p.x - last.x), bounds.width - c.width)
            c.origin.y = min(max(0, c.minY + p.y - last.y), bounds.height - c.height)
            crop = c
            drag = .movingCrop(CGPoint(x: p.x, y: p.y))
            controller?.placePalettes()
        case .drawing(var m, let s):
            switch m.tool?.shape {
            case .arrow, .line: m.end = p
            case .pen: m.points.append(p)
            case .loupe:
                // From the spot to where the big circle goes.
                m.spot = s
                m.rect = CGRect(x: p.x - Self.loupeSize / 2, y: p.y - Self.loupeSize / 2, width: Self.loupeSize, height: Self.loupeSize)
            default: m.rect = CGRect(p1: s, p2: p)
            }
            drag = .drawing(m, s)
        case .moving(let i, let last):
            marks[i].offset(by: CGVector(dx: p.x - last.x, dy: p.y - last.y))
            drag = .moving(i, p)
        case .resizing(let i, let corner):
            let a = marks[i].rect
            let fixed = [CGPoint(x: a.maxX, y: a.maxY), CGPoint(x: a.minX, y: a.maxY),
                         CGPoint(x: a.maxX, y: a.minY), CGPoint(x: a.minX, y: a.minY)][corner]
            marks[i].rect = CGRect(p1: fixed, p2: p)
            drag = .resizing(i, corner: marks[i].rect.cornerIndex(of: p))
        case .movingStart(let i):
            marks[i].start = p
        case .movingEnd(let i):
            marks[i].end = p
        case .movingTarget(let i, let last):
            marks[i].end = CGPoint(x: marks[i].end.x + p.x - last.x, y: marks[i].end.y + p.y - last.y)
            drag = .movingTarget(i, p)
        case .movingSpot(let i, let last):
            let s = MarkDrawing.spotCircle(marks[i])
            marks[i].spot = CGPoint(x: s.midX + p.x - last.x, y: s.midY + p.y - last.y)
            drag = .movingSpot(i, p)
        case .resizingTarget(let i, let corner):
            let a = marks[i].target
            let fixed = [CGPoint(x: a.maxX, y: a.maxY), CGPoint(x: a.minX, y: a.maxY),
                         CGPoint(x: a.maxX, y: a.minY), CGPoint(x: a.minX, y: a.minY)][corner]
            let r = CGRect(p1: fixed, p2: p)
            marks[i].targetSize = r.size
            marks[i].end = CGPoint(x: r.midX, y: r.midY)
            drag = .resizingTarget(i, corner: r.cornerIndex(of: p))
        case .resizingCrop(let h):
            guard var c = crop else { return }
            var minX = c.minX, maxX = c.maxX, minY = c.minY, maxY = c.maxY
            if [0, 2, 6].contains(h) { minX = p.x }
            if [1, 3, 7].contains(h) { maxX = p.x }
            if [0, 1, 4].contains(h) { minY = p.y }
            if [2, 3, 5].contains(h) { maxY = p.y }
            c = CGRect(p1: CGPoint(x: minX, y: minY), p2: CGPoint(x: maxX, y: maxY))
            crop = c
            controller?.placePalettes()
        case .marquee(let s):
            pixelSelection = CGRect(p1: s, p2: p)
        case .zooming(let i, let from, let start):
            // Out from the middle zooms in; back toward it zooms out.
            let d = ((p.x - from.x) + (p.y - from.y)) / 2
            marks[i].zoom = min(8, max(1.2, start * pow(1.015, d)))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let current = drag
        drag = .none
        defer { pendingPart = nil }
        switch current {
        case .makingCrop:
            if let c = crop, c.width < 8 || c.height < 8 { undo() }
            controller?.placePalettes()
        case .movingCrop:
            break
        case .moving:
            if let pp = pendingPart, near(point(event), pp.at, 3) { editPart(pp.index, pp.part) }
        case .drawing(var m, _):
            guard let t = m.tool else { break }
            let a = m.area
            var m = m
            if t.shape == .loupe {
                m.zoom = 3
                let s = m.spot ?? m.rect.origin, d = Self.loupeSize
                if m.spot == nil || hypot(a.midX - s.x, a.midY - s.y) < 6 {
                    // A click: the big circle above and to the right of the spot, or wherever it fits on the screen.
                    m.spot = s
                    let gap: CGFloat = 0.62 * d
                    var c = CGPoint(x: s.x + gap, y: s.y - gap)
                    if c.x + d / 2 > bounds.maxX { c.x = s.x - gap }
                    if c.y - d / 2 < bounds.minY { c.y = s.y + gap }
                    m.rect = CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
                }
            }
            let a2 = m.area
            if (t.shape == .pen && m.points.count < 2) || (t.shape != .pen && max(a2.width, a2.height) < 6) { break }
            pushUndo()
            if t.shape == .popup { m.label = "Label"; m.text = "Item 1\nItem 2" }
            if t.shape == .checkbox { m.text = "Label" }
            marks.append(m)
            if t.shape == .popup || t.shape == .checkbox {
                finishMark(marks.count - 1)
                editPart(marks.count - 1, .label)
            } else if t.shape == .boxArrow {
                aiming = marks.count - 1
                marks[marks.count - 1].end = point(event)
            } else {
                finishMark(marks.count - 1)
                if t.ask != nil { openEditor(for: marks.count - 1, isNew: true) }
                else if t.shape == .pen { openEditor(for: marks.count - 1, isNew: false, note: true) }  // a drawing alone says little
            }
        case .marquee:
            if let r = pixelSelection, r.width < 4 || r.height < 4 { pixelSelection = nil }
        case .resizingCrop:
            if let c = crop, c.width < 8 || c.height < 8 { undo() }
        default: break
        }
        updateCursor(at: point(event))
        needsDisplay = true
    }

    /// The LEAP icons under a button's icon badge.
    func openIconPicker(for i: Int) {
        let b = MarkDrawing.iconBadgePoint(marks[i]), size = IconPicker.size
        var o = CGPoint(x: b.x - 11, y: b.y + 15)
        o.x = min(max(bounds.minX + 6, o.x), bounds.maxX - size.width - 6)
        if o.y + size.height > bounds.maxY - 6 { o.y = b.y - 15 - size.height }
        let picker = IconPicker(at: o, current: marks[i].icon) { [weak self] id in
            guard let self, i < self.marks.count else { return }
            self.pushUndo()
            self.marks[i].icon = id
            self.iconPicker = nil
            self.needsDisplay = true
        }
        addSubview(picker)
        iconPicker = picker
    }

    /// For checking the look: opens the picker on the first button and writes a picture of it.
    func dumpIconPicker(to path: String) {
        guard let i = marks.firstIndex(where: \.isButton) else { return }
        openIconPicker(for: i)
        iconPicker?.dump(to: path)
    }

    /// A new magnifying circle's width.
    static let loupeSize: CGFloat = 180

    /// The wheel over a magnifying circle changes its zoom.
    override func scrollWheel(with event: NSEvent) {
        let p = point(event)
        guard let i = marks.indices.reversed().first(where: { marks[$0].tool?.shape == .loupe && MarkDrawing.loupeCircle(marks[$0]).contains(p) })
        else { super.scrollWheel(with: event); return }
        marks[i].zoom = min(8, max(1.2, marks[i].zoom * pow(1.02, event.scrollingDeltaY)))
        needsDisplay = true
    }

    // MARK: keys

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spaceDown = false
            if case .movingCrop = drag {} else { updateCursor(at: mouse) }
            return
        }
        super.keyUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let cmd = event.modifierFlags.contains(.command)
        let chars = Self.letter(for: event)
        switch event.keyCode {
        case 49: // Space: hold and drag to move the picture's box
            if !spaceDown { spaceDown = true; NSCursor.openHand.set() }
            return
        case 53: // Escape
            if let picker = iconPicker { picker.removeFromSuperview(); iconPicker = nil }
            else if let i = aiming { aiming = nil; marks[i].end = .zero; marks.remove(at: i); needsDisplay = true }
            else if pixelSelection != nil { pixelSelection = nil; needsDisplay = true }
            else if selected != nil { selected = nil; needsDisplay = true }
            else { controller?.close() }
            return
        case 51, 117: // Delete; Option-Delete fills the selected part of the screen with the color around it
            if event.modifierFlags.contains(.option), pixelSelection != nil { fillSelection(); return }
            if let s = selected { pushUndo(); marks.remove(at: s); selected = nil; needsDisplay = true }
            return
        case 36, 76: // Return
            controller?.openSend()
            return
        default: break
        }
        if cmd {
            switch chars {
            case "z": undo()
            case "c": if pixelSelection != nil { copyPixels() } else { controller?.copyMarkup() }
            case "v": pastePiece()
            case "x": if pixelSelection != nil { copyPixels() }
            default: super.keyDown(with: event)
            }
            return
        }
        if chars == "v" { setTool(nil); return }
        if chars == "k" { setCrop(); return }
        if let t = ToolStore.shared.tools.first(where: { !$0.shortcut.isEmpty && $0.shortcut.lowercased() == chars }) {
            setTool(t)
            return
        }
        super.keyDown(with: event)
    }

    /// The key's letter: the typed one on Latin layouts (so AZERTY's A is A), else the letter at that key on a US
    /// keyboard, so tool keys and ⌘Z/C/V also work on Hebrew, Russian and other layouts.
    static func letter(for event: NSEvent) -> String {
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if typed.count == 1, let c = typed.unicodeScalars.first, c.isASCII { return typed }
        let us: [UInt16: String] = [0: "a", 11: "b", 8: "c", 2: "d", 14: "e", 3: "f", 5: "g", 4: "h", 34: "i", 38: "j",
                                    40: "k", 37: "l", 46: "m", 45: "n", 31: "o", 35: "p", 12: "q", 15: "r", 1: "s", 17: "t",
                                    32: "u", 9: "v", 13: "w", 7: "x", 16: "y", 6: "z"]
        return us[event.keyCode] ?? typed
    }

    // MARK: copy and paste a part of the frozen screen

    private func copyPixels() {
        guard let r = pixelSelection?.intersection(bounds), !r.isEmpty else { return }
        let s = frozen.scale
        let px = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s).integral
        guard let cg = frozen.image.cropping(to: px) else { return }
        let img = NSImage(cgImage: cg, size: r.size)
        clip = (img, r)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        flash(r)
    }

    private func pastePiece() {
        var piece = clip
        if piece == nil, let img = NSImage(pasteboard: NSPasteboard.general) {
            let rep = img.representations.first
            let size = rep.map { CGSize(width: CGFloat($0.pixelsWide) / frozen.scale, height: CGFloat($0.pixelsHigh) / frozen.scale) } ?? img.size
            img.size = size
            piece = (img, .null)
        }
        guard let (img, source) = piece else { return }
        let target = crop ?? bounds
        let mouse = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? target.center
        let at = target.contains(mouse) ? mouse : target.center
        var m = Mark(kind: .pasted(img, source: source))
        m.rect = CGRect(x: at.x - img.size.width / 2, y: at.y - img.size.height / 2, width: img.size.width,
                        height: img.size.height)
        pushUndo()
        marks.append(m)
        selected = marks.count - 1
        pixelSelection = nil
        if tool != nil { setTool(nil) }
        needsDisplay = true
    }

    private func fillSelection() {
        guard let r = pixelSelection?.intersection(bounds), !r.isEmpty, let c = Self.colorAround(r, in: frozen) else { return }
        var m = Mark(kind: .filled(c))
        m.rect = r
        pushUndo()
        marks.append(m)
        pixelSelection = nil
        needsDisplay = true
    }

    /// The most common color in a thin ring just outside `r` (nearby shades counted together, then averaged).
    static func colorAround(_ r: CGRect, in frozen: Frozen) -> NSColor? {
        let s = frozen.scale, img = frozen.image
        let ring = CGFloat(4)
        let full = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        let outer = CGRect(x: (r.minX - ring) * s, y: (r.minY - ring) * s, width: (r.width + 2 * ring) * s,
                           height: (r.height + 2 * ring) * s).integral.intersection(full)
        let inner = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s).integral
        guard !outer.isEmpty, let cg = img.cropping(to: outer) else { return nil }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        // The crop is in the image's top-down pixels; the context's rows come out top-down too.
        var buckets: [Int: (n: Int, r: Int, g: Int, b: Int)] = [:]
        let step = max(1, (w * h) / 200_000)
        var i = 0
        for y in 0..<h {
            for x in 0..<w {
                i += 1
                if i % step != 0 { continue }
                if inner.contains(CGPoint(x: outer.minX + CGFloat(x) + 0.5, y: outer.minY + CGFloat(y) + 0.5)) { continue }
                let o = (y * w + x) * 4
                let (R, G, B) = (Int(px[o]), Int(px[o + 1]), Int(px[o + 2]))
                let key = (R >> 3) << 10 | (G >> 3) << 5 | (B >> 3)
                let e = buckets[key] ?? (0, 0, 0, 0)
                buckets[key] = (e.n + 1, e.r + R, e.g + G, e.b + B)
            }
        }
        guard let top = buckets.values.max(by: { $0.n < $1.n }) else { return nil }
        let n = CGFloat(top.n) * 255
        return NSColor(srgbRed: CGFloat(top.r) / n, green: CGFloat(top.g) / n, blue: CGFloat(top.b) / n, alpha: 1)
    }

    private func flash(_ r: CGRect) {
        pixelSelection = nil
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.pixelSelection = r
            self?.needsDisplay = true
        }
    }

    // MARK: undo

    private func pushUndo() {
        undoStack.append((marks, crop))
        if undoStack.count > 100 { undoStack.removeFirst() }
    }

    private func undo() {
        guard let last = undoStack.popLast() else { return }
        marks = last.marks
        crop = last.crop
        selected = nil
        aiming = nil
        controller?.placePalettes()
        needsDisplay = true
    }

    // MARK: the words a tool asks for

    /// `note`: the mark's own note, from its note button, instead of the words its tool asks for.
    private func openEditor(for i: Int, isNew: Bool, note: Bool = false) {
        commitEditor()
        let m = marks[i]
        let prompt: TextPrompt
        if note {
            prompt = TextPrompt(question: "Note for \(Output.name(of: m)) (Mark \(i + 1))", text: m.extra, color: m.color)
        } else {
            guard let t = m.tool, let question = t.ask ?? (t.shape == .text ? "What is the note?" : nil) else { return }
            prompt = TextPrompt(question: question, text: m.text, color: m.color)
        }
        prompt.isNote = note
        let a = m.area
        var origin = CGPoint(x: a.minX, y: a.maxY + 8)
        if origin.y + prompt.frame.height > bounds.height - 8 { origin.y = max(8, a.minY - prompt.frame.height - 8) }
        origin.x = min(max(8, origin.x), bounds.width - prompt.frame.width - 8)
        prompt.setFrameOrigin(origin)
        prompt.index = i
        prompt.isNew = isNew
        prompt.field.delegate = self
        addSubview(prompt)
        editor = prompt
        needsDisplay = true
        window?.makeFirstResponder(prompt.field)
    }

    func commitEditor(cancel: Bool = false) {
        commitInline()
        guard let e = editor else { return }
        editor = nil
        let text = (e.field.currentEditor()?.string ?? e.field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        e.removeFromSuperview()
        if e.index < marks.count {
            if e.isNote {
                if !cancel { pushUndo(); marks[e.index].extra = text }
            } else if cancel {
                if e.isNew { marks.remove(at: e.index); selected = nil }
            } else if text.isEmpty && marks[e.index].tool?.shape == .text {
                marks.remove(at: e.index)
                selected = nil
            } else {
                marks[e.index].text = text
            }
        }
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    /// Edits one word of a popup or checkbox right where it is drawn.
    private func editPart(_ i: Int, _ part: MarkPart) {
        commitEditor()
        guard i < marks.count else { return }
        selected = i
        var items = marks[i].items
        if case .item(let k) = part, k >= items.count { items.append(""); marks[i].text = items.joined(separator: "\n") }
        guard var r = MarkDrawing.parts(marks[i]).last(where: { $0.part == part })?.rect else { return }
        if part == .label, marks[i].tool?.shape == .popup { r = CGRect(x: r.maxX - max(r.width, 110), y: r.minY, width: max(r.width, 110), height: r.height) }
        let f = NSTextField()
        f.font = part == .label ? MarkDrawing.labelFont : MarkDrawing.itemFont
        f.isBordered = false
        f.drawsBackground = true
        f.backgroundColor = .white
        f.textColor = .black
        f.alignment = part == .label && marks[i].tool?.shape == .popup ? .right : .left
        f.cell?.isScrollable = true
        f.cell?.usesSingleLineMode = true
        f.focusRingType = .exterior
        switch part {
        case .label: f.stringValue = marks[i].tool?.shape == .popup ? marks[i].label : marks[i].text
        case .item(let k): f.stringValue = marks[i].items[k]
        case .check: return
        }
        let h = ceil(f.font!.boundingRectForFont.height) + 2
        f.frame = CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h)
        f.delegate = self
        pushUndo()
        addSubview(f)
        inline = (f, i, part)
        window?.makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    private func commitInline() {
        guard let e = inline else { return }
        inline = nil
        let text = (e.field.currentEditor()?.string ?? e.field.stringValue).trimmingCharacters(in: .whitespaces)
        e.field.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
        guard e.index < marks.count else { return }
        switch e.part {
        case .label:
            if marks[e.index].tool?.shape == .popup { marks[e.index].label = text } else { marks[e.index].text = text }
        case .item(let k):
            var items = marks[e.index].items
            guard k < items.count else { return }
            if text.isEmpty { items.remove(at: k) } else { items[k] = text }
            marks[e.index].text = items.joined(separator: "\n")
        case .check: break
        }
    }

    func controlTextDidChange(_ note: Notification) {
        guard let e = editor else { return }
        e.fit()
        if e.frame.maxY > bounds.height - 8 { e.setFrameOrigin(CGPoint(x: e.frame.minX, y: max(8, bounds.height - 8 - e.frame.height))) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if let e = inline, control === e.field {
            let next = [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:))].contains(selector)
            guard next || selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            let typed = textView.string.trimmingCharacters(in: .whitespaces)
            let i = e.index
            commitInline()
            guard next, i < marks.count, marks[i].tool?.shape == .popup else { return true }
            // Return goes from the title to the first choice, then down the list; in the last one it adds another,
            // and in an empty one it is done.
            switch e.part {
            case .label: editPart(i, .item(0))
            case .item(let k) where !typed.isEmpty:
                editPart(i, .item(k + 1))
            default: break
            }
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { textView.insertNewlineIgnoringFieldEditor(nil) }
            else { commitEditor() }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) { commitEditor(cancel: true); return true }
        return false
    }
}

private extension CGRect {
    /// Which corner of this rect `p` sits on: 0 tl, 1 tr, 2 bl, 3 br.
    func cornerIndex(of p: CGPoint) -> Int {
        (p.x > midX ? 1 : 0) + (p.y > midY ? 2 : 0)
    }
}

/// The small question box that opens right under a mark.
final class TextPrompt: NSView {
    let field = NSTextField()
    var index = 0
    var isNew = true
    var isNote = false

    init(question: String, text: String, color: NSColor) {
        super.init(frame: CGRect(x: 0, y: 0, width: 300, height: 62))
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.cornerRadius = 8
        layer?.borderColor = color.cgColor
        layer?.borderWidth = 2
        let label = NSTextField(labelWithString: question)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = color
        label.frame = CGRect(x: 10, y: 6, width: 280, height: 16)
        field.stringValue = text
        field.font = .systemFont(ofSize: 14)
        field.frame = CGRect(x: 10, y: 26, width: 280, height: 26)
        field.focusRingType = .none
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        addSubview(label)
        addSubview(field)
        fit()
    }

    /// Grows the box down so every line of the words shows.
    func fit() {
        let text = field.currentEditor()?.string ?? field.stringValue
        let b = ((text.isEmpty ? " " : text) as NSString).boundingRect(
            with: CGSize(width: field.frame.width - 8, height: 10_000), options: [.usesLineFragmentOrigin],
            attributes: [.font: field.font!])
        let h = max(26, ceil(b.height) + 9)
        guard h != field.frame.height else { return }
        field.frame.size.height = h
        setFrameSize(CGSize(width: frame.width, height: h + 36))
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
}

/// A short line that confirms what happened, then fades.
enum Toast {
    static func show(_ text: String, on screen: NSScreen) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)]
        let w = (text as NSString).size(withAttributes: attrs).width + 40
        let frame = CGRect(x: screen.frame.midX - w / 2, y: screen.visibleFrame.maxY - 70, width: w, height: 40)
        let win = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        win.level = .screenSaver
        win.backgroundColor = .clear
        win.isOpaque = false
        win.ignoresMouseEvents = true
        let fx = NSVisualEffectView(frame: CGRect(origin: .zero, size: frame.size))
        fx.material = .hudWindow
        fx.state = .active
        fx.appearance = NSAppearance(named: .darkAqua)
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: text)
        label.font = attrs[.font] as? NSFont
        label.textColor = .white
        label.alignment = .center
        label.frame = CGRect(x: 0, y: 10, width: frame.width, height: 20)
        fx.addSubview(label)
        win.contentView = fx
        win.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; win.animator().alphaValue = 0 }) { win.orderOut(nil) }
        }
    }
}

/// Cursors macOS 14 does not offer as public API, drawn from SF Symbols.
enum Cursors {
    static let move = symbol("arrow.up.and.down.and.arrow.left.and.right")

    /// Handles: 0-3 corners (tl, tr, bl, br), 4-7 edges (top, bottom, left, right).
    static func resize(handle k: Int) -> NSCursor {
        if #available(macOS 15.0, *) {
            let pos: [NSCursor.FrameResizePosition] = [.topLeft, .topRight, .bottomLeft, .bottomRight, .top, .bottom, .left, .right]
            return NSCursor.frameResize(position: pos[k], directions: .all)
        }
        switch k {
        case 0, 3: return diagonalDown
        case 1, 2: return diagonalUp
        case 4, 5: return .resizeUpDown
        default: return .resizeLeftRight
        }
    }

    private static let diagonalDown = symbol("arrow.up.left.and.arrow.down.right")
    private static let diagonalUp = symbol("arrow.up.right.and.arrow.down.left")

    /// A black symbol with a white edge, centered on the hot spot.
    private static func symbol(_ name: String) -> NSCursor {
        let size = CGSize(width: 24, height: 24)
        let conf = NSImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(conf)
        else { return .crosshair }
        func tinted(_ c: NSColor) -> NSImage {
            let img = NSImage(size: base.size, flipped: false) { r in
                base.draw(in: r)
                c.set()
                r.fill(using: .sourceAtop)
                return true
            }
            return img
        }
        let white = tinted(.white), black = tinted(.black)
        let image = NSImage(size: size, flipped: false) { r in
            let o = CGPoint(x: (r.width - base.size.width) / 2, y: (r.height - base.size.height) / 2)
            for dx in [-1.2, 0, 1.2] { for dy in [-1.2, 0, 1.2] where dx != 0 || dy != 0 {
                white.draw(at: CGPoint(x: o.x + dx, y: o.y + dy), from: .zero, operation: .sourceOver, fraction: 1)
            } }
            black.draw(at: o, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: CGPoint(x: size.width / 2, y: size.height / 2))
    }
}
