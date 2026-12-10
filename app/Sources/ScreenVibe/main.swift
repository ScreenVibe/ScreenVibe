import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var magnifier: Magnifier?
    private var picker: AreaPicker?
    private var escRef: EventHotKeyRef?
    private var overlay: OverlayController?
    private var starting = false

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = Self.menubarImage()
            b.toolTip = "ScreenVibe: mark up the screen (⌘⇧6) or the clipboard's picture (⌘⌥⇧6)"
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        Self.moveFromUandI()
        Self.deleteOldMarkups()
        if let i = CommandLine.arguments.firstIndex(of: "--text-block"), i + 5 < CommandLine.arguments.count,
           let img = NSImage(contentsOfFile: CommandLine.arguments[i + 1])?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            // Checks the Text button on a saved picture: the text block around a box (pixels x y width height).
            let n = CommandLine.arguments[(i + 2)...(i + 5)].compactMap { Double($0) }
            let areas = TextGrab.areas(in: img, scale: 1, around: CGRect(x: n[0], y: n[1], width: n[2], height: n[3]))
            if ProcessInfo.processInfo.environment["SCREENVIBE_LINES"] != nil {
                for l in Output.read(img, crop: CGRect(x: 0, y: 0, width: img.width, height: img.height), scale: 1) {
                    print(Int(l.rect.minX), Int(l.rect.minY), Int(l.rect.width), Int(l.rect.height), l.confidence, l.text.prefix(30))
                }
            }
            print(areas.isEmpty ? "Nothing found." : areas.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n"))
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--private"), i + 1 < CommandLine.arguments.count {
            checkPrivate(path: CommandLine.arguments[i + 1])
        }
        registerHotKey()
        Guide.write()
        let args = CommandLine.arguments
        if args.contains("--print-context") {
            // Check what a markup would say about the front app, after a pause to switch apps.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                let c = await ContextGrab.grab()
                print("app=\(c.app) id=\(c.bundleID) window=\(c.window) url=\(c.url ?? "-") doc=\(c.document ?? "-") ask=\(c.browserToAsk ?? "-") ax=\(AXIsProcessTrusted())")
                exit(0)
            }
            return
        }
        if let i = args.firstIndex(of: "--demo"), i + 1 < args.count { demo(path: args[i + 1]) }
        if args.contains("--clip-demo") { clipDemo() }
        if args.contains("--menu-demo") { menuDemo() }
        if let i = args.firstIndex(of: "--designer-demo"), i + 1 < args.count { DesignerWindow.demo(dump: args[i + 1]) }
        if let i = args.firstIndex(of: "--show-text"), i + 2 < args.count, let text = try? String(contentsOfFile: args[i + 1]) {
            // Opens the text window with a file's text and pictures that window alone.
            TextPanel.show(text.components(separatedBy: "\n\n"), on: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let w = NSApp.windows.first(where: { $0 is TextPanel }),
                   let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]) {
                    try? Output.png(img)?.write(to: URL(fileURLWithPath: args[i + 2]))
                }
                exit(0)
            }
        }
        if args.contains("--magnifier-test") {
            // Opens the magnifier, says how many live frames arrived in two seconds, and quits. No picture is kept.
            let m = NSEvent.mouseLocation
            openMagnifier(area: args.contains("--area") ? CGRect(x: m.x - 100, y: m.y - 40, width: 200, height: 80) : nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                if args.contains("--resize") { print(self?.magnifier?.checkAreaFrame() ?? "") }
                print("magnifier frames: \(self?.magnifier?.framesShown ?? -1)")
                exit(0)
            }
        }
    }

    /// Checks Blur private info on a saved picture: prints what it would hide, and writes <picture>-private.png.
    private func checkPrivate(path: String) {
        guard let img = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            print("Could not open \(path)"); exit(1)
        }
        let crop = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        let seen = Output.read(img, crop: crop, scale: 1)
        let spots = Private.find(seen)
        for s in seen { print("read: \(s.text)  →  \(Private.scrub(s.text))") }
        for s in spots { print("hide: \(s.why.rawValue) at \(Int(s.rect.minX)),\(Int(s.rect.minY)) \(Int(s.rect.width))×\(Int(s.rect.height))") }
        print(Private.summary(spots.map(\.why)) ?? "Nothing private found.")
        for u in CommandLine.arguments.dropFirst(CommandLine.arguments.firstIndex(of: path)! + 1) { print("address: \(Private.scrubURL(u))") }
        let out = URL(fileURLWithPath: path).deletingPathExtension().path + "-private.png"
        try? Output.png(Private.cover(img, spots: spots.map(\.rect), crop: crop, scale: 1))?.write(to: URL(fileURLWithPath: out))
        print("Wrote \(out)")
        exit(0)
    }

    /// Opens the overlay on a saved picture instead of the live screen, with sample marks.
    private func demo(path: String) {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil), let screen = NSScreen.main else { return }
        let frozen = Frozen(screen: screen, image: image, scale: CGFloat(image.width) / screen.frame.width, windows: [])
        let o = OverlayController(frozen: frozen)
        o.onClose = { [weak self] in self?.overlay = nil }
        overlay = o
        o.show()
        o.canvas.loadDemo()
        if ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_SPACE"] != nil {
            // Test only: Space down, drag the box 100 points right, Space up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let w = o.window, v = o.canvas
                func ev(_ t: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
                    NSEvent.mouseEvent(with: t, location: v.convert(p, to: nil), modifierFlags: [], timestamp: 0,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                }
                func key(_ t: NSEvent.EventType) -> NSEvent {
                    NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                     context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
                }
                let before = v.crop!
                let c = CGPoint(x: before.midX, y: before.midY)
                w.sendEvent(key(.keyDown))
                w.sendEvent(ev(.leftMouseDown, c))
                w.sendEvent(ev(.leftMouseDragged, CGPoint(x: c.x + 100, y: c.y)))
                w.sendEvent(ev(.leftMouseUp, CGPoint(x: c.x + 100, y: c.y)))
                w.sendEvent(key(.keyUp))
                print("key=\(w.isKeyWindow) responder=\(w.firstResponder === v) before=\(before.origin) after=\(v.crop!.origin)")
                let n = v.marks.count
                v.setTool(ToolStore.shared.tools.first { $0.id == "remove" })
                w.sendEvent(ev(.leftMouseDown, CGPoint(x: c.x, y: c.y)))
                w.sendEvent(ev(.leftMouseDragged, CGPoint(x: c.x + 80, y: c.y + 40)))
                w.sendEvent(ev(.leftMouseUp, CGPoint(x: c.x + 80, y: c.y + 40)))
                print("marks \(n)->\(v.marks.count) tool=\(v.tool?.name ?? "Select") cropping=\(v.cropping)")
                exit(0)
            }
        }
        if ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_SEND"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                // Prints how long the Send window took and the longest the main thread was held meanwhile.
                let start = Date()
                var last = Date(), held: TimeInterval = 0
                let beat = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
                    held = max(held, Date().timeIntervalSince(last)); last = Date()
                }
                if let n = Int(ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_SEND_MARKS"] ?? ""), let c = o.canvas.crop {
                    o.canvas.restore(crop: c, marks: Array(o.canvas.marks.prefix(n)))   // test only: just the first n marks
                }
                o.openSend { w in
                    beat.invalidate()
                    print(String(format: "send window after %.2f s, main thread held at most %.2f s",
                                 Date().timeIntervalSince(start), held))
                    fflush(stdout)
                    var wait = 0.5
                    let env = ProcessInfo.processInfo.environment
                    // Test only: pick a Send to choice by the start of its name, say what the foot shows, and wait longer.
                    if let pick = env["SCREENVIBE_DEMO_SEND_PICK"] { w.pickForTest(pick) }
                    print("Send to: \(w.footForTest)"); fflush(stdout)
                    if let more = Double(env["SCREENVIBE_DEMO_SEND_WAIT"] ?? "") { wait = more }
                    if ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_SEND_ESC"] != nil {
                        // Test only: Esc in the Send window, then says what is still open.
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                    isARepeat: false, keyCode: 53) { NSApp.postEvent(e, atStart: false) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            print("after Esc: Send window open \(w.isVisible), markup open \(o.window.isVisible)"); fflush(stdout)
                            exit(0)
                        }
                        return
                    }
                    if let typed = ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_SEND_TYPE"] {
                        // Test only: 'request|note line|next line' types into the first request and the note, pressing
                        // Shift-Return between note lines and Return at the end. Nothing is sent.
                        w.onSend = { words, _, note, _, _ in
                            print("Return would send. Request 1: \(words.first ?? "")\nNote: \(note)"); fflush(stdout)
                        }
                        let parts = typed.components(separatedBy: "|")
                        func press(shift: Bool) {
                            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                        context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                        isARepeat: false, keyCode: 36) { NSApp.postEvent(e, atStart: false) }
                        }
                        var steps: [() -> Void] = [{ w.typeForTest(field: parts[0].isEmpty ? nil : parts[0], note: nil) }]
                        for (i, line) in parts.dropFirst().enumerated() {
                            if i > 0 { steps.append { press(shift: true) } }
                            steps.append { w.typeForTest(field: nil, note: line) }
                        }
                        steps.append { press(shift: false) }
                        for (i, step) in steps.enumerated() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 * Double(i + 1), execute: step) }
                        wait += 0.2 * Double(steps.count)
                    }
                    // Only ScreenVibe's own Send window is pictured.
                    guard let path = ProcessInfo.processInfo.environment["SCREENVIBE_DUMP_SEND"] else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                        print("at the end: \(w.isVisible ? w.footForTest : "the Send window is closed")"); fflush(stdout)
                        if let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]) {
                            try? Output.png(img)?.write(to: URL(fileURLWithPath: path))
                        }
                        exit(0)
                    }
                }
            }
        }
        if let path = ProcessInfo.processInfo.environment["SCREENVIBE_DUMP_PALETTE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let icons = ProcessInfo.processInfo.environment["SCREENVIBE_DUMP_ICONS"] { o.canvas.dumpIconPicker(to: icons) }
                if let v = o.toolsPalette.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        if ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_SAVE"] != nil, let dump = ProcessInfo.processInfo.environment["SCREENVIBE_DUMP"] {
            // Test only (with SCREENVIBE_DESIGN_DIR): save the sample markup, close it, open it again and picture it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                let c = o.canvas
                if let img = Output.preview(frozen: o.frozen, crop: c.outputArea, marks: c.marks) {
                    MarkupFile.save(frozen: o.frozen, crop: c.outputArea, marks: c.marks, marked: img, how: "copied")
                }
                o.close()
                guard let e = MarkupFile.list().first else { print("nothing saved"); exit(1) }
                print("saved:", e.title, e.how)
                self?.openSaved(e.url)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    if let v = self?.overlay?.canvas, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dump))
                        print("marks:", v.marks.count)
                    }
                    exit(0)
                }
            }
            return
        }
        if let dump = ProcessInfo.processInfo.environment["SCREENVIBE_DUMP"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let v = o.canvas
                if o.demoZoom() {
                    o.demoInput()
                    o.dumpView(to: dump)
                    fflush(stdout)
                    if ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_INPUT"] != nil { exit(0) }   // test only: done
                } else if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dump))
                }
                if ProcessInfo.processInfo.environment["SCREENVIBE_DEMO_COPY"] != nil { o.copyMarkup() }
            }
        }
    }

    /// A click on ScreenVibe's Dock icon (there while the designer is open) brings the designer back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if DesignerWindow.isOpen { DesignerWindow.show() }
        return false
    }

    /// ⌘⇧6 starts a markup from anywhere; ⌘⌥⇧6 marks up the clipboard's picture; ⌘⇧7 opens or closes the magnifier;
    /// ⌘⌥6 opens the UI designer.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            DispatchQueue.main.async {
                let app = NSApp.delegate as? AppDelegate
                if id.id == 5 { app?.startFromClipboard() } else if id.id == 4 { DesignerWindow.show() } else if id.id == 3 { app?.closeMagnifier() } else if id.id == 2 { app?.toggleMagnifier() } else { app?.start() }
            }
            return noErr
        }, 1, &spec, nil, nil)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_6), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: OSType(0x53564942), id: 1),
                                         GetApplicationEventTarget(), 0, &ref)
        var ref7: EventHotKeyRef?
        let status7 = RegisterEventHotKey(UInt32(kVK_ANSI_7), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: OSType(0x53564942), id: 2),
                                          GetApplicationEventTarget(), 0, &ref7)
        var ref6: EventHotKeyRef?
        let status6 = RegisterEventHotKey(UInt32(kVK_ANSI_6), UInt32(cmdKey | optionKey), EventHotKeyID(signature: OSType(0x53564942), id: 4),
                                          GetApplicationEventTarget(), 0, &ref6)
        var refClip: EventHotKeyRef?
        let statusClip = RegisterEventHotKey(UInt32(kVK_ANSI_6), UInt32(cmdKey | optionKey | shiftKey),
                                             EventHotKeyID(signature: OSType(0x53564942), id: 5), GetApplicationEventTarget(), 0, &refClip)
        // Another app holds a key: say so in the icon's tooltip, since the menu still works.
        let taken = [status != noErr ? "⌘⇧6" : nil, statusClip != noErr ? "⌘⌥⇧6" : nil, status7 != noErr ? "⌘⇧7" : nil,
                     status6 != noErr ? "⌘⌥6" : nil].compactMap { $0 }
        if !taken.isEmpty {
            statusItem.button?.toolTip = "ScreenVibe: \(taken.joined(separator: " and ")) \(taken.count == 1 ? "is" : "are") taken by another app."
        }
    }

    func toggleMagnifier() {
        if let m = magnifier { m.close(); return }
        if let p = picker, p.isVisible { p.orderOut(nil); holdEscape(false); return }
        // First drag an area to magnify, or click for the box that shows what's under it.
        let p = AreaPicker { [weak self] area in self?.openMagnifier(area: area) }
        picker = p
        p.show()
        holdEscape(true)
    }

    /// Esc, from any app: closes the magnifier, or stops drawing its area.
    func closeMagnifier() {
        magnifier?.close()
        picker?.orderOut(nil)
        holdEscape(false)
    }

    /// While the magnifier is open, Esc belongs to it, even when another app is in front.
    private func holdEscape(_ on: Bool) {
        if on, escRef == nil {
            RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: OSType(0x53564942), id: 3),
                                GetApplicationEventTarget(), 0, &escRef)
        } else if !on, let r = escRef {
            UnregisterEventHotKey(r)
            escRef = nil
        }
    }

    func openMagnifier(area: CGRect?) {
        let m = Magnifier(area: area)
        m.onClose = { [weak self] in self?.magnifier = nil; self?.holdEscape(false) }
        m.onDenied = { [weak self] in self?.askForPermission() }
        magnifier = m
        m.show()
        holdEscape(true)
    }

    /// A click opens the short list; a right-click or Control-click, the full menu.
    @objc private func clicked() {
        let e = NSApp.currentEvent
        open(e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true ? fullMenu() : shortMenu())
    }

    private func open(_ menu: NSMenu) {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func item(_ title: String, key: String = "", _ with: NSEvent.ModifierFlags = [], _ run: @escaping () -> Void) -> NSMenuItem {
        let i = ClosureMenuItem(title: title, handler: run)
        i.keyEquivalent = key
        i.keyEquivalentModifierMask = with
        return i
    }

    /// Markup screenshot, Markup clipboard image (only while the clipboard holds a picture or PDF) and UI Design.
    private func shortMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(item("Markup screenshot", key: "6", [.command, .shift]) { [weak self] in self?.start() })
        if ClipboardPicture.isThere {
            m.addItem(item("Markup clipboard image", key: "6", [.command, .option, .shift]) { [weak self] in
                self?.startFromClipboard()
            })
        }
        m.addItem(item("UI Design", key: "6", [.command, .option]) { DesignerWindow.show() })
        m.delegate = self
        return m
    }

    private func fullMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(item("Markup screenshot", key: "6", [.command, .shift]) { [weak self] in self?.start() })
        m.addItem(item("Magnifier", key: "7", [.command, .shift]) { [weak self] in self?.toggleMagnifier() })
        m.addItem(item("Edit tools…") { ToolEditorWindow.show() })
        m.addItem(item("UI Design", key: "6", [.command, .option]) { DesignerWindow.show() })
        m.addItem(item("Open the markups folder") {
            let dir = MarkupFile.folder
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        })
        let login = item("Start at login") {
            let s = SMAppService.mainApp
            do { if s.status == .enabled { try s.unregister() } else { try s.register() } }
            catch { NSAlert(error: error).runModal() }
        }
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        m.addItem(.separator())
        m.addItem(item("About ScreenVibe") {
            let credit = NSAttributedString(string: "Created by Hanaan",
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor,
                             .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .center; return p }()])
            NSApp.activate(ignoringOtherApps: true)
            NSApp.orderFrontStandardAboutPanel(options: [.credits: credit])
        })
        m.addItem(item("Quit ScreenVibe") { NSApp.terminate(nil) })
        return m
    }

    /// Markup clipboard image, or ⌘⌥⇧6: the clipboard's picture, or a PDF's first page, in place of the screen.
    func startFromClipboard() {
        guard overlay == nil, !starting else { return }
        let screen = Capture.screenUnderMouse()
        guard let picture = ClipboardPicture.read(), let staged = Capture.stage(picture, on: screen) else {
            Toast.show("No picture or PDF on the clipboard", on: screen)
            return
        }
        let o = OverlayController(frozen: staged.frozen)
        o.onClose = { [weak self] in self?.overlay = nil }
        overlay = o
        o.show()
        o.canvas.restore(crop: staged.crop, marks: [])
        o.usePicture(picture, at: staged.crop)
    }

    /// Test only: Markup clipboard image on the stand-in clipboard (`SCREENVIBE_DEMO_CLIP`). Says where the picture
    /// goes and writes the clean picture to `SCREENVIBE_DUMP_CLEAN`. With `SCREENVIBE_DUMP` it also opens the markup
    /// and pictures it there; without, nothing shows on screen.
    private func clipDemo() {
        let env = ProcessInfo.processInfo.environment
        func report(_ f: Frozen, _ c: CGRect) {
            print("scale \(f.scale), box \(c.origin.x),\(c.origin.y) \(c.width)×\(c.height), screen \(f.image.width)×\(f.image.height) px")
            print("in: \([f.context.app, f.context.window, f.context.document ?? ""].filter { !$0.isEmpty }.joined(separator: " — "))")
            if let path = env["SCREENVIBE_DUMP_CLEAN"], let clean = Output.cleanPicture(frozen: f, crop: c) {
                try? Output.png(clean)?.write(to: URL(fileURLWithPath: path))
            }
        }
        print("clipboard holds a picture: \(ClipboardPicture.isThere)")
        guard let dump = env["SCREENVIBE_DUMP"] else {
            if let p = ClipboardPicture.read(), let s = Capture.stage(p, on: Capture.screenUnderMouse()) {
                report(s.frozen, s.crop)
            } else {
                print("nothing to open")
            }
            exit(0)
        }
        startFromClipboard()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let o = self?.overlay else { print("no markup opened"); exit(0) }
            let v = o.canvas
            report(o.frozen, v.outputArea)
            if o.demoZoom() {
                o.demoInput()
                o.dumpView(to: dump)
            } else if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dump))
            }
            exit(0)
        }
    }

    /// Test only: opens the short list as a click would, says what it holds and which item is lit, closes it and
    /// quits. (macOS won't picture a menu's window, so there is no dump.)
    private func menuDemo() {
        // Whatever happens to the menu, the test copy goes away.
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { print("menu test gave up"); fflush(stdout); exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            let m = shortMenu()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                for i in m.items {
                    let f = i.keyEquivalentModifierMask
                    let keys = (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "") + (f.contains(.command) ? "⌘" : "")
                    print("item: \(i.title)  \(keys)\(i.keyEquivalent)")
                }
                print("lit: \(m.highlightedItem?.title ?? "none")")
                fflush(stdout)
                m.cancelTracking()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
            }
            open(m)
        }
    }

    /// Opens a markup saved in ~/Documents/ScreenVibe/Markups, to change it and send it again.
    func openSaved(_ dir: URL) {
        guard overlay == nil, let screen = NSScreen.main, let saved = MarkupFile.load(dir, on: screen) else { return }
        let o = OverlayController(frozen: saved.frozen)
        o.onClose = { [weak self] in self?.overlay = nil }
        overlay = o
        o.show()
        o.canvas.restore(crop: saved.crop, marks: saved.marks)
    }

    func start() {
        guard overlay == nil, !starting else { return }
        starting = true
        Task { @MainActor in
            defer { starting = false }
            do {
                let context = await ContextGrab.grab()
                let frozen = try await Capture.freeze(context: context)
                let o = OverlayController(frozen: frozen)
                o.onClose = { [weak self] in
                    self?.overlay = nil
                    ContextGrab.askLater(context)
                }
                overlay = o
                o.show()
            } catch {
                askForPermission()
            }
        }
    }

    private func askForPermission() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "ScreenVibe needs permission to see the screen."
        a.informativeText = "Turn on ScreenVibe in System Settings, under Privacy & Security, Screen & System Audio Recording. Then quit ScreenVibe from its menu bar icon and open it again: macOS applies the permission only after a restart."
        a.addButton(withTitle: "Open System Settings")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Markups and inbox folders older than 30 days go, so full-size pictures don't pile up. Checked at launch and daily.
    static func deleteOldMarkups() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        var folders: [URL] = []
        for top in ["markups", "inbox"] {
            let dir = Output.root.appendingPathComponent(top)
            let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            // markups/<time>, inbox/<session>/<time>
            folders += top == "markups" ? items : items.flatMap {
                (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }
        }
        for f in folders {
            if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < cutoff {
                try? fm.removeItem(at: f)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 24 * 3600) { deleteOldMarkups() }
    }

    /// ScreenVibe was called UandI. Carries over its folder (tools, markups) and its settings, once.
    static func moveFromUandI() {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        let old = home.appendingPathComponent(".uandi"), new = home.appendingPathComponent(".screenvibe")
        if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) { try? fm.moveItem(at: old, to: new) }
        let d = UserDefaults.standard
        guard !d.bool(forKey: "movedFromUandI"), let was = UserDefaults(suiteName: "com.slsuite.uandi") else { return }
        for (k, v) in was.dictionaryRepresentation() where d.object(forKey: k) == nil
            && ["tools.", "actions.", "lastSession", "askedAccessibility"].contains(where: { k.hasPrefix($0) }) {
            d.set(v, forKey: k)
        }
        d.set(true, forKey: "movedFromUandI")
    }

    /// The app icon from icon.svg (a dashed screen area with a pointer), cut to its art and drawn as a template image
    /// so it follows the menu bar's light and dark look.
    static func menubarImage() -> NSImage {
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="253.3 216.2 46 46"><path d="M292.6,261.8h-5.9v-2h5.8v2ZM280.9,261.8h-5.8v-2h5.8v2ZM269.3,261.8h-5.8v-2h5.8v2ZM257.3,261.1c-2.1-1.1-3.5-3.2-3.5-5.6h2c0,1.6.9,3.1,2.4,3.8l-.9,1.8ZM298.2,258.2l-1.8-.9c.3-.6.4-1.2.4-1.8v-3.5h2v3.5c0,.9-.2,1.8-.6,2.7ZM255.8,249.7h-2v-5.8h2v5.8ZM298.8,246.2h-2v-5.8h2v5.8ZM255.8,238.1h-2v-5.8h2v5.8ZM298.8,234.6h-2v-5.8h2v5.8ZM255.8,226.4h-2v-3.5c0-1,.2-1.9.6-2.7l1.8.9c-.3.6-.4,1.2-.4,1.8v3.5ZM296.8,222.9c0-1.6-.9-3.1-2.4-3.8l.9-1.8c2.2,1,3.5,3.2,3.5,5.6h-2ZM289.1,218.7h-5.8v-2h5.8v2ZM277.4,218.7h-5.8v-2h5.8v2ZM265.8,218.7h-5.8v-1.8s0-.2,0-.2h5.8s0,2,0,2Z"/><path d="M261.3,225.1l20,20c0,0,.1.2.1.3,0,.2-.2.4-.4.4h-11.1l-7.9,7.9c0,0-.2.1-.3.1h0c-.2,0-.4-.2-.4-.4v-28.4M261.3,222.9c-.3,0-.6,0-.9.2-.8.3-1.4,1.2-1.4,2.1v28.4c0,1.5,1.2,2.7,2.7,2.7s1.4-.3,1.9-.8l7.3-7.3h10.1c1.5,0,2.7-1.2,2.7-2.7s-.3-1.4-.8-1.9l-20-20c-.4-.4-1-.7-1.6-.7h0Z"/></svg>"#
        let img = NSImage(data: Data(svg.utf8)) ?? NSImage()
        img.size = CGSize(width: 18, height: 18)
        img.isTemplate = true
        return img
    }
}

extension AppDelegate: NSMenuDelegate {
    /// The short list opens with Markup screenshot lit, so Return starts it. AppKit has no public call for this.
    func menuWillOpen(_ menu: NSMenu) {
        let light = NSSelectorFromString("highlightItem:")
        guard let first = menu.items.first, menu.responds(to: light) else { return }
        RunLoop.main.perform(inModes: [.eventTracking]) { menu.perform(light, with: first) }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
