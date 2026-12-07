import AVFoundation
import CoreGraphics
import ImageIO
import Metal
import Photos
import UniformTypeIdentifiers

enum ExportError: LocalizedError {
    case writer(String)
    case photos(String)
    var errorDescription: String? {
        switch self {
        case .writer(let s): "Video export failed: \(s)"
        case .photos(let s): "Couldn't save to Photos: \(s)"
        }
    }
}

/// Renders a wallpaper offscreen and saves it as a Live Photo (JPEG + paired QuickTime movie
/// sharing a content identifier), which iOS can use as a Lock Screen wallpaper.
struct LivePhotoExporter {
    let config: WallpaperConfig
    /// Still image size in pixels (the target display's native resolution).
    let pixelSize: CGSize
    var duration: Double = 3
    var fps = 30
    var warmup: Double = 8

    private var ctx: MetalContext { .shared }

    func export(progress: @escaping @Sendable (Double) -> Void) async throws {
        let id = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(id)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let imageURL = dir.appendingPathComponent("wallpaper.jpg")
        let videoURL = dir.appendingPathComponent("wallpaper.mov")
        defer { try? FileManager.default.removeItem(at: dir) }

        let stillW = Int(pixelSize.width), stillH = Int(pixelSize.height)
        // Video: same aspect, long side ≤ 1920, even dimensions for H.264.
        let scale = min(1, 1920 / Double(max(stillW, stillH)))
        let vidW = Int(Double(stillW) * scale) & ~1
        let vidH = Int(Double(stillH) * scale) & ~1

        let renderer = config.makeRenderer()
        renderer.resize(aspect: Float(stillW) / Float(stillH))

        // Let the simulation fill the screen before recording.
        let stepDT: Float = 1.0 / 60
        var time: Float = 0
        func input() -> FrameInput {
            FrameInput(time: time, dt: stepDT, tilt: .zero, touches: [], parallax: false)
        }
        let warmSteps = Int(warmup * 60)
        var done = 0
        while done < warmSteps {
            guard let cb = ctx.queue.makeCommandBuffer() else { break }
            for _ in 0..<min(30, warmSteps - done) {
                time += stepDT
                renderer.step(input: input(), commandBuffer: cb)
                done += 1
            }
            await cb.commitAndWait()
            progress(0.3 * Double(done) / Double(warmSteps))
        }

        // Writer
        let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
        let idItem = AVMutableMetadataItem()
        idItem.keySpace = .quickTimeMetadata
        idItem.key = "com.apple.quicktime.content.identifier" as NSString
        idItem.value = id as NSString
        idItem.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [idItem]

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: vidW,
            AVVideoHeightKey: vidH,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000],
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: vidW,
            kCVPixelBufferHeightKey as String: vidH,
        ])
        writer.add(videoInput)

        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                "com.apple.metadata.datatype.int8",
        ]
        var desc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
        let metaInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
        let metaAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metaInput)
        writer.add(metaInput)

        guard writer.startWriting() else {
            throw ExportError.writer(writer.error?.localizedDescription ?? "unknown")
        }
        writer.startSession(atSourceTime: .zero)

        let frameCount = Int(duration * Double(fps))
        let stillIndex = frameCount / 2
        let stillTime = CMTime(value: CMTimeValue(stillIndex), timescale: CMTimeScale(fps))
        let stillItem = AVMutableMetadataItem()
        stillItem.keySpace = .quickTimeMetadata
        stillItem.key = "com.apple.quicktime.still-image-time" as NSString
        stillItem.value = 0 as NSNumber
        stillItem.dataType = "com.apple.metadata.datatype.int8"
        metaAdaptor.append(AVTimedMetadataGroup(items: [stillItem],
                                                timeRange: CMTimeRange(start: stillTime, duration: CMTime(value: 1, timescale: 100))))
        metaInput.markAsFinished()

        let videoTex = ctx.makeTexture(width: vidW, height: vidH, format: MetalContext.pixelFormat, usage: [.renderTarget])
        let stillTex = ctx.makeTexture(width: stillW, height: stillH, format: MetalContext.pixelFormat, usage: [.renderTarget])
        let videoBuf = ctx.device.makeBuffer(length: vidW * vidH * 4, options: .storageModeShared)!
        let stillBuf = ctx.device.makeBuffer(length: stillW * stillH * 4, options: .storageModeShared)!
        let stepsPerFrame = 60 / fps

        for frame in 0..<frameCount {
            guard let cb = ctx.queue.makeCommandBuffer() else { break }
            for _ in 0..<stepsPerFrame {
                time += stepDT
                renderer.step(input: input(), commandBuffer: cb)
            }
            render(renderer, input: input(), into: videoTex, buffer: videoBuf, commandBuffer: cb)
            if frame == stillIndex {
                render(renderer, input: input(), into: stillTex, buffer: stillBuf, commandBuffer: cb)
            }
            await cb.commitAndWait()

            while !videoInput.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else { throw ExportError.writer("no pixel buffer pool") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pixelBuffer = pb else { throw ExportError.writer("pixel buffer allocation failed") }
            copy(videoBuf, width: vidW, height: vidH, into: pixelBuffer)
            adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))

            if frame == stillIndex {
                try writeJPEG(stillBuf, width: stillW, height: stillH, id: id, to: imageURL)
            }
            progress(0.3 + 0.65 * Double(frame + 1) / Double(frameCount))
        }

        videoInput.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw ExportError.writer(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let opts = PHAssetResourceCreationOptions()
                opts.shouldMoveFile = false
                req.addResource(with: .photo, fileURL: imageURL, options: opts)
                req.addResource(with: .pairedVideo, fileURL: videoURL, options: opts)
            }
        } catch {
            throw ExportError.photos(error.localizedDescription)
        }
        progress(1)
    }

    private func render(_ renderer: WallpaperRenderer, input: FrameInput, into tex: MTLTexture,
                        buffer: MTLBuffer, commandBuffer cb: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        renderer.display(input: input, pass: pass, commandBuffer: cb)
        guard let blit = cb.makeBlitCommandEncoder() else { return }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: tex.width * 4,
                  destinationBytesPerImage: tex.width * tex.height * 4)
        blit.endEncoding()
    }

    private func copy(_ buffer: MTLBuffer, width: Int, height: Int, into pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let dst = CVPixelBufferGetBaseAddress(pb) else { return }
        let dstRow = CVPixelBufferGetBytesPerRow(pb)
        let src = buffer.contents()
        for y in 0..<height {
            memcpy(dst + y * dstRow, src + y * width * 4, width * 4)
        }
    }

    private func writeJPEG(_ buffer: MTLBuffer, width: Int, height: Int, id: String, to url: URL) throws {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes: buffer.contents(), count: width * height * 4) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ExportError.writer("couldn't create still image") }
        let props: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: ["17": id],
            kCGImageDestinationLossyCompressionQuality: 0.95,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ExportError.writer("couldn't write still image") }
    }
}

private extension MTLCommandBuffer {
    func commitAndWait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            addCompletedHandler { _ in cont.resume() }
            commit()
        }
    }
}
