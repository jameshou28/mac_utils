import AppKit
import AVFoundation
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
        let savedVideo = (tools.videoEdge, tools.videoLimit)
        DropPreset.video.first { $0.label == "720p" }!.apply(tools)
        assert(tools.videoEdge == 720 && tools.videoLimit == 0, "A size preset clears the file-size cap")
        DropPreset.video.first { $0.label == "≤ 10 MB" }!.apply(tools)
        assert(tools.videoEdge == 0 && tools.videoLimit == 10_000_000, "A cap preset keeps the original resolution")
        assert(!DropPreset.stills(pdfOnly: false).contains { $0.label == FileExport.text.rawValue } && DropPreset.stills(pdfOnly: true).contains { $0.label == FileExport.text.rawValue }, "PDF text only for PDFs")
        (tools.videoEdge, tools.videoLimit) = savedVideo
        let unchanged = try Data(contentsOf: input)
        assert(unchanged == original, "Original bytes remain unchanged")
        assert(after.allSatisfy { !$0.hasPrefix(".mac-utils-export-") })
        try videoSelftests(root: root, destination: destination)
        print("file tools selftests ok: image resize, unique exports, PDF merge/page rasterization/rotation, text extraction, failure cleanup, originals preserved, video resize/rotation/fit-under/cancel")
    } catch { fatalError("File tools selftest failed: \(error)") }
}

private func videoSelftests(root: URL, destination: URL) throws {
    let clip = root.appendingPathComponent("clip.mov"), portrait = root.appendingPathComponent("portrait.mov"), noisy = root.appendingPathComponent("noisy.mov")
    try makeTestVideo(clip, width: 640, height: 360, seconds: 2, tone: true)
    try makeTestVideo(portrait, width: 640, height: 360, seconds: 1, rotate: true)
    try makeTestVideo(noisy, width: 1280, height: 720, seconds: 2, noise: true, bitrate: 30_000_000)
    let original = try Data(contentsOf: clip)
    assert(FileConverter.isVideo(clip) && !FileConverter.isVideo(root.appendingPathComponent("photo.png")) && FileConverter.canConvert(clip), "Movies are recognized")
    func info(_ url: URL) throws -> (display: CGSize, natural: CGSize, seconds: Double, audio: Int, h264: Bool) {
        try FileConverter.blocking {
            let asset = AVURLAsset(url: url)
            let video = try await asset.loadTracks(withMediaType: .video).first!
            let (natural, transform, formats) = try await video.load(.naturalSize, .preferredTransform, .formatDescriptions)
            let shown = natural.applying(transform)
            return (CGSize(width: abs(shown.width).rounded(), height: abs(shown.height).rounded()), natural, try await asset.load(.duration).seconds,
                    try await asset.loadTracks(withMediaType: .audio).count, formats.first.map(CMFormatDescriptionGetMediaSubType) == kCMVideoCodecType_H264)
        }
    }
    // resize keeps the aspect ratio, sound and length, and makes an H.264 MP4 named after the original
    let small = try FileConverter.convert([clip], into: destination, options: FileExportOptions(videoEdge: 240))
    let smallInfo = try info(small[0])
    assert(small.map(\.lastPathComponent) == ["clip.mp4"], "Video exports as name.mp4")
    assert(smallInfo.display == CGSize(width: 426, height: 240) && smallInfo.h264, "Scaled to 240p, H.264: \(smallInfo)")
    assert(smallInfo.audio == 1 && abs(smallInfo.seconds - 2) < 0.15, "Audio and duration survive: \(smallInfo)")
    // a phone video stays upright: the encoded frame is scaled, the rotation carried over
    let upright = try info(FileConverter.convert([portrait], into: destination, options: FileExportOptions(videoEdge: 240))[0])
    assert(upright.display == CGSize(width: 240, height: 426) && upright.natural == CGSize(width: 426, height: 240), "Portrait stays portrait: \(upright)")
    // never upscaled
    let same = try info(FileConverter.convert([clip], into: destination, options: FileExportOptions(videoEdge: 1080))[0])
    assert(same.display == CGSize(width: 640, height: 360), "No upscaling: \(same)")
    // fit under: a hard-to-compress clip comes out under the limit
    let limit = 600_000
    let fitted = try FileConverter.convert([noisy], into: destination, options: FileExportOptions(videoLimit: limit))
    let fittedSize = try fitted[0].resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max
    assert(fittedSize <= limit && fittedSize > limit / 4, "Fit under \(limit): got \(fittedSize)")
    // the plan: tight budgets drop resolution, hopeless ones say so, and nothing spends more bits than the source
    let tight = try FileConverter.videoPlan(natural: CGSize(width: 1920, height: 1080), fps: 30, duration: 60, sourceBitrate: 0,
                                            shortEdge: 0, limit: 10_000_000, hasAudio: true, name: "a.mov")
    assert(tight.width == 1280 && tight.height == 720 && tight.audioBitrate == 128_000, "10 MB for a minute of 1080p → 720p: \(tight)")
    let thrifty = try FileConverter.videoPlan(natural: CGSize(width: 1920, height: 1080), fps: 30, duration: 60, sourceBitrate: 1_000_000,
                                              shortEdge: 0, limit: 0, hasAudio: false, name: "a.mov")
    assert(thrifty.videoBitrate == 1_000_000 && thrifty.width == 1920, "Re-encoding never outspends the source: \(thrifty)")
    let near = FileConverter.refit(tight, size: 10_500_000, limit: 10_000_000), far = FileConverter.refit(tight, size: 40_000_000, limit: 10_000_000)
    assert(near?.width == 1280 && near!.videoBitrate < tight.videoBitrate, "A near miss lowers the bitrate: \(String(describing: near))")
    assert(far.map { $0.width < 1280 && $0.videoBitrate == tight.videoBitrate } == true, "A big miss shrinks the frame: \(String(describing: far))")
    assert(FileConverter.refit(FileConverter.VideoPlan(width: 256, height: 144, videoBitrate: 200_000, audioBitrate: 0), size: 4_000_000, limit: 1_000_000) == nil, "Gives up below 144p")
    do { _ = try FileConverter.videoPlan(natural: CGSize(width: 1920, height: 1080), fps: 30, duration: 36_000, sourceBitrate: 0,
                                         shortEdge: 0, limit: 10_000_000, hasAudio: true, name: "a.mov"); assertionFailure("Ten hours can't fit in 10 MB") } catch { }
    // a videos-only batch in PDF mode makes MP4s and no empty PDF; cancelling publishes nothing
    let before = Set(try FileManager.default.contentsOfDirectory(atPath: destination.path))
    let pdfMode = try FileConverter.convert([portrait], into: destination, options: FileExportOptions(format: .pdf, videoEdge: 240))
    assert(pdfMode.count == 1 && pdfMode[0].pathExtension == "mp4", "No Combined.pdf for videos")
    do { _ = try FileConverter.convert([clip], into: destination, options: FileExportOptions(), cancelled: { true }); assertionFailure("Cancel must stop") }
    catch CocoaError.userCancelled { } catch { assertionFailure("Cancel throws userCancelled, not \(error)") }
    let after = Set(try FileManager.default.contentsOfDirectory(atPath: destination.path))
    assert(after.subtracting(before) == [pdfMode[0].lastPathComponent], "A cancelled batch leaves nothing behind")
    let unchanged = try Data(contentsOf: clip)
    assert(unchanged == original, "The original video is untouched")
}

