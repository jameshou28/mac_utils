import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum FileExport: String, CaseIterable, Identifiable {
    case png = "PNG", jpeg = "JPEG", heic = "HEIC", tiff = "TIFF", pdf = "PDF", text = "PDF text"
    var id: String { rawValue }
    var ext: String { switch self { case .jpeg: "jpg"; case .text: "txt"; default: rawValue.lowercased() } }
    var type: UTType? { switch self { case .png: .png; case .jpeg: .jpeg; case .heic: .heic; case .tiff: .tiff; default: nil } }
    static var available: [FileExport] {
        let encoders = CGImageDestinationCopyTypeIdentifiers() as! [String]
        return allCases.filter { $0.type.map { encoders.contains($0.identifier) } ?? true }
    }
}

struct FileExportOptions {
    var format = FileExport.png
    var maxEdge = 0
    var quality = 0.85
    var dpi = 150
}

enum FileConverter {
    static func failure(_ text: String) -> NSError { NSError(domain: "MacUtils.Files", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
    static func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }
    static func validate(_ urls: [URL]) throws {
        guard !urls.isEmpty else { throw failure("Choose at least one image or PDF.") }
        for url in urls {
            guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey]),
                  values.isRegularFile == true, values.isReadable == true else { throw failure("\(url.lastPathComponent) is not a readable file. Choose images or PDFs, not folders.") }
            guard isPDF(url) || CGImageSourceCreateWithURL(url as CFURL, nil) != nil else { throw failure("\(url.lastPathComponent) isn't a supported image or PDF.") }
        }
    }
    static func image(_ url: URL, maxEdge: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int else { throw failure("Couldn't read \(url.lastPathComponent).") }
        let edge = maxEdge > 0 ? min(maxEdge, max(width, height)) : max(width, height)
        let scale = Double(edge) / Double(max(1, max(width, height)))
        guard width > 0, height > 0, Double(width) * Double(height) * scale * scale <= 40_000_000 else { throw failure("\(url.lastPathComponent) is too large to export at original size. Choose a smaller maximum edge.") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: edge, kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw failure("Couldn't decode \(url.lastPathComponent).") }
        return image
    }
    static func pdf(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { throw failure("Couldn't read \(url.lastPathComponent).") }
        guard !document.isLocked, document.allowsCopying else { throw failure("\(url.lastPathComponent) is locked or restricts copying. Use an authorized, unlocked copy.") }
        return document
    }
    static func render(_ page: PDFPage, dpi: Int, maxEdge: Int) throws -> CGImage {
        let bounds = page.bounds(for: .mediaBox)
        guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { throw failure("A PDF page has invalid dimensions.") }
        let rotated = page.rotation % 180 != 0
        let size = rotated ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        var scale = CGFloat(dpi) / 72
        if maxEdge > 0 { scale = min(scale, CGFloat(maxEdge) / max(size.width, size.height)) }
        let w = ceil(size.width * scale), h = ceil(size.height * scale)
        guard w > 0, h > 0, w * h <= 40_000_000 else { throw failure("A PDF page is too large at this resolution. Choose a lower DPI or maximum edge.") }
        guard let context = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw failure("Couldn't allocate the PDF page image.") }
        context.setFillColor(CGColor.white); context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: context)
        guard let image = context.makeImage() else { throw failure("Couldn't render the PDF page.") }
        return image
    }
    static func writeImage(_ image: CGImage, to url: URL, options: FileExportOptions) throws {
        guard let type = options.format.type else { throw failure("Choose an image output format.") }
        var image = image
        if options.format == .jpeg {
            guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw failure("Couldn't flatten the JPEG background.") }
            let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(CGColor.white); context.fill(rect); context.draw(image, in: rect)
            guard let flattened = context.makeImage() else { throw failure("Couldn't create the JPEG image.") }
            image = flattened
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw failure("Couldn't create \(url.lastPathComponent). Check the output folder permissions.") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: options.quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw failure("Couldn't finish \(url.lastPathComponent). Check disk space or try a different output format.") }
    }
    /// Write to a private staging directory; publish only a complete batch and never replace originals.
    static func convert(_ urls: [URL], into folder: URL, options: FileExportOptions, progress: (String) -> Void = { _ in }) throws -> URL {
        let scope = (urls + [folder]).filter { $0.startAccessingSecurityScopedResource() }
        defer { scope.forEach { $0.stopAccessingSecurityScopedResource() } }
        try validate(urls)
        guard options.maxEdge >= 0, options.maxEdge <= 8192, [72, 150, 300].contains(options.dpi),
              options.quality.isFinite, (0...1).contains(options.quality), FileExport.available.contains(options.format) else { throw failure("Choose a supported format, size, quality and DPI.") }
        let staging = folder.appendingPathComponent(".mac-utils-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        if options.format == .pdf {
            let merged = PDFDocument()
            for (index, url) in urls.enumerated() {
                progress("Adding \(index + 1) of \(urls.count): \(url.lastPathComponent)")
                if isPDF(url) {
                    let document = try pdf(url)
                    for n in 0..<document.pageCount {
                        guard let page = document.page(at: n)?.copy() as? PDFPage else { throw failure("Couldn't copy a page from \(url.lastPathComponent).") }
                        merged.insert(page, at: merged.pageCount)
                    }
                } else {
                    let cg = try image(url, maxEdge: options.maxEdge)
                    let width = min(CGFloat(cg.width), 612)
                    let image = NSImage(cgImage: cg, size: NSSize(width: width, height: width * CGFloat(cg.height) / CGFloat(cg.width)))
                    guard let page = PDFPage(image: image) else { throw failure("Couldn't add \(url.lastPathComponent) to the PDF.") }
                    merged.insert(page, at: merged.pageCount)
                }
            }
            guard let data = merged.dataRepresentation() else { throw failure("Couldn't create the combined PDF.") }
            try data.write(to: staging.appendingPathComponent("Combined.pdf"), options: .atomic)
        } else {
            for (index, url) in urls.enumerated() {
                let name = "\(index + 1)-" + url.deletingPathExtension().lastPathComponent
                if isPDF(url) {
                    let document = try pdf(url)
                    if options.format == .text {
                        guard let text = document.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw failure("\(url.lastPathComponent) has no selectable text. Scanned PDFs need OCR, which isn't included yet.") }
                        try text.write(to: staging.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
                    } else {
                        for n in 0..<document.pageCount {
                            try autoreleasepool {
                                progress("\(url.lastPathComponent): page \(n + 1) of \(document.pageCount)")
                                guard let page = document.page(at: n) else { throw failure("Couldn't read a PDF page.") }
                                try writeImage(render(page, dpi: options.dpi, maxEdge: options.maxEdge), to: staging.appendingPathComponent("\(name)-page-\(n + 1).\(options.format.ext)"), options: options)
                            }
                        }
                    }
                } else {
                    guard options.format != .text else { throw failure("Text export requires PDFs with selectable text.") }
                    try autoreleasepool {
                        progress("Converting \(index + 1) of \(urls.count): \(url.lastPathComponent)")
                        try writeImage(image(url, maxEdge: options.maxEdge), to: staging.appendingPathComponent(name + "." + options.format.ext), options: options)
                    }
                }
            }
        }
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let output = folder.appendingPathComponent("Mac Utils Export \(stamp) \(UUID().uuidString.prefix(6))")
        try FileManager.default.moveItem(at: staging, to: output)
        return output
    }
}

