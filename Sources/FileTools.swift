import AppKit
import ImageIO
import os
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
    var videoEdge = 0   // short edge in px, 0 = original
    var videoLimit = 0  // bytes, 0 = no limit
}

enum FileConverter {
    static func failure(_ text: String) -> NSError { NSError(domain: "MacUtils.Files", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
    static func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }
    static func canConvert(_ url: URL) -> Bool { (try? validate([url])) != nil }
    static func validate(_ urls: [URL]) throws {
        guard !urls.isEmpty else { throw failure("Choose at least one image, PDF or video.") }
        for url in urls {
            guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey]),
                  values.isRegularFile == true, values.isReadable == true else { throw failure("Can't read \(url.lastPathComponent).") }
            guard isPDF(url) || isVideo(url) || CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(CGImageSourceGetType) != nil else { throw failure("\(url.lastPathComponent) isn't a supported image, PDF or video.") }
        }
    }
    static func image(_ url: URL, maxEdge: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int else { throw failure("Couldn't read \(url.lastPathComponent).") }
        let edge = maxEdge > 0 ? min(maxEdge, max(width, height)) : max(width, height)
        let scale = Double(edge) / Double(max(1, max(width, height)))
        guard width > 0, height > 0, Double(width) * Double(height) * scale * scale <= 40_000_000 else { throw failure("\(url.lastPathComponent) is too big at full size. Pick a smaller max size.") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: edge, kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw failure("Couldn't decode \(url.lastPathComponent).") }
        return image
    }
    static func pdf(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else { throw failure("Couldn't read \(url.lastPathComponent).") }
        guard !document.isLocked, document.allowsCopying else { throw failure("\(url.lastPathComponent) is locked.") }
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
        guard w > 0, h > 0, w * h <= 40_000_000 else { throw failure("A page is too big at this resolution. Lower the DPI or max size.") }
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
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw failure("Couldn't write \(url.lastPathComponent).") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: options.quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw failure("Couldn't save \(url.lastPathComponent). Check disk space.") }
    }
    /// Write to a private staging directory; publish only a complete batch, straight into the folder, never replacing anything.
    /// Videos always become MP4s, whatever the image format; `progress` gets a fraction while they encode.
    static func convert(_ urls: [URL], into folder: URL, options: FileExportOptions, progress: (String, Double?) -> Void = { _, _ in },
                        cancelled: () -> Bool = { false }) throws -> [URL] {
        let scope = (urls + [folder]).filter { $0.startAccessingSecurityScopedResource() }
        defer { scope.forEach { $0.stopAccessingSecurityScopedResource() } }
        try validate(urls)
        guard options.maxEdge >= 0, options.maxEdge <= 8192, [72, 150, 300].contains(options.dpi),
              options.quality.isFinite, (0...1).contains(options.quality), FileExport.available.contains(options.format),
              (0...4320).contains(options.videoEdge), options.videoLimit >= 0 else { throw failure("Those export settings aren't supported.") }
        let videos = urls.filter(isVideo), others = urls.filter { !isVideo($0) }
        let staging = folder.appendingPathComponent(".mac-utils-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        var staged: [(url: URL, name: String)] = []
        func stage(_ name: String) -> URL {  // numbered in staging, so two inputs with the same name can't collide
            let url = staging.appendingPathComponent("\(staged.count)-\(name)")
            staged.append((url, name)); return url
        }
        if options.format == .pdf, !others.isEmpty {  // a videos-only batch makes no PDF
            let merged = PDFDocument()
            for (index, url) in others.enumerated() {
                if cancelled() { throw CocoaError(.userCancelled) }
                progress("Adding \(index + 1) of \(others.count): \(url.lastPathComponent)", nil)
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
            try data.write(to: stage("Combined.pdf"), options: .atomic)
        } else {
            for (index, url) in others.enumerated() {
                if cancelled() { throw CocoaError(.userCancelled) }
                let name = url.deletingPathExtension().lastPathComponent
                if isPDF(url) {
                    let document = try pdf(url)
                    if options.format == .text {
                        guard let text = document.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw failure("\(url.lastPathComponent) has no text to copy. Scanned PDFs need OCR.") }
                        try text.write(to: stage(name + ".txt"), atomically: true, encoding: .utf8)
                    } else {
                        for n in 0..<document.pageCount {
                            try autoreleasepool {
                                progress("\(url.lastPathComponent): page \(n + 1) of \(document.pageCount)", nil)
                                guard let page = document.page(at: n) else { throw failure("Couldn't read a PDF page.") }
                                try writeImage(render(page, dpi: options.dpi, maxEdge: options.maxEdge), to: stage("\(name)-page-\(n + 1).\(options.format.ext)"), options: options)
                            }
                        }
                    }
                } else {
                    guard options.format != .text else { throw failure("Text export only works on PDFs.") }
                    try autoreleasepool {
                        progress("Converting \(index + 1) of \(others.count): \(url.lastPathComponent)", nil)
                        try writeImage(image(url, maxEdge: options.maxEdge), to: stage(name + "." + options.format.ext), options: options)
                    }
                }
            }
        }
        for (index, url) in videos.enumerated() {
            let label = videos.count == 1 ? url.lastPathComponent : "\(index + 1) of \(videos.count): \(url.lastPathComponent)"
            progress("Encoding \(label)", 0)
            try exportVideo(url, to: stage(url.deletingPathExtension().lastPathComponent + ".mp4"), shortEdge: options.videoEdge, limit: options.videoLimit,
                            progress: { done, attempt in progress((attempt > 1 ? "Fitting " : "Encoding ") + label, (Double(index) + done) / Double(videos.count)) },
                            cancelled: cancelled)
        }
        return try staged.map { file in
            let base = (file.name as NSString).deletingPathExtension, ext = (file.name as NSString).pathExtension
            for n in 1...10_000 {  // "photo.jpg", then "photo 2.jpg"…; moveItem refuses to overwrite
                let target = folder.appendingPathComponent((n == 1 ? base : "\(base) \(n)") + (ext.isEmpty ? "" : "." + ext))
                guard !FileManager.default.fileExists(atPath: target.path) else { continue }
                do { try FileManager.default.moveItem(at: file.url, to: target); return target } catch CocoaError.fileWriteFileExists { continue }
            }
            throw failure("Couldn't find a free name for \(file.name).")
        }
    }
}