/// A test movie: red and blue halves (or noise), an optional 440 Hz mono tone, optionally recorded sideways like a phone.
private func makeTestVideo(_ url: URL, width: Int, height: Int, seconds: Double, rotate: Bool = false, noise: Bool = false, tone: Bool = false,
                           bitrate: Int = 2_000_000) throws {
    let fps: Int32 = 30, rate = 44_100
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                                                                     AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate]])
    video.expectsMediaDataInRealTime = false
    if rotate { video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0) }
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
    writer.add(video)
    var audio: AVAssetWriterInput?, format: CMAudioFormatDescription?
    if tone {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
        input.expectsMediaDataInRealTime = false
        writer.add(input); audio = input
        var asbd = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    }
    guard writer.startWriting() else { throw writer.error ?? FileConverter.failure("test writer") }
    writer.startSession(atSourceTime: .zero)
    let frames = Int(seconds * Double(fps)), totalSamples = Int(seconds * Double(rate)), chunk = 1024
    var frame = 0, sampled = audio == nil ? totalSamples : 0
    let deadline = Date().addingTimeInterval(30)
    while frame < frames || sampled < totalSamples {  // feed whichever input is ready: the writer interleaves audio ahead of video
        guard writer.status == .writing, Date() < deadline else { throw writer.error ?? FileConverter.failure("test writer stalled") }
        var moved = false
        if frame < frames, video.isReadyForMoreMediaData {
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let pixels = buffer!
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = CVPixelBufferGetBaseAddress(pixels)!, row = CVPixelBufferGetBytesPerRow(pixels)
            if noise { arc4random_buf(base, row * height) } else {
                for y in 0..<height {
                    let line = base.advanced(by: y * row).assumingMemoryBound(to: UInt32.self)
                    for x in 0..<width { line[x] = x < width / 2 ? 0xFFFF_0000 : 0xFF00_00FF }  // BGRA in memory: opaque red, opaque blue
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else { throw writer.error ?? FileConverter.failure("test frame") }
            frame += 1; moved = true
            if frame == frames { video.markAsFinished() }
        }
        if let audio, let format, sampled < totalSamples, audio.isReadyForMoreMediaData {
            let count = min(chunk, totalSamples - sampled), start = sampled
            let samples = (0..<count).map { Int16(sin(Double(start + $0) * 2 * .pi * 440 / Double(rate)) * 8000) }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil, customBlockSource: nil,
                                               offsetToData: 0, dataLength: count * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            _ = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: count * 2) }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format, sampleCount: count,
                                                                 presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(rate)),
                                                                 packetDescriptions: nil, sampleBufferOut: &sample)
            guard audio.append(sample!) else { throw writer.error ?? FileConverter.failure("test audio") }
            sampled += count; moved = true
            if sampled == totalSamples { audio.markAsFinished() }
        }
        if !moved { Thread.sleep(forTimeInterval: 0.002) }
    }
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    guard writer.status == .completed else { throw writer.error ?? FileConverter.failure("test writer finish") }
}
