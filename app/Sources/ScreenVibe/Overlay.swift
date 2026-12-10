import AppKit

/// A panel that takes the keyboard without making ScreenVibe the active app, so Esc and the tool keys always reach it.
final class OverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown].contains(event.type) {
            let hit = contentView?.hitTest(event.locationInWindow)
            Trace.note("markup window: \(Trace.name(event.type)) lands on \(hit.map { String(describing: type(of: $0)) } ?? "nothing"), key=\(isKeyWindow) app active=\(NSApp.isActive)")
        }
        super.sendEvent(event)
    }
}

/// Owns one markup session: the frozen screen, its canvas and the two palettes.
final class OverlayController {
    let frozen: Frozen
    let window: OverlayWindow
    let canvas: Canvas
    /// Shows the canvas, zoomed and scrolled; the canvas itself stays the size of the screen.
    let scroll = NSScrollView()
    private let root = OverlayRoot()
    private let pill = ZoomPill()
    private var zoomObservers: [Any] = []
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
        root.frame = CGRect(origin: .zero, size: frozen.screen.frame.size)
        scroll.frame = root.bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = canvas
        scroll.drawsBackground = true
        scroll.backgroundColor = .black
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = 8
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.usesPredominantAxisScrolling = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.contentView.postsBoundsChangedNotifications = true
        root.addSubview(scroll)
        window.contentView = root
        canvas.controller = self
        canvas.chrome = root
        pill.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        pill.onStep = { [weak self] in self?.zoom(by: $0) }
        pill.onWhole = { [weak self] in self?.zoomWhole() }
        let center = NotificationCenter.default
        zoomObservers = [
            center.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) {
                [weak self] _ in self?.viewChanged()
            },
            center.addObserver(forName: NSScrollView.willStartLiveMagnifyNotification, object: scroll, queue: .main) {
                [weak self] _ in self?.canvas.live = true; Trace.note("pinch began")
            },
            center.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification, object: scroll, queue: .main) {
                [weak self] _ in self?.canvas.live = false
            },
            center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) {
                [weak self] _ in self?.canvas.live = true
            },
            center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) {
                [weak self] _ in self?.canvas.live = false
            },
        ]

        for p in [toolsPalette, actionsPalette] {
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.onSettingsChanged = { [weak self] in self?.placePalettes() }
        }
        toolsPalette.paired = true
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
        zoomObservers.forEach(NotificationCenter.default.removeObserver)
    }

    func show() {
        Trace.begin()
        Trace.note("markup opened on a \(Int(frozen.screen.frame.width))x\(Int(frozen.screen.frame.height)) screen")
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
        Trace.note("markup closed")
        closed = true
        sendWindow?.close()
        sendWindow = nil
        toolsPalette.orderOut(nil)
        actionsPalette.orderOut(nil)
        pill.orderOut(nil)
        window.orderOut(nil)
        onClose?()
    }

    // MARK: zoom

    /// The clipboard's picture, staged at `rect`: its own size sets what 100% is, and unless the frozen screen holds its
    /// pixels one for one, zooming in draws from the picture itself (a PDF always).
    func usePicture(_ p: ClipboardPicture.Found, at rect: CGRect) {
        canvas.ownScale = min(1, rect.width / p.points.width)
        if p.pixels.map({ abs($0.width - rect.width * frozen.scale) > 0.5 }) ?? true {
            canvas.sharp = (rect, p.pixels, p.draw)
        }
        scroll.maxMagnification = min(40, max(1, 8 / canvas.ownScale))
    }

    /// One step in (+1) or out (−1), around the middle of what shows.
    func zoom(by step: Int) {
        setZoom(ZoomSteps.next(from: scroll.magnification, by: step, own: canvas.ownScale, most: scroll.maxMagnification))
    }

    func zoomWhole() { setZoom(1) }

    func setZoom(_ m: CGFloat, at p: CGPoint? = nil) {
        Trace.note("zoom set to \(m)")
        let v = canvas.visibleRect
        scroll.setMagnification(min(max(1, m), scroll.maxMagnification), centeredAt: p ?? CGPoint(x: v.midX, y: v.midY))
        viewChanged()
    }

    /// The zoom in percent of the picture's own size.
    var percent: Int { Int((scroll.magnification * canvas.ownScale * 100).rounded()) }

    private func viewChanged() {
        guard !closed else { return }
        pill.show(scroll.magnification > 1.001 ? percent : nil, on: frozen.screen)
        canvas.viewChanged()
    }

    /// Test only: zooms to `SCREENVIBE_DEMO_ZOOM` percent around `SCREENVIBE_DEMO_AT` ("x,y" on the canvas). Says
    /// whether it did, so the dump pictures the zoomed view; `SCREENVIBE_DUMP_PILL` pictures the pill.
    func demoZoom() -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let z = env["SCREENVIBE_DEMO_ZOOM"].flatMap(Double.init) else { return false }
        let at = env["SCREENVIBE_DEMO_AT"]?.split(separator: ",").compactMap { Double($0) }
        setZoom(CGFloat(z) / 100 / canvas.ownScale, at: at?.count == 2 ? CGPoint(x: at![0], y: at![1]) : nil)
        if let path = env["SCREENVIBE_DUMP_PILL"] { pill.dump(to: path) }
        let o = canvas.visibleRect.origin, px = scroll.magnification * window.backingScaleFactor
        print("zoom \(percent)%, showing \(canvas.visibleRect.integral), corner in screen pixels \(o.x * px), \(o.y * px)")
        return true
    }

    /// Test only: `SCREENVIBE_DEMO_INPUT`, words apart: "=", "-", "0" are ⌘ keys; "k:v" a plain key; "p-", "p0", "p+"
    /// click the pill; "w:x:y" turns the wheel at a point of the canvas; "nv" clicks the first note button that shows,
    /// "sv" the first box mark, "pv" the first popup's title. Says what shows after each.
    func demoInput() {
        guard let input = ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_INPUT"] else { return }
        for word in input.split(separator: " ").map(String.init) {
            let bits = word.split(separator: ":").map(String.init)
            switch bits[0] {
            case "=", "-", "0":
                let code: UInt16 = bits[0] == "=" ? 24 : bits[0] == "-" ? 27 : 29
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: bits[0],
                                            charactersIgnoringModifiers: bits[0], isARepeat: false, keyCode: code) {
                    window.sendEvent(e)
                }
            case "p-", "p0", "p+":
                let x = bits[0] == "p-" ? 12 : bits[0] == "p+" ? pill.frame.width - 12 : pill.frame.width / 2
                for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: t, location: CGPoint(x: x, y: 15), modifierFlags: [], timestamp: 0,
                                                  windowNumber: pill.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                        pill.sendEvent(e)
                    }
                }
            case "w" where bits.count == 3:
                let p = canvas.convert(CGPoint(x: Double(bits[1]) ?? 0, y: Double(bits[2]) ?? 0), to: nil)
                let global = window.convertPoint(toScreen: p)
                let top = NSScreen.screens[0].frame.maxY
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0) {
                    cg.location = CGPoint(x: global.x, y: top - global.y)
                    cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
                    cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
                    if let e = NSEvent(cgEvent: cg) { window.sendEvent(e) }
                }
            case "k" where bits.count == 2:   // a plain key, such as v for Select
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: bits[1],
                                            charactersIgnoringModifiers: bits[1], isARepeat: false, keyCode: 9) {
                    window.sendEvent(e)
                }
            case "sv", "pv":   // select the first box mark that shows / edit the first popup's title that shows
                if let (i, at) = canvas.demoTarget(popup: bits[0] == "pv") {
                    print("clicking mark \(i) at \(at)")
                    let p = canvas.convert(at, to: nil)
                    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                            window.sendEvent(e)
                        }
                    }
                }
            case "d" where bits.count == 5:   // drag with the tool in hand from x0,y0 to x1,y1 of the canvas, a little wobbly
                let a = CGPoint(x: Double(bits[1]) ?? 0, y: Double(bits[2]) ?? 0), b = CGPoint(x: Double(bits[3]) ?? 0, y: Double(bits[4]) ?? 0)
                let path = [(NSEvent.EventType.leftMouseDown, a), (.leftMouseDragged, CGPoint(x: (a.x + b.x) / 2, y: a.y + 7)),
                            (.leftMouseDragged, b), (.leftMouseUp, b)]
                for (t, p) in path {
                    if let e = NSEvent.mouseEvent(with: t, location: canvas.convert(p, to: nil), modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                        window.sendEvent(e)
                    }
                }
                if let m = canvas.marks.last {
                    print("drew \(Output.name(of: m)) from \(m.start) to \(m.end), area \(m.area.integral), box open: \(canvas.editorField != nil)")
                }
            case "a":   // answer the open question box with the rest of the word ("_" for spaces), then Return
                let words = bits.dropFirst().joined(separator: ":").replacingOccurrences(of: "_", with: " ")
                if let f = canvas.editorField, let tv = f.currentEditor() as? NSTextView {
                    tv.insertText(words, replacementRange: NSRange(location: 0, length: (tv.string as NSString).length))
                    _ = canvas.control(f, textView: tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                }
                print("marks: " + canvas.marks.map { "\(Output.name(of: $0)) “\($0.text)”" + ($0.extra.isEmpty ? "" : " note “\($0.extra)”") }.joined(separator: ", "))
            case "msg":   // what Claude would read (the words read here and now, which takes a while)
                canvas.commitEditor()
                let crop = canvas.outputArea
                let words = Output.recognize(Output.read(frozen: frozen, crop: crop), marks: canvas.marks)
                let url = URL(fileURLWithPath: "/tmp/marked.png")
                print(Output.describe(frozen: frozen, crop: crop, marks: canvas.marks, words: words, markedURL: url,
                                      cleanURL: url, note: "", briefed: true))
            case "t" where bits.count == 2:   // click the toolbox tile whose name starts with bits[1]
                func tiles(_ v: NSView) -> [Tile] { (v as? Tile).map { [$0] } ?? v.subviews.flatMap(tiles) }
                if let root = toolsPalette.contentView,
                   let tile = tiles(root).first(where: { $0.toolTip?.hasPrefix(bits[1]) == true }) {
                    let p = tile.convert(CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), to: nil)
                    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0,
                                                      windowNumber: toolsPalette.windowNumber, context: nil, eventNumber: 0,
                                                      clickCount: 1, pressure: 1) {
                            toolsPalette.sendEvent(e)
                        }
                    }
                    print("tile \(bits[1]): tool \(canvas.tool?.name ?? (canvas.cropping ? "Crop" : "Select"))")
                }
            case "nv":   // the first mark whose note button shows
                let vis = canvas.visibleRect
                if let i = canvas.marks.indices.first(where: { vis.insetBy(dx: 20, dy: 20).contains(MarkDrawing.badgePoint(canvas.marks[$0])) }) {
                    print("note button of mark \(i) at \(MarkDrawing.badgePoint(canvas.marks[i]))")
                    let p = canvas.convert(MarkDrawing.badgePoint(canvas.marks[i]), to: nil)
                    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                            window.sendEvent(e)
                        }
                    }
                }
            default: break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))   // a wheel scroll glides
            let loupes = canvas.marks.filter { $0.tool?.shape == .loupe }.map { String(format: "%.2f", $0.zoom) }
            let box = window.contentView?.subviews.first { $0 is TextPrompt }.map { "\($0.frame.integral)" } ?? "none"
            let field = window.contentView?.subviews.first { $0 is NSTextField }.map { " word field \($0.frame.integral)" } ?? ""
            print("\(word) → \(percent)%, crop \(canvas.outputArea.integral), toolbox \(toolsPalette.frame.integral), showing \(canvas.visibleRect.integral), pill \(pill.isVisible ? "shown" : "hidden"), loupes \(loupes), question box \(box)\(field)")
        }
    }

    /// For checking the look: the markup as it shows, zoom and all.
    func dumpView(to path: String) {
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return }
        root.cacheDisplay(in: root.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    // MARK: palettes

    func refreshTools() { toolsPalette.rebuild() }

    /// Each Draw symbol shows the color its next mark gets: the picked color, else the tool's own.
    func refreshToolColors() {
        for (t, tile) in toolTileList { tile.tint = Self.tint(t.isDraw ? canvas.nextColor ?? t.color : t.color) }
    }

    private func toolTile(_ t: ToolDef, large: Bool) -> Tile {
        let tile = Tile(symbol: t.symbol, label: t.name, tint: Self.tint(t.isDraw ? canvas.nextColor ?? t.color : t.color),
                        large: large, snug: toolsPalette.paired)
        toolTileList.append((t, tile))
        tile.toolTip = t.shortcut.isEmpty ? t.name : "\(t.name) (\(t.shortcut.uppercased()))"
        tile.isOn = canvas.tool?.id == t.id
        tile.onClick = { [weak self] in self?.canvas.setTool(t) }
        return tile
    }

    /// Lighter, so it reads on the dark palette; black and other dark colors become a gray.
    private static func tint(_ c: NSColor) -> NSColor {
        let b = c.usingColorSpace(.sRGB)?.brightnessComponent ?? 1
        return c.blended(withFraction: b < 0.3 ? 0.55 : 0.35, of: .white)!
    }

    private func toolTiles(large: Bool) -> [NSView] {
        var tiles: [NSView] = []
        toolTileList = []
        let snug = toolsPalette.paired
        let select = Tile(symbol: "cursorarrow", label: "Select", large: large, snug: snug)
        select.toolTip = "Select (V)"
        select.isOn = canvas.tool == nil && !canvas.cropping
        select.onClick = { [weak self] in self?.canvas.setTool(nil) }
        tiles.append(select)
        let crop = Tile(symbol: "crop", label: "Crop", large: large, snug: snug)
        crop.toolTip = "Crop (K). Space + drag moves the box with any tool."
        crop.isOn = canvas.cropping
        crop.onClick = { [weak self] in self?.canvas.setCrop() }
        tiles.append(crop)
        var drawShown = false
        for t in ToolStore.shared.tools {
            if t.isDraw {
                // Every Draw tool has its own tile, all together where the first one sits, so pairs share a row.
                guard !drawShown else { continue }
                drawShown = true
                for d in ToolStore.shared.drawTools() { tiles.append(toolTile(d, large: large)) }
                continue
            }
            tiles.append(toolTile(t, large: large))
        }
        let edit = Tile(symbol: "slider.horizontal.3", label: "Edit tools", tint: NSColor.white.withAlphaComponent(0.7),
                        large: large, snug: snug)
        edit.onClick = { ToolEditorWindow.show() }
        tiles.append(edit)
        let colors = Swatches(large: large, vertical: toolsPalette.vertical, paired: snug, spacing: toolsPalette.spacing)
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
        } else if let crop = canvas.crop.map(canvas.shown) {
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
        } else if let crop = canvas.crop.map(canvas.shown) {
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
        Trace.note("Send asked")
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
        w.onSend = { [weak self] words, markNotes, note, session, spots in
            self?.send(to: session, words: words, markNotes: markNotes, note: note, seen: seen, spots: spots)
        }
        w.onCopy = { [weak self] words, markNotes, note, spots in
            self?.copyFromSend(words: words, markNotes: markNotes, note: note, seen: seen, spots: spots)
        }
        sendWindow = w
        w.present(on: frozen.screen)
    }

    private func closeSendWindow() {
        Trace.note("Send window closed, back to the markup")
        sendWindow?.close()
        sendWindow = nil
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
    }

    /// The marks with the words and notes as the Send window has them now.
    private func marks(words: [String], markNotes: [String?]) -> [Mark] {
        var marks = canvas.marks
        for i in marks.indices where i < words.count {
            if marks[i].asksForWords {
                marks[i].text = words[i]
                if i < markNotes.count, let n = markNotes[i] { marks[i].extra = n }
            } else {
                marks[i].extra = words[i]
            }
        }
        return marks
    }

    /// Clipboard in the Send window: the pictures are saved as for a chat, and the message that says where they are goes
    /// on the clipboard, to paste into any chat. The markup is kept, to open and send again.
    private func copyFromSend(words: [String], markNotes: [String?], note: String, seen: [Seen], spots: [Spot]?) {
        let marks = marks(words: words, markNotes: markNotes)
        guard let out = Output.make(frozen: frozen, crop: canvas.outputArea, marks: marks, note: note, seen: seen,
                                    spots: spots) else { return }
        Trace.note("copied from the Send window")
        Output.copyWords(out)
        MarkupFile.save(frozen: frozen, crop: canvas.outputArea, marks: marks, marked: out.marked, how: "copied")
        close()
        Toast.show("Copied. Paste it into any chat.", on: frozen.screen)
    }

    private func send(to s: SessionInfo, words: [String], markNotes: [String?], note: String, seen: [Seen], spots: [Spot]?) {
        let marks = marks(words: words, markNotes: markNotes)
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
    /// Test only: the open question box's field.
    var editorField: NSTextField? { editor?.field }
    /// A word of a popup or checkbox being edited right on the mark.
    private var inline: (field: NSTextField, index: Int, part: MarkPart)?
    /// A click on a word inside a popup or checkbox: edited on mouse up, unless the mark was dragged.
    private var pendingPart: (index: Int, part: MarkPart, at: CGPoint)?
    private(set) var cropping = false      // the Crop tool: the only way to resize the picture
    private var spaceDown = false          // space + drag moves the picture's box with any tool
    private var dragSteps = 0              // for the trace: how many moves the drag going on has had

    /// For the trace: the tool in hand, the box, how many steps Undo holds, the drag going on and the marks.
    private var traceState: String {
        let c = crop.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "none"
        let d: String
        switch drag {
        case .none: d = "none"
        case .makingCrop: d = "makingCrop"
        case .drawing: d = "drawing"
        case .moving: d = "moving"
        case .resizing: d = "resizing"
        case .resizingTarget: d = "resizingTarget"
        case .movingStart: d = "movingStart"
        case .movingEnd: d = "movingEnd"
        case .movingTarget: d = "movingTarget"
        case .movingSpot: d = "movingSpot"
        case .resizingCrop(let h): d = "resizingCrop\(h)"
        case .zooming: d = "zooming"
        case .movingCrop: d = "movingCrop"
        case .marquee: d = "marquee"
        }
        return "tool=\(tool?.name ?? (cropping ? "Crop" : "Select")) box=\(c)\(crop == bounds ? " whole" : "") undo=\(undoStack.count) "
            + "drag=\(d) marks=\(marks.count) box open=\(editor != nil || inline != nil) space=\(spaceDown)"
    }
    private func tracePoint(_ p: CGPoint) -> String { "\(Int(p.x)),\(Int(p.y))" }

    /// Where the question box and the icon picker go, so they keep their size when zoomed. The canvas itself until the
    /// controller sets it.
    weak var chrome: NSView?
    /// How big the picture's own size is at zoom 1 (a big clipboard picture is made smaller to fit): 100% is 1 / this.
    var ownScale: CGFloat = 1
    /// The clipboard's picture itself, where it stands, drawn when zooming in needs more than the frozen screen holds.
    var sharp: (rect: CGRect, pixels: CGSize?, draw: (CGContext, CGRect) -> Void)? { didSet { tile = nil } }
    /// A part of `sharp` drawn at the zoom it was last needed at, a little bigger than what showed.
    private var tile: (scale: CGFloat, phase: CGPoint, area: CGRect, image: NSImage)?
    /// A pinch or a trackpad scroll is going on: the tile waits until it ends.
    var live = false { didSet { if !live && oldValue { needsDisplay = true } } }
    /// The magnifying circle a scroll began over, which gets the whole scroll.
    private var wheelLoupe: Int?

    /// 1 shows the whole screen; more is zoomed in.
    var zoom: CGFloat { enclosingScrollView?.magnification ?? 1 }

    /// Marks are drawn and clicked in "shown" units: the canvas times the zoom. Their place stays on the picture while
    /// everything ScreenVibe draws for them (lines, words, numbers, badges, handles) keeps its size on the screen.
    private func shown(_ m: Mark) -> Mark { m.scaled(by: zoom) }
    private func shown(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * zoom, y: p.y * zoom) }
    /// A rect in shown units, back on the canvas.
    private func unshown(_ r: CGRect) -> CGRect {
        let z = zoom
        return CGRect(x: r.minX / z, y: r.minY / z, width: r.width / z, height: r.height / z)
    }

    /// A rect of the canvas where it shows on the screen now, in top-down points: zoom and scroll counted.
    func shown(_ r: CGRect) -> CGRect {
        guard let root = window?.contentView, root !== self else { return r }
        return convert(r, to: root)
    }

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
        let v = shown(p), seen = marks.map(shown)
        if seen.contains(where: { near(v, MarkDrawing.badgePoint($0), 12) }) { NSCursor.pointingHand.set(); return }
        if seen.contains(where: { $0.isButton && near(v, MarkDrawing.iconBadgePoint($0), 11) }) { NSCursor.pointingHand.set(); return }
        if tool == nil, let s = selected, s < seen.count, seen[s].tool?.shape == .loupe, near(v, MarkDrawing.zoomHandle(seen[s]), 9) {
            NSCursor.pointingHand.set(); return
        }
        if tool == nil, seen.contains(where: { $0.tool?.shape == .loupe && MarkDrawing.onSpot($0, v) }) {
            NSCursor.openHand.set(); return
        }
        if cropping, let c = crop {
            if let k = cropHandles(c).firstIndex(where: { near(p, $0, 8 / zoom) }) { Cursors.resize(handle: k).set() }
            else { NSCursor.crosshair.set() }
            return
        }
        guard tool == nil else { NSCursor.crosshair.set(); return }
        if let i = seen.indices.reversed().first(where: { MarkDrawing.part(of: seen[$0], at: v) != nil }),
           let part = MarkDrawing.part(of: seen[i], at: v) {
            (part == .check ? NSCursor.pointingHand : NSCursor.iBeam).set()
            return
        }
        if let s = selected, s < seen.count {
            let m = seen[s]
            if m.isBoxArrow, let k = m.target.corners.firstIndex(where: { near(v, $0) }) { Cursors.resize(handle: k).set(); return }
            if m.tool?.shape.isLine == true || m.isBoxArrow, near(v, m.end) { Cursors.move.set(); return }
            if m.tool?.shape != .pen, m.tool?.shape != .text, m.tool?.shape.isLine != true,
               let k = m.area.corners.firstIndex(where: { near(v, $0) }) { Cursors.resize(handle: k).set(); return }
        }
        if seen.contains(where: { $0.hit(v) }) { Cursors.move.set(); return }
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
        Trace.note("pick Crop | \(traceState)")
        commitEditor()
        tool = nil
        cropping = true
        selected = nil
        controller?.refreshTools()
        needsDisplay = true
    }

    func setTool(_ t: ToolDef?) {
        Trace.note("pick \(t?.name ?? "Select") | \(traceState)")
        commitEditor()
        cropping = false
        tool = t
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
        if let t = tool("strike") { var m = Mark(kind: .tool(t)); m.start = CGPoint(x: c.minX + 40, y: c.minY + 322); m.end = CGPoint(x: c.minX + 170, y: c.minY + 322); m.rect = CGRect(x: 0, y: 0, width: 0, height: 18); m.text = "Monday"; marks.append(m) }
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
        Trace.note("restore a saved box and \(saved.count) marks")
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
        let z = zoom
        let device = z * (window?.backingScaleFactor ?? frozen.screen.backingScaleFactor)
        // Zoomed in far enough that each pixel covers two or more of the screen's: they show as squares, not blurred.
        let gc = NSGraphicsContext.current
        let interpolation = gc?.imageInterpolation ?? .default
        if device >= 2 * frozen.scale { gc?.imageInterpolation = .none }
        background.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        gc?.imageInterpolation = interpolation
        if device > frozen.scale * 1.01 { drawSharp(scale: device) }
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        if let c = crop {
            let dim = NSBezierPath(rect: bounds)
            dim.append(NSBezierPath(rect: c))
            dim.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.38).setFill()
            dim.fill()
            // The box's line and handles keep their size on the screen at any zoom.
            let border = NSBezierPath(rect: c.insetBy(dx: -0.75 / z, dy: -0.75 / z))
            border.lineWidth = 1.5 / z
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
        // Marks in shown units (see `shown`); the magnifying circles read the frozen screen in the same units.
        NSGraphicsContext.saveGraphicsState()
        let units = NSAffineTransform()
        units.scale(by: 1 / z)
        units.concat()
        MarkDrawing.backdrop = (frozen.image, frozen.scale / z, .zero)
        // The open question box shows its mark's words, so the mark's own bubble stays hidden.
        MarkDrawing.drawAll(marks.map(shown), selected: tool == nil && !cropping ? selected : nil,
                            hideWordsOf: editor?.isNote == false ? editor?.index : nil, badges: true,
                            within: crop.map { CGRect(x: $0.minX * z, y: $0.minY * z, width: $0.width * z, height: $0.height * z) })
        if case .drawing(let m, _) = drag { MarkDrawing.draw(shown(m), number: nil, selected: false) }
        MarkDrawing.backdrop = nil
        NSGraphicsContext.restoreGraphicsState()
        if case .marquee = drag, let r = pixelSelection { drawMarquee(r) }
        else if let r = pixelSelection { drawMarquee(r) }
    }

    private func drawSize(of c: CGRect) {
        let s = "\(Int(c.width.rounded())) × \(Int(c.height.rounded()))" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let sz = s.size(withAttributes: attrs)
        // Drawn at its normal size on the screen, whatever the zoom: laid out in screen points from the box's corner.
        let z = zoom
        var r = CGRect(x: -sz.width - 18, y: 8, width: sz.width + 18, height: sz.height + 8)
        if c.maxY + r.maxY / z > visibleRect.maxY - 4 / z { r.origin.y = -r.height - 8 }
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: c.maxX, yBy: c.maxY)
        t.scale(by: 1 / z)
        t.concat()
        NSColor(hex: "#1A73E8")!.setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        s.draw(at: CGPoint(x: r.minX + 9, y: r.minY + 4), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawMarquee(_ r: CGRect) {
        let z = zoom
        let p = NSBezierPath(rect: r)
        p.lineWidth = 1.5 / z
        NSColor.black.setStroke()
        p.stroke()
        p.setLineDash([5 / z, 4 / z], count: 2, phase: 0)
        NSColor.white.setStroke()
        p.stroke()
    }

    /// The clipboard's picture drawn from itself, sharp at this zoom. While a pinch or scroll is going on, a tile that
    /// no longer covers what shows waits for it to end; the frozen screen shows meanwhile.
    private func drawSharp(scale px: CGFloat) {
        guard let s = sharp else { return }
        let vis = visibleRect, need = vis.intersection(s.rect)
        guard !need.isNull, need.width > 0, need.height > 0 else { return }
        // The screen's pixels, counted from the corner of what shows.
        let gx = vis.minX * px, gy = vis.minY * px
        func part(_ v: CGFloat) -> CGFloat { ((v - v.rounded()) * 1000).rounded() / 1000 }   // past a whole pixel
        let phase = CGPoint(x: part(gx), y: part(gy))
        if let t = tile, t.scale == px, t.phase == phase && t.area.contains(need) || live {
            t.image.draw(in: t.area, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        guard !live else { return }
        // A margin around what shows, so a short scroll needs no new tile; none when that would be too many pixels.
        var area = vis.insetBy(dx: -vis.width * 0.15, dy: -vis.height * 0.15).intersection(s.rect)
        if area.width * area.height * px * px > 24_000_000 { area = need }
        // On the screen's own pixels, so the tile is not resampled again.
        let x0 = gx + (area.minX * px - gx).rounded(.down), y0 = gy + (area.minY * px - gy).rounded(.down)
        let w = Int((area.maxX * px - x0).rounded(.up)), h = Int((area.maxY * px - y0).rounded(.up))
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let exact = CGRect(x: x0 / px, y: y0 / px, width: CGFloat(w) / px, height: CGFloat(h) / px)
        // The picture's place in the tile's bottom-up pixels.
        var r = CGRect(x: s.rect.minX * px - x0, y: CGFloat(h) + y0 - s.rect.maxY * px,
                       width: s.rect.width * px, height: s.rect.height * px)
        if let own = s.pixels {
            // When each of its pixels covers a whole number of the screen's, it is moved by less than one of them so
            // they line up: 100% shows a screenshot exactly as it was. Its pixels show as squares from 200% on.
            let k = px * s.rect.width / own.width
            if k >= 0.98, abs(k - k.rounded()) < 0.02 {
                r = CGRect(x: r.minX.rounded(), y: r.minY.rounded(), width: own.width * k.rounded(), height: own.height * k.rounded())
            }
            ctx.interpolationQuality = k >= 1.98 ? .none : .high
        }
        s.draw(ctx, r)
        guard let cg = ctx.makeImage() else { return }
        let image = NSImage(cgImage: cg, size: exact.size)
        tile = (px, phase, exact, image)
        image.draw(in: exact, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// Test only: a canvas point to click on the first box mark that shows (its middle), or on the title of the first
    /// popup that shows.
    func demoTarget(popup: Bool) -> (Int, CGPoint)? {
        let vis = visibleRect, z = zoom
        for (i, m) in marks.enumerated() {
            if popup {
                guard m.tool?.shape == .popup, let r = MarkDrawing.parts(shown(m)).first(where: { $0.part == .label })?.rect else { continue }
                let at = CGPoint(x: r.midX / z, y: r.midY / z)
                if vis.contains(at) { return (i, at) }
            } else if m.tool?.shape == .box, vis.contains(m.rect.center) {
                return (i, m.rect.center)
            }
        }
        return nil
    }

    /// The zoom or the scroll changed: the question box and a word being edited follow their mark; the icon picker
    /// closes.
    func viewChanged() {
        placeEditor()
        placeInline()
        if let picker = iconPicker { picker.removeFromSuperview(); iconPicker = nil }
    }

    private func drawHandle(_ p: CGPoint) {
        let z = zoom
        let r = CGRect(x: p.x - 4.5 / z, y: p.y - 4.5 / z, width: 9 / z, height: 9 / z)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: r).fill()
        NSColor.darkGray.setStroke()
        let ring = NSBezierPath(ovalIn: r)
        ring.lineWidth = 1 / z
        ring.stroke()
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
        dragSteps = 0
        Trace.note("picture: down at \(tracePoint(p)) clicks=\(event.clickCount) | \(traceState)")
        defer { Trace.note("   after down | \(traceState)") }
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
        let v = shown(p), seen = marks.map(shown)
        if let i = seen.indices.reversed().first(where: { seen[$0].isButton && near(v, MarkDrawing.iconBadgePoint(seen[$0]), 11) }) {
            openIconPicker(for: i)
            return
        }
        if let i = seen.indices.reversed().first(where: { near(v, MarkDrawing.badgePoint(seen[$0]), 12) }) {
            openEditor(for: i, isNew: false, note: true)
            return
        }
        guard let c = crop else {
            drag = .makingCrop(p)
            return
        }
        if cropping {
            pushUndo()
            if let k = cropHandles(c).firstIndex(where: { near(p, $0, 8 / zoom) }) { drag = .resizingCrop(handle: k) }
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
        case .strike:
            // As tall as words look on the screen now, so its new words sit just above them at any zoom.
            m.start = p; m.end = p
            m.rect = CGRect(x: p.x, y: p.y, width: 0, height: 18 / zoom)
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
        // What was clicked is found in shown units, as the marks are drawn; drags then work on the canvas.
        let v = shown(p), seen = marks.map(shown)
        if let s = selected, s < marks.count {
            let m = seen[s]
            if m.isBoxArrow, let k = m.target.corners.firstIndex(where: { near(v, $0) }) {
                pushUndo()
                marks[s].targetSize = marks[s].target.size
                drag = .resizingTarget(s, corner: k)
                return
            }
            if m.isBoxArrow, near(v, m.end) { pushUndo(); drag = .movingEnd(s); return }
            if let t = m.tool, t.shape.isLine {
                if near(v, m.start) { pushUndo(); drag = .movingStart(s); return }
                if near(v, m.end) { pushUndo(); drag = .movingEnd(s); return }
            } else if m.tool?.shape == .loupe, near(v, MarkDrawing.zoomHandle(m), 9) {
                pushUndo()
                drag = .zooming(s, from: p, start: m.zoom)
                return
            } else if m.tool?.shape != .pen && m.tool?.shape != .text {
                let a = m.area
                let corners = [CGPoint(x: a.minX, y: a.minY), CGPoint(x: a.maxX, y: a.minY),
                               CGPoint(x: a.minX, y: a.maxY), CGPoint(x: a.maxX, y: a.maxY)]
                if let k = corners.firstIndex(where: { near(v, $0) }) {
                    pushUndo()
                    if m.isBoxArrow { marks[s].targetSize = marks[s].target.size }  // the destination keeps its own size
                    drag = .resizing(s, corner: k)
                    return
                }
            }
        }
        if let i = seen.indices.reversed().first(where: { seen[$0].hit(v) }) {
            selected = i
            selectedByHand = true
            pixelSelection = nil
            if let part = MarkDrawing.part(of: seen[i], at: v) {
                if part == .check {
                    pushUndo()
                    marks[i].checked.toggle()
                    needsDisplay = true
                    return
                }
                if !seen[i].rect.contains(v) { editPart(i, part); return }  // the title or the open list: edit at once
                pendingPart = (i, part, p)
            }
            if clicks == 2, marks[i].tool?.shape != .popup, marks[i].tool?.shape != .checkbox, marks[i].tool?.ask != nil {
                openEditor(for: i, isNew: false)
            } else if seen[i].isBoxArrow, !seen[i].rect.insetBy(dx: -6, dy: -6).contains(v), seen[i].target.contains(v) {
                pushUndo()
                drag = .movingTarget(i, p)  // dragging the destination moves only the destination
            } else if seen[i].tool?.shape == .loupe, MarkDrawing.onSpot(seen[i], v) {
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
        dragSteps += 1
        if dragSteps == 1 { Trace.note("picture: first move to \(tracePoint(p)) | \(traceState)") }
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
            case .strike: m.end = CGPoint(x: p.x, y: m.start.y)   // the line stays level
            case .pen: m.points.append(p)
            case .loupe:
                // From the spot to where the big circle goes.
                m.spot = s
                let d = Self.loupeSize / zoom
                m.rect = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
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
            marks[i].start = marks[i].tool?.shape == .strike ? CGPoint(x: p.x, y: marks[i].end.y) : p
        case .movingEnd(let i):
            marks[i].end = marks[i].tool?.shape == .strike ? CGPoint(x: p.x, y: marks[i].start.y) : p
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
            let d = ((p.x - from.x) + (p.y - from.y)) / 2 * zoom
            marks[i].zoom = min(8, max(1.2, start * pow(1.015, d)))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        Trace.note("picture: up at \(tracePoint(point(event))) after \(dragSteps) moves | \(traceState)")
        defer { Trace.note("   after up | \(traceState)") }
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
            if let pp = pendingPart, near(point(event), pp.at, 3 / zoom) { editPart(pp.index, pp.part) }
        case .drawing(var m, _):
            guard let t = m.tool else { break }
            let a = m.area
            var m = m
            if t.shape == .loupe {
                m.zoom = 3
                let s = m.spot ?? m.rect.origin, d = Self.loupeSize / zoom
                if m.spot == nil || hypot(a.midX - s.x, a.midY - s.y) < 6 / zoom {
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
            if (t.shape == .pen && m.points.count < 2) || (t.shape == .strike && a2.width < 6 / zoom)
                || (t.shape != .pen && max(a2.width, a2.height) < 6 / zoom) { break }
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
                else if t.isDraw { openEditor(for: marks.count - 1, isNew: false, note: true) }  // a shape alone says little; Return closes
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
        let host = chrome ?? self
        let shownBadge = MarkDrawing.iconBadgePoint(shown(marks[i]))
        let b = convert(CGPoint(x: shownBadge.x / zoom, y: shownBadge.y / zoom), to: host), size = IconPicker.size, room = host.bounds
        var o = CGPoint(x: b.x - 11, y: b.y + 15)
        o.x = min(max(room.minX + 6, o.x), room.maxX - size.width - 6)
        if o.y + size.height > room.maxY - 6 { o.y = b.y - 15 - size.height }
        let picker = IconPicker(at: o, current: marks[i].icon) { [weak self] id in
            guard let self, i < self.marks.count else { return }
            self.pushUndo()
            self.marks[i].icon = id
            self.iconPicker = nil
            self.needsDisplay = true
        }
        host.addSubview(picker)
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

    /// The wheel over a magnifying circle changes its zoom; anywhere else it scrolls the zoomed view. A trackpad scroll
    /// stays with where it began, so scrolling across a circle doesn't change it.
    override func scrollWheel(with event: NSEvent) {
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            let p = point(event)
            wheelLoupe = marks.indices.reversed().first { marks[$0].tool?.shape == .loupe && MarkDrawing.loupeCircle(marks[$0]).contains(p) }
        }
        guard let i = wheelLoupe, i < marks.count, marks[i].tool?.shape == .loupe else { super.scrollWheel(with: event); return }
        marks[i].zoom = min(8, max(1.2, marks[i].zoom * pow(1.02, event.scrollingDeltaY)))
        needsDisplay = true
    }

    /// A two-finger double tap does nothing: zoom is by pinching, ⌘+ and ⌘−.
    override func smartMagnify(with event: NSEvent) { Trace.note("picture: two-finger double tap") }

    override func rightMouseDown(with event: NSEvent) {
        Trace.note("picture: right button down at \(tracePoint(point(event))) | \(traceState)")
        super.rightMouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        Trace.note("picture: other button down at \(tracePoint(point(event)))")
        super.otherMouseDown(with: event)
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
        // The letter is noted only when it does something here (a tool key or a ⌘ key): never typed words.
        let known = cmd || chars == "v" || chars == "k" || ToolStore.shared.tools.contains { !$0.shortcut.isEmpty && $0.shortcut.lowercased() == chars }
        Trace.note("key code=\(event.keyCode)\(cmd ? " cmd" : "")\(known ? " letter=\(chars)" : "") repeat=\(event.isARepeat) | \(traceState)")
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
        if cmd, let step = Self.zoomStep(for: event) {
            if step == 0 { controller?.zoomWhole() } else { controller?.zoom(by: step) }
            return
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

    /// ⌘+ (or ⌘=) is +1, ⌘− is −1, ⌘0 is 0 (the whole screen); nil for any other key. The keypad's keys count too.
    static func zoomStep(for event: NSEvent) -> Int? {
        switch event.charactersIgnoringModifiers {
        case "+", "=": return 1
        case "-": return -1
        case "0": return 0
        default: break
        }
        switch event.keyCode {
        case 24, 69: return 1
        case 27, 78: return -1
        case 29, 82: return 0
        default: return nil
        }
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
        Trace.note("undo | \(traceState)")
        defer { Trace.note("   after undo | \(traceState)") }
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
        prompt.index = i
        prompt.isNew = isNew
        prompt.field.delegate = self
        (chrome ?? self).addSubview(prompt)
        editor = prompt
        placeEditor()
        needsDisplay = true
        window?.makeFirstResponder(prompt.field)
    }

    /// The question box just under its mark (above it when there is no room), kept on the screen.
    private func placeEditor() {
        guard let prompt = editor, prompt.index < marks.count, let host = prompt.superview else { return }
        let a = convert(unshown(shown(marks[prompt.index]).area), to: host), room = host.bounds, size = prompt.frame.size
        var origin = CGPoint(x: a.minX, y: a.maxY + 8)
        if origin.y + size.height > room.height - 8 { origin.y = a.minY - size.height - 8 }
        origin.x = min(max(8, origin.x), room.width - size.width - 8)
        origin.y = min(max(8, origin.y), room.height - size.height - 8)
        prompt.setFrameOrigin(origin)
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
        guard MarkDrawing.parts(shown(marks[i])).contains(where: { $0.part == part }) else { return }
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
        f.delegate = self
        pushUndo()
        (chrome ?? self).addSubview(f)
        inline = (f, i, part)
        placeInline()
        window?.makeFirstResponder(f)
        f.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    /// The word field right over the word it edits, which keeps its size on the screen at any zoom.
    private func placeInline() {
        guard let e = inline, e.index < marks.count, let host = e.field.superview,
              var r = MarkDrawing.parts(shown(marks[e.index])).last(where: { $0.part == e.part })?.rect else { return }
        if e.part == .label, marks[e.index].tool?.shape == .popup { r = CGRect(x: r.maxX - max(r.width, 110), y: r.minY, width: max(r.width, 110), height: r.height) }
        let h = ceil(e.field.font!.boundingRectForFont.height) + 2
        e.field.frame = convert(unshown(CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h)), to: host)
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
        let room = (e.superview ?? self).bounds
        if e.frame.maxY > room.height - 8 { e.setFrameOrigin(CGPoint(x: e.frame.minX, y: max(8, room.height - 8 - e.frame.height))) }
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