final class FileTools: ObservableObject {
    static let shared = FileTools()
    /// Doubles as the shelf: holds any file, persisted, drag rows back out. Only images, PDFs and videos get converted.
    @Published var files: [URL] = (Prefs.d.stringArray(forKey: "island.shelf") ?? []).map { URL(fileURLWithPath: $0) }
        .filter { FileManager.default.fileExists(atPath: $0.path) } {
        didSet { Prefs.d.set(files.map(\.path), forKey: "island.shelf") }
    }
    var convertible: [URL] { files.filter(FileConverter.canConvert) }  // ponytail: re-sniffs each file per call; cache if shelves get big
    @Published var format = FileExport.png
    @Published var maxEdge = 0
    @Published var quality = 0.85
    @Published var dpi = 150
    @Published var videoEdge = 0
    @Published var videoLimit = 0
    @Published private(set) var busy = false
    @Published private(set) var fraction: Double?  // set while a video encodes
    @Published var message = ""
    @Published var error: String?
    @Published var output: [URL] = []
    @Published var destination: URL?
    private let stop = OSAllocatedUnfairLock(initialState: false)
    static let cancelled = "Cancelled. Nothing was exported."
    var hasVideos: Bool { files.contains(where: FileConverter.isVideo) }
    /// Images and PDFs: what the format, max size and PDF settings apply to.
    var stills: [URL] { convertible.filter { !FileConverter.isVideo($0) } }
    var formats: [FileExport] { let c = stills; return FileExport.available.filter { $0 != .text || (!c.isEmpty && c.allSatisfy(FileConverter.isPDF)) } }
    func add(_ urls: [URL]) {
        guard !busy else { return }
        for url in urls where url.isFileURL && FileManager.default.fileExists(atPath: url.path) && !files.contains(url) { files.append(url) }
        if !formats.contains(format) { format = .png }
        error = nil; output = []; message = ""
    }
    func chooseDestination(then convert: [URL]? = nil, quick: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = "Choose an export folder"
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        Island.shared.present(panel) { if $0 == .OK { self.destination = panel.url; if let convert { self.run(convert, quick: quick) } } }
    }
    /// quick: a Shift-drag drop. Success is a notch banner (click it for Finder); only errors open the Files view.
    /// inputs: defaults to the shelf's convertible files; a Shift-drag passes its own so the shelf is left alone.
    func run(_ inputs: [URL]? = nil, quick: Bool = false) {
        let inputs = inputs ?? convertible
        guard !busy else { return }
        guard !inputs.isEmpty else { error = "Nothing here to convert. Add an image, PDF or video."; return }
        guard let destination else { chooseDestination(then: inputs, quick: quick); return }
        let options = FileExportOptions(format: format, maxEdge: maxEdge, quality: quality, dpi: dpi, videoEdge: videoEdge, videoLimit: videoLimit)
        busy = true; error = nil; output = []; message = "Starting…"; fraction = nil
        if quick, Island.enabled, inputs.contains(where: FileConverter.isVideo) {  // encodes take a while; say it started
            IslandState.shared.show(IslandBanner(icon: "film", tint: .secondary, title: "Exporting \(inputs.count == 1 ? inputs[0].lastPathComponent : "\(inputs.count) videos")…"))
        }
        stop.withLock { $0 = false }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try FileConverter.convert(inputs, into: destination, options: options, progress: { text, fraction in
                    DispatchQueue.main.async { if self.busy && !self.stop.withLock({ $0 }) { self.message = text; self.fraction = fraction } }
                }, cancelled: { self.stop.withLock { $0 } })
            }
            DispatchQueue.main.async {
                self.busy = false; self.fraction = nil
                switch result {
                case .success(let output):
                    let summary = "Exported \(output.count) file\(output.count == 1 ? "" : "s")"
                    let bytes = output.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                    self.output = output; self.message = "\(summary), \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)). Originals unchanged."
                    if quick {
                        if Island.enabled {
                            IslandState.shared.show(IslandBanner(icon: "checkmark.circle.fill", tint: .green, title: summary,
                                                                 subtitle: output.count == 1 ? output[0].lastPathComponent : destination.lastPathComponent,
                                                                 action: { NSWorkspace.shared.activateFileViewerSelecting(output) }))
                        } else { NSWorkspace.shared.activateFileViewerSelecting(output) }
                    }
                case .failure(CocoaError.userCancelled):
                    self.message = FileTools.cancelled
                case .failure(let error):
                    if quick { self.add(inputs); Island.shared.openFiles() }  // add() clears error, so set it after
                    self.error = error.localizedDescription; self.message = ""
                }
            }
        }
    }
    /// Stops at the next frame or file; the half-done batch is thrown away.
    func cancel() { guard busy else { return }; stop.withLock { $0 = true }; message = "Cancelling…"; fraction = nil }
    @discardableResult func receive(_ providers: [NSItemProvider], preset: DropPreset? = nil) -> Bool {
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
            guard !urls.isEmpty else { self.error = "Couldn't read those files."; return }
            guard let preset else { self.add(urls); return }
            preset.apply(self)
            do { try FileConverter.validate(urls); self.run(urls, quick: true) } catch { self.add(urls); self.error = error.localizedDescription; Island.shared.openFiles() }
        }
        return true
    }
}
