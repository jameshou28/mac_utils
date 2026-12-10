import AVFoundation
import UniformTypeIdentifiers

/// Video resizing for File Tools: any movie AVFoundation reads → H.264/AAC MP4, optionally smaller and under a size limit.
extension FileConverter {
    /// Short-edge sizes offered for video (2160 = 4K). 0 keeps the original size.
    static let videoEdges = [2160, 1080, 720, 480]
    /// "Fit under" limits offered, in bytes (decimal MB, like Finder). 0 = no limit.
    static let videoLimits = [10, 25, 50, 100].map { $0 * 1_000_000 }

    private static let movieTypes = AVURLAsset.audiovisualContentTypes.filter { $0.conforms(to: .movie) }
    static func isVideo(_ url: URL) -> Bool {
        guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension) else { return false }
        return movieTypes.contains { type.conforms(to: $0) }
    }

    struct VideoPlan: Equatable {
        var width: Int, height: Int  // natural (unrotated) orientation, even
        var videoBitrate: Int, audioBitrate: Int
    }

    /// Picks output size and bitrates. `natural` is the encoded frame size; the short edge is the same however the track is rotated.
    /// Never upscales and never spends more bits than the source. With a limit, drops resolution until the budget looks decent.
    static func videoPlan(natural: CGSize, fps: Double, duration: Double, sourceBitrate: Double,
                          shortEdge: Int, limit: Int, hasAudio: Bool, name: String) throws -> VideoPlan {
        let w = Double(natural.width), h = Double(natural.height), short = min(w, h)
        guard w >= 2, h >= 2, duration > 0, duration.isFinite else { throw failure("\(name) has no playable video.") }
        let fps = fps.isFinite && fps >= 1 ? min(fps, 120) : 30
        let cap = shortEdge > 0 ? min(Double(shortEdge), short) : short
        func pixels(_ edge: Double) -> Double { let s = edge / short; return w * s * h * s }
        // ponytail: 0.1 bits per pixel is a decent H.264 picture; the source rate caps it so re-encoding never inflates a file
        func quality(_ edge: Double) -> Double { min(pixels(edge) * fps * 0.1, sourceBitrate > 0 ? sourceBitrate : .infinity) }
        var edge = cap, audio = hasAudio ? 128_000.0 : 0, video = quality(cap)
        if limit > 0 {
            let total = Double(limit) * 8 * 0.95 / duration  // 5% for the MP4 container
            if hasAudio && total < 1_000_000 { audio = 96_000 }
            let budget = total - audio
            guard budget >= 100_000 else {
                throw failure("\(name) is too long to fit under \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)). Pick a bigger limit.")
            }
            // the first standard size where the budget still gives ~0.04 bits per pixel, else the smallest
            let edges = [cap] + [1440.0, 1080, 720, 540, 480, 360, 240].filter { $0 < cap }
            edge = edges.first { budget / (pixels($0) * fps) >= 0.04 } ?? edges.last!
            video = min(budget, quality(edge))
        }
        let scale = edge / short
        return VideoPlan(width: even(w * scale), height: even(h * scale), videoBitrate: Int(video), audioBitrate: Int(audio))
    }
    private static func even(_ x: Double) -> Int { max(2, Int((x / 2).rounded()) * 2) }

    /// After an export came out at `size` bytes, over `limit`: a near miss lowers the bitrate; a big miss means the encoder
    /// can't go that low at this size (grain, confetti, noise), so the frame shrinks instead. nil = give up.
    static func refit(_ plan: VideoPlan, size: Int, limit: Int) -> VideoPlan? {
        var plan = plan
        let ratio = Double(limit) / Double(size)
        if ratio > 0.8 {
            plan.videoBitrate = Int(Double(plan.videoBitrate) * ratio * 0.9)
        } else {
            let shrink = (ratio * 0.9).squareRoot()
            plan.width = even(Double(plan.width) * shrink); plan.height = even(Double(plan.height) * shrink)
        }
        return min(plan.width, plan.height) >= 144 && plan.videoBitrate >= 100_000 ? plan : nil
    }

    /// Re-encodes `url` to an MP4 at `output`. Checks `cancelled` between frames; `progress` gets 0…1 and the attempt (2+ = refitting).
    static func exportVideo(_ url: URL, to output: URL, shortEdge: Int, limit: Int,
                            progress: (Double, Int) -> Void, cancelled: () -> Bool) throws {
        let name = url.lastPathComponent
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let loaded: (CMTime, Bool, [AVAssetTrack], [AVAssetTrack])
        do {
            loaded = try blocking {
                let (duration, locked) = try await asset.load(.duration, .hasProtectedContent)
                return (duration, locked, try await asset.loadTracks(withMediaType: .video), try await asset.loadTracks(withMediaType: .audio))
            }
        } catch { throw failure("Couldn't open \(name). \(error.localizedDescription)") }
        let (duration, locked, videoTracks, audioTracks) = loaded
        guard !locked else { throw failure("\(name) is copy-protected.") }
        guard let track = videoTracks.first else { throw failure("\(name) has no video.") }
        let (natural, transform, fps, rate) = try blocking { try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate) }
        var plan = try videoPlan(natural: natural, fps: Double(fps), duration: duration.seconds, sourceBitrate: Double(rate),
                                 shortEdge: shortEdge, limit: limit, hasAudio: !audioTracks.isEmpty, name: name)
        // the encoder only aims for the average, so check the result and refit if it went over
        for attempt in 1...4 {
            try? FileManager.default.removeItem(at: output)
            try encode(asset, video: track, audio: audioTracks, transform: transform, natural: natural, plan: plan, fps: Double(fps),
                       duration: duration, to: output, name: name, progress: { progress($0, attempt) }, cancelled: cancelled)
            let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0  // not resourceValues: URL caches it
            guard limit > 0, size > limit else { return }
            guard attempt < 4, let next = refit(plan, size: size, limit: limit) else { break }
            plan = next
        }
        try? FileManager.default.removeItem(at: output)
        throw failure("Couldn't get \(name) under \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)). Pick a bigger limit or a smaller size.")
    }

    private static func encode(_ asset: AVURLAsset, video track: AVAssetTrack, audio audioTracks: [AVAssetTrack], transform: CGAffineTransform,
                               natural: CGSize, plan: VideoPlan, fps: Double, duration: CMTime, to output: URL, name: String,
                               progress: (Double) -> Void, cancelled: () -> Bool) throws {
        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)
        let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                  AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        let audioOut = audioTracks.isEmpty ? nil : AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcm)  // mixes mic + system audio tracks
        if let audioOut { audioOut.alwaysCopiesSampleData = false; reader.add(audioOut) }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true  // index up front, so it starts playing before it's downloaded
        let scale = Double(plan.width) / Double(natural.width)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,  // ponytail: H.264 plays everywhere; offer HEVC if smaller files are worth less compatibility
            AVVideoWidthKey: plan.width, AVVideoHeightKey: plan.height,
            AVVideoScalingModeKey: AVVideoScalingModeResize,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,  // HDR sources are converted to SDR
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: plan.videoBitrate,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                              AVVideoExpectedSourceFrameRateKey: fps > 0 ? fps : 30,
                                              AVVideoMaxKeyFrameIntervalDurationKey: 2],
        ])
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: transform.tx * scale, ty: transform.ty * scale)
        writer.add(videoIn)
        var audioIn: AVAssetWriterInput?
        if audioOut != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                                                                              AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: plan.audioBitrate])
            input.expectsMediaDataInRealTime = false
            writer.add(input); audioIn = input
        }

        guard reader.startReading() else { throw failure("Couldn't read \(name). \(reader.error?.localizedDescription ?? "")") }
        guard writer.startWriting() else { reader.cancelReading(); throw failure("Couldn't write \(output.lastPathComponent). \(writer.error?.localizedDescription ?? "")") }
        writer.startSession(atSourceTime: .zero)
        // ponytail: one thread polls both inputs (the writer wants audio and video interleaved); a 2 ms nap when neither is ready
        var videoDone = false, audioDone = audioIn == nil, last = -1.0
        let seconds = max(duration.seconds, 0.001)
        while !(videoDone && audioDone) {
            if cancelled() { reader.cancelReading(); writer.cancelWriting(); throw CocoaError(.userCancelled) }
            guard reader.status == .reading || reader.status == .completed, writer.status == .writing else { break }
            let moved = autoreleasepool { () -> Bool in
                var moved = false
                if !videoDone, videoIn.isReadyForMoreMediaData {
                    moved = true
                    if let sample = videoOut.copyNextSampleBuffer() {
                        if !videoIn.append(sample) { videoDone = true; return true }
                        let done = min(1, max(0, CMSampleBufferGetPresentationTimeStamp(sample).seconds / seconds))
                        if done - last >= 0.01 { last = done; progress(done) }
                    } else { videoIn.markAsFinished(); videoDone = true }
                }
                if !audioDone, let audioIn, let audioOut, audioIn.isReadyForMoreMediaData {
                    moved = true
                    if let sample = audioOut.copyNextSampleBuffer() {
                        if !audioIn.append(sample) { audioDone = true }
                    } else { audioIn.markAsFinished(); audioDone = true }
                }
                return moved
            }
            if !moved { Thread.sleep(forTimeInterval: 0.002) }
        }
        if reader.status == .failed || writer.status == .failed {
            let error = writer.error ?? reader.error
            reader.cancelReading(); writer.cancelWriting()
            throw failure("Couldn't convert \(name). \(error?.localizedDescription ?? "")")
        }
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else { throw failure("Couldn't finish \(output.lastPathComponent). \(writer.error?.localizedDescription ?? "Check disk space.")") }
        progress(1)
    }

    /// Runs AVFoundation's async loading from the synchronous conversion thread.
    static func blocking<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = BlockingBox<T>(), done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }
}

private final class BlockingBox<T>: @unchecked Sendable { var result: Result<T, Error>? }
