import AppKit
import ImageIO
import PDFKit

func fileToolSelftests() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mac-utils-file-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("exports")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("photo.png")
        let context = CGContext(data: nil, width: 100, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 50, height: 60))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); context.fill(CGRect(x: 50, y: 0, width: 50, height: 60))
        try FileConverter.writeImage(context.makeImage()!, to: input, options: FileExportOptions())
        let original = try Data(contentsOf: input)
        let jpeg = try FileConverter.convert([input], into: destination, options: FileExportOptions(format: .jpeg, maxEdge: 40))
        assert(jpeg.map(\.lastPathComponent) == ["photo.jpg"] && jpeg[0].deletingLastPathComponent().path == destination.path, "Exports land in the folder, named after the original")
        let resized = try FileConverter.image(jpeg[0], maxEdge: 0)
        assert(resized.width == 40 && resized.height == 24)
        for format in FileExport.available where format.type != nil {
            let batch = try FileConverter.convert([input], into: destination, options: FileExportOptions(format: format, maxEdge: 40))
            let path = batch[0]
            let result = try FileConverter.image(path, maxEdge: 0)
            assert(result.width == 40 && result.height == 24, "Native \(format.rawValue) encoder round trip")
        }
        let again = try FileConverter.convert([input], into: destination, options: FileExportOptions(format: .jpeg))
        assert(again[0].lastPathComponent == "photo 3.jpg" && FileManager.default.fileExists(atPath: jpeg[0].path), "Repeated exports get the next free name, never overwrite")  // the format loop made "photo 2.jpg"
        let pdfFolder = try FileConverter.convert([input, input], into: destination, options: FileExportOptions(format: .pdf))
        let pdfURL = pdfFolder[0]
        let document = try FileConverter.pdf(pdfURL)
        assert(document.pageCount == 2, "One image per PDF page, in order")
        let lockedURL = root.appendingPathComponent("locked.pdf")
        let lockedData = document.dataRepresentation(options: [PDFDocumentWriteOption.ownerPasswordOption: "test-owner", PDFDocumentWriteOption.userPasswordOption: "test-reader"])!
        try lockedData.write(to: lockedURL)
        do { _ = try FileConverter.pdf(lockedURL); assertionFailure("Locked PDFs must be refused") } catch { }
        let page = document.page(at: 0)!
        let normal = try FileConverter.render(page, dpi: 72, maxEdge: 0)
        assert(normal.width == 100 && normal.height == 60, "PDF dimensions \(normal.width)x\(normal.height)")
        page.rotation = 90
        let rotated = try FileConverter.render(page, dpi: 72, maxEdge: 0)
        assert(rotated.width == 60 && rotated.height == 100, "Rotated PDF dimensions \(rotated.width)x\(rotated.height)")
        for rendered in [normal, rotated] {
            let bitmap = NSBitmapImageRep(cgImage: rendered)
            let colors = (0..<bitmap.pixelsHigh).flatMap { y in
                (0..<bitmap.pixelsWide).compactMap { x in bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) }
            }
            assert(colors.contains { $0.redComponent > 0.8 && $0.blueComponent < 0.2 }, "PDF retains red image content")
            assert(colors.contains { $0.blueComponent > 0.8 && $0.redComponent < 0.2 }, "PDF retains blue image content")
        }
        let merged = try FileConverter.convert([pdfURL, input], into: destination, options: FileExportOptions(format: .pdf))
        let mergedDocument = try FileConverter.pdf(merged[0])
        assert(mergedDocument.pageCount == 3)
        let pages = try FileConverter.convert([pdfURL], into: destination, options: FileExportOptions(format: .png, maxEdge: 200, dpi: 300))
        let pageFiles = pages
        assert(pageFiles.count == 2 && Set(pageFiles.map(\.lastPathComponent)).count == 2)
        let exported = try FileConverter.image(pageFiles[0], maxEdge: 0)
        assert(exported.width == 200 && exported.height == 120)
        let textPDF = root.appendingPathComponent("text.pdf")
        var box = CGRect(x: 0, y: 0, width: 240, height: 100)
        let consumer = CGDataConsumer(url: textPDF as CFURL)!
        let pdfContext = CGContext(consumer: consumer, mediaBox: &box, nil)!
        pdfContext.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: pdfContext, flipped: false)
        NSString(string: "Selectable text survives export").draw(at: NSPoint(x: 10, y: 30), withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
        NSGraphicsContext.restoreGraphicsState()
        pdfContext.endPDFPage(); pdfContext.closePDF()
        let textFolder = try FileConverter.convert([textPDF], into: destination, options: FileExportOptions(format: .text))
        let textURL = textFolder[0]
        let extractedText = try String(contentsOf: textURL, encoding: .utf8)
        assert(extractedText.contains("Selectable text survives export"))
        let before = try FileManager.default.contentsOfDirectory(atPath: destination.path).count
        do { _ = try FileConverter.convert([input], into: destination, options: FileExportOptions(format: .text)); assertionFailure("Images must not masquerade as extracted text") } catch { }
        let after = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        assert(after.count == before, "Failed batches don't publish partial output")
        // Shift-drag drop path: converts straight into the folder and reports with a banner, without opening the Files view
        let tools = FileTools.shared, saved = (tools.files, tools.destination, tools.format)
        let note = root.appendingPathComponent("note.txt"); try "shelf".write(to: note, atomically: true, encoding: .utf8)
        tools.files = []; tools.add([note, input, note])
        assert(tools.files == [note, input] && tools.error == nil, "Shelf keeps any file, once")
        assert(tools.convertible == [input], "Only images/PDFs get converted")
        tools.files = [note]; tools.destination = destination; tools.format = .jpeg
        tools.run([input], quick: true)  // Shift-drag converts its own files and leaves the shelf alone
        let deadline = Date().addingTimeInterval(10)
        while tools.busy && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        assert(tools.error == nil && tools.output.count == 1 && tools.output[0].deletingLastPathComponent().path == destination.path, "Quick convert lands in the folder")
        if Island.enabled { assert(IslandState.shared.banner?.title == "Exported 1 file", "Quick convert shows a banner") }
        assert(!Island.shared.filesOpen, "Quick convert doesn't open the Files view")
        assert(tools.files == [note], "Quick convert doesn't touch the shelf")
        (tools.files, tools.destination, tools.format) = saved
        let unchanged = try Data(contentsOf: input)
        assert(unchanged == original, "Original bytes remain unchanged")
        assert(after.allSatisfy { !$0.hasPrefix(".mac-utils-export-") })
        print("file tools selftests ok: image resize, unique exports, PDF merge/page rasterization/rotation, text extraction, failure cleanup, originals preserved")
    } catch { fatalError("File tools selftest failed: \(error)") }
}
