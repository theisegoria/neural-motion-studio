import AVFoundation
import CoreText
import MetalKit
import StudioKit

/// A Match preview, rendered from one project snapshot. Both controllers
/// receive the same query tick, including the first and last ticks of a take.
@MainActor enum ComparisonMovie {
    private static let side = 960, banner = 64
    private static var width: Int { 2 * side }
    private static var height: Int { side + banner }

    @concurrent private static func stage(_ project: Project, cache: MotionCache,
                                          tick: Int, count: Int) async throws -> StageFrame {
        try Engine.stage(project, page: 2, mode: 2, time: ClipTimeline.time(for: tick, count: count),
                         session: cache)
    }

    static func write(_ project: Project, camera: Camera, mannequin: Bool, overlay: Bool,
                      to url: URL, progress: @MainActor (Double) -> Void) async throws {
        let cache = MotionCache()
        let initial = try await stage(project, cache: cache, tick: 0, count: 0)
        let count = initial.count
        guard count > 0, initial.titles == ["Classical controller", "Learned controller"] else {
            throw StudioError("Select both controllers to save a comparison.")
        }
        let renderer = Renderer()
        let view = MTKView()
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        try renderer.prepare(view)
        view.delegate = nil
        renderer.camera = camera
        renderer.showMannequin = mannequin
        renderer.showMatchedPose = overlay

        // Reuse the depth, multisample and resolve targets for the full timeline.
        func texture(_ format: MTLPixelFormat, samples: Int, storage: MTLStorageMode) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                             height: side, mipmapped: false)
            d.storageMode = storage
            d.usage = .renderTarget
            if samples > 1 { d.textureType = .type2DMultisample; d.sampleCount = samples }
            guard let texture = view.device?.makeTexture(descriptor: d) else {
                throw StudioError("Could not allocate a movie texture.")
            }
            return texture
        }
        let pass = MTLRenderPassDescriptor()
        let samples = view.sampleCount
        let target = try texture(view.colorPixelFormat, samples: 1, storage: .shared)
        let color = pass.colorAttachments[0]!
        color.loadAction = .clear
        if samples > 1 {
            color.texture = try texture(view.colorPixelFormat, samples: samples, storage: .private)
            color.resolveTexture = target
            color.storeAction = .multisampleResolve
        } else {
            color.texture = target
            color.storeAction = .store
        }
        pass.depthAttachment.texture = try texture(.depth32Float, samples: samples, storage: .private)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare

        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
                                       AVVideoWidthKey: width, AVVideoHeightKey: height]
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard writer.canAdd(input) else { throw StudioError("H.264 encoding is unavailable.") }
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard let pool else { throw StudioError("Could not allocate movie buffers.") }
        let titles = initial.titles.map(studioString)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        do {
            for tick in 0..<count {
                try Task.checkCancellation()
                let frame = tick == 0 ? initial : try await stage(project, cache: cache, tick: tick, count: count)
                guard frame.count == count, frame.titles == initial.titles else {
                    throw StudioError("The comparison timeline changed during export.")
                }
                try await renderer.drawComparison(frame.panes, view: view, pass: pass, side: side)
                let pixels = try makeFrame(target, pool: pool, titles: titles, tick: tick)
                try await receiver.append(pixels, with: CMTime(value: Int64(tick), timescale: 60))
                if tick % 6 == 0 || tick + 1 == count { progress(Double(tick+1) / Double(count)) }
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: 60))
        receiver.finish()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? StudioError("Movie export failed.") }
    }

    private static func makeFrame(_ target: MTLTexture, pool: CVPixelBufferPool,
                                  titles: [String], tick: Int) throws -> CVReadOnlyPixelBuffer {
        var next: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &next)
        guard let buffer = next else { throw StudioError("Could not allocate a movie frame.") }
        try fill(buffer, from: target, titles: titles, tick: tick)
        // The pool hands out an exclusive buffer. All CPU writes and the unlock
        // finish in fill() before ownership transfers to the video encoder.
        nonisolated(unsafe) let filled = buffer
        return CVReadOnlyPixelBuffer(unsafeBuffer: filled)
    }

    private static func fill(_ buffer: CVPixelBuffer, from target: MTLTexture,
                             titles: [String], tick: Int) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw StudioError("Could not write the comparison frame.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: width, height: banner, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format)
        else { throw StudioError("Could not create the comparison labels.") }
        target.getBytes(base.advanced(by: banner * stride), bytesPerRow: stride,
                        from: MTLRegionMake2D(0, 0, width, side), mipmapLevel: 0)
        context.setFillColor(red: 0.07, green: 0.10, blue: 0.14, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: banner))
        for (i, title) in titles.enumerated() {
            let text = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 24, weight: .medium), .foregroundColor: NSColor.white
            ])
            context.textPosition = CGPoint(x: i * side + 28, y: 23)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            let stamp = NSAttributedString(string: String(format: "%05d   %.3f s", tick, Double(tick)/60),
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .regular),
                             .foregroundColor: NSColor(calibratedWhite: 0.78, alpha: 1)])
            let line = CTLineCreateWithAttributedString(stamp)
            context.textPosition = CGPoint(x: Double((i + 1) * side - 28) - CTLineGetTypographicBounds(line, nil, nil, nil), y: 23)
            CTLineDraw(line, context)
        }
    }
}