final class FileTools: ObservableObject {
    static let shared = FileTools()
    @Published var files: [URL] = []
    @Published var format = FileExport.png
    @Published var maxEdge = 0
    @Published var quality = 0.85
    @Published var dpi = 150
    @Published private(set) var busy = false
    @Published var message = ""
    @Published var error: String?
    @Published var output: URL?
    @Published var destination: URL?
    var formats: [FileExport] { FileExport.available.filter { $0 != .text || (!files.isEmpty && files.allSatisfy(FileConverter.isPDF)) } }
    func add(_ urls: [URL]) {
        guard !busy else { return }
        do {
            try FileConverter.validate(urls)
            for url in urls where !files.contains(url) { files.append(url) }
            if !formats.contains(format) { format = .png }
            error = nil; output = nil; message = ""
        } catch { self.error = error.localizedDescription }
    }
    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .pdf]; panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.begin { if $0 == .OK { self.add(panel.urls) } }
    }
    func chooseDestination(then convert: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder for exported copies"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.begin { if $0 == .OK { self.destination = panel.url; if convert { self.run() } } }
    }
    func run() {
        guard !busy, !files.isEmpty else { return }
        guard let destination else { chooseDestination(then: true); return }
        let inputs = files, options = FileExportOptions(format: format, maxEdge: maxEdge, quality: quality, dpi: dpi)
        busy = true; error = nil; output = nil; message = "Preparing export…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try FileConverter.convert(inputs, into: destination, options: options) { text in DispatchQueue.main.async { self.message = text } } }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let output): self.output = output; self.message = "Exported \(inputs.count) file\(inputs.count == 1 ? "" : "s"). Originals unchanged."
                case .failure(let error): self.error = error.localizedDescription; self.message = ""
                }
            }
        }
    }
    @discardableResult func receive(_ providers: [NSItemProvider], convertTo format: FileExport? = nil) -> Bool {
        guard !busy, !providers.isEmpty else { return false }
        let group = DispatchGroup(), lock = NSLock()
        var loaded: [Int: URL] = [:]
        for (index, provider) in providers.enumerated() where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.lock(); loaded[index] = url; lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !self.busy else { return }
            let urls = loaded.keys.sorted().compactMap { loaded[$0] }
            guard !urls.isEmpty else { self.error = "Couldn't read the dropped files. Try Choose files."; return }
            if let format { self.files = []; self.format = format }
            self.add(urls)
            if format != nil, self.error == nil { self.run() }
        }
        return true
    }
}
