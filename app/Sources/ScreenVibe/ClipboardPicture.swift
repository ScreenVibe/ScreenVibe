import AppKit
import UniformTypeIdentifiers

/// The clipboard's picture, for "Markup clipboard image": a copied picture, a copied PDF (its first page), or a copied
/// picture or PDF file.
enum ClipboardPicture {
    struct Found {
        /// Its own size on screen: a bitmap's pixels at its dots per inch, a PDF page's points.
        let points: CGSize
        /// A bitmap's pixels. A PDF page has none: it draws sharp at any size.
        let pixels: CGSize?
        /// Draws it into a rect of a bottom-up context.
        let draw: (CGContext, CGRect) -> Void
        var isPDF = false
        var pages = 1
        var file: URL?

        /// What the markup says it shows, in place of the front app and window.
        var context: FrontContext {
            FrontContext(app: isPDF ? "Clipboard PDF" : "Clipboard image", window: pages > 1 ? "page 1 of \(pages)" : "",
                         document: file?.path)
        }
    }

    /// The clipboard. Tests name a file to stand in for it (`SCREENVIBE_DEMO_CLIP`, or `none` for an empty one; with
    /// `SCREENVIBE_DEMO_CLIP_FILE` it is there as a copied file), so the real clipboard is never touched.
    private static let board: NSPasteboard = {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SCREENVIBE_DEMO_CLIP"] else { return .general }
        let pb = NSPasteboard.withUniqueName()
        let url = URL(fileURLWithPath: path)
        if path == "none" {
            pb.clearContents()
        } else if env["SCREENVIBE_DEMO_CLIP_FILE"] != nil {
            pb.clearContents()
            pb.writeObjects([url as NSURL])
        } else if let data = try? Data(contentsOf: url), let type = UTType(filenameExtension: url.pathExtension) {
            pb.declareTypes([NSPasteboard.PasteboardType(type.identifier)], owner: nil)
            pb.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        }
        return pb
    }()

    private static let kinds = [UTType.image.identifier, UTType.pdf.identifier]
    private static let files: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    private static let pictureFiles: [NSPasteboard.ReadingOptionKey: Any] =
        [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: kinds]

    /// Whether the clipboard holds a picture or PDF. Finder puts a copied file's icon on the clipboard too, so a
    /// copied file counts only when the file itself is one.
    static var isThere: Bool {
        if board.canReadObject(forClasses: [NSURL.self], options: files) {
            return board.canReadObject(forClasses: [NSURL.self], options: pictureFiles)
        }
        return board.canReadItem(withDataConformingToTypes: kinds)
    }

    static func read() -> Found? {
        let pb = board
        if pb.canReadObject(forClasses: [NSURL.self], options: files) {
            guard let url = (pb.readObjects(forClasses: [NSURL.self], options: pictureFiles) as? [URL])?.first,
                  let data = try? Data(contentsOf: url) else { return nil }
            let isPDF = UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
            var found = isPDF ? pdf(data) : bitmap(data)
            found?.file = url
            return found
        }
        // A copy from a drawing app carries both; the PDF stays sharp.
        if let data = pb.data(forType: .pdf), let found = pdf(data) { return found }
        for type in pb.types ?? [] where UTType(type.rawValue)?.conforms(to: .image) == true {
            if let data = pb.data(forType: type), let found = bitmap(data) { return found }
        }
        return nil
    }

    private static func bitmap(_ data: Data) -> Found? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let turned = (props[kCGImagePropertyOrientation] as? Int ?? 1) != 1
        // A photo saved on its side: let ImageIO turn it upright.
        let image: CGImage? = turned
            ? CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(props[kCGImagePropertyPixelWidth] as? Int ?? 0,
                                                         props[kCGImagePropertyPixelHeight] as? Int ?? 0)] as CFDictionary)
            : CGImageSourceCreateImageAtIndex(src, 0, nil)
        guard let image, image.width > 0, image.height > 0 else { return nil }
        let dpi = (props[kCGImagePropertyDPIWidth] as? Double).flatMap { $0 >= 1 ? $0 : nil } ?? 72
        let pixels = CGSize(width: image.width, height: image.height)
        let clear = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        return Found(points: CGSize(width: pixels.width * 72 / dpi, height: pixels.height * 72 / dpi), pixels: pixels) { ctx, r in
            // See-through parts show white, like paper, not the dark screen.
            if clear { ctx.setFillColor(.white); ctx.fill(r) }
            ctx.draw(image, in: r)
        }
    }

    private static func pdf(_ data: Data) -> Found? {
        guard let provider = CGDataProvider(data: data as CFData), let doc = CGPDFDocument(provider),
              let page = doc.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let sideways = (page.rotationAngle / 90) % 2 != 0
        let size = sideways ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        var found = Found(points: size, pixels: nil) { ctx, r in
            ctx.saveGState()
            ctx.setFillColor(.white)
            ctx.fill(r)
            ctx.clip(to: r)
            ctx.translateBy(x: r.minX, y: r.minY)
            ctx.scaleBy(x: r.width / size.width, y: r.height / size.height)
            // The page's own turn and offset; the scale above does the sizing, since this never enlarges.
            ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0,
                                                     preserveAspectRatio: true))
            ctx.drawPDFPage(page)
            ctx.restoreGState()
        }
        found.isPDF = true
        found.pages = doc.numberOfPages
        return found
    }
}
