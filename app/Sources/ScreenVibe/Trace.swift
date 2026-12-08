import AppKit

/// A short record of what happened in each markup: clicks, keys that pick a tool, tool and crop changes. No pictures
/// and no typed words. One file per markup in ~/.screenvibe/trace, the newest twenty kept, so a report like "the crop
/// reset by itself" can be read back afterwards.
enum Trace {
    private static let queue = DispatchQueue(label: "screenvibe.trace")
    private static var handle: FileHandle?
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static var folder: URL {
        if let t = ProcessInfo.processInfo.environment["SCREENVIBE_TRACE_DIR"] { return URL(fileURLWithPath: t) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".screenvibe/trace")
    }

    static func name(_ t: NSEvent.EventType) -> String {
        switch t {
        case .leftMouseDown: return "press"
        case .leftMouseUp: return "release"
        case .rightMouseDown: return "right press"
        case .otherMouseDown: return "other press"
        default: return "event \(t.rawValue)"
        }
    }

    /// A new markup: a new file. Test runs keep none unless `SCREENVIBE_TRACE_DIR` names a folder.
    static func begin() {
        if ProcessInfo.processInfo.environment["SCREENVIBE_TRACE_DIR"] == nil,
           CommandLine.arguments.contains(where: { $0.hasSuffix("-demo") || $0 == "--demo" }) { return }
        let now = Date()
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyy-MM-dd_HHmmss"
            let url = folder.appendingPathComponent("\(stamp.string(from: now)).txt")
            fm.createFile(atPath: url.path, contents: nil)
            try? handle?.close()
            handle = try? FileHandle(forWritingTo: url)
            let old = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
            for name in old.dropLast(20) { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }

    static func note(_ words: @autoclosure () -> String) {
        let line = "\(clock.string(from: Date())) \(words())\n"
        queue.async { handle?.write(Data(line.utf8)) }
    }

    /// Test only: everything written so far is on disk.
    static func flush() { queue.sync {} }
}
