import MetalKit
import SwiftUI
import StudioKit

struct Camera: Equatable {
    var yaw = Studio.yaw
    var pitch = Studio.pitch
    var zoom = 1.0
}

struct Viewport: NSViewRepresentable {
    let mesh: Mesh
    let revision: Int
    let camera: Camera
    var showMannequin = true
    var showMatchedPose = false
    let onError: @MainActor (String) -> Void

    func makeCoordinator() -> Renderer { Renderer() }
    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.009, 0.013, 0.022, 1)
        do {
            try context.coordinator.prepare(view)
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in onError(message) }
        }
        return view
    }
    func updateNSView(_ view: MTKView, context: Context) {
        let renderer = context.coordinator
        if renderer.revision != revision {
            renderer.upload(mesh, to: view)
            renderer.revision = revision
        }
        renderer.camera = camera
        renderer.showMannequin = showMannequin
        renderer.showMatchedPose = showMatchedPose
        view.needsDisplay = true
    }
}

@MainActor final class Renderer: NSObject, MTKViewDelegate {
    var camera = Camera()
    var showMannequin = true
    var showMatchedPose = false
    var revision = -1
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var bodyPipeline: MTLRenderPipelineState?
    private var wallPipeline: MTLRenderPipelineState?
    private var floorPipeline: MTLRenderPipelineState?
    private var frame: MannequinFrame?
    private struct BodyBuffers {
        let vertices, bindings, indices: MTLBuffer
        init?(device: MTLDevice, frame: MannequinFrame) {
            func buffer<T>(_ items: [T]) -> MTLBuffer? {
                items.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
                    return device.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
                }
            }
            guard let v = buffer(frame.vertices), let l = buffer(frame.bindings),
                  let i = buffer(frame.indices) else { return nil }
            vertices = v
            bindings = l
            indices = i
        }
    }
    private var body: BodyBuffers?
    private var vertices: MTLBuffer?
    private var depthState: MTLDepthStencilState?
    private var count = 0

    func prepare(_ view: MTKView, multisample: Bool = true) throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let library = gpu.makeDefaultLibrary() else { throw StudioError("Metal is unavailable on this Mac.") }
        self.queue = queue
        view.device = gpu
        view.sampleCount = multisample && gpu.supportsTextureSampleCount(4) ? 4 : 1
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "sceneVertex")
        desc.fragmentFunction = library.makeFunction(name: "sceneFragment")
        desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
        desc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
        desc.rasterSampleCount = view.sampleCount
        pipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        desc.vertexFunction = library.makeFunction(name: "mannequinVertex")
        desc.fragmentFunction = library.makeFunction(name: "mannequinFragment")
        bodyPipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        desc.vertexFunction = library.makeFunction(name: "wallVertex")
        desc.fragmentFunction = library.makeFunction(name: "wallFragment")
        wallPipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        desc.vertexFunction = library.makeFunction(name: "floorVertex")
        desc.fragmentFunction = library.makeFunction(name: "floorFragment")
        floorPipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        let z = MTLDepthStencilDescriptor()
        z.depthCompareFunction = .less
        z.isDepthWriteEnabled = true
        depthState = gpu.makeDepthStencilState(descriptor: z)
        if multisample { view.delegate = self }
    }

    func upload(_ mesh: Mesh, to view: MTKView) {
        frame = mesh.mannequin
        if let frame, body == nil, let device = view.device {
            body = BodyBuffers(device: device, frame: frame)
        }
        count = mesh.vertices.count
        vertices = mesh.vertices.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
            return view.device?.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
        }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }
    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width > 0, size.height > 0, let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encode(encoder, aspect: Float(size.width / size.height))
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    /// Draw the two panes in the same pass. Clip each to its own viewport so a
    /// zoomed limb or trajectory can never cover the neighbouring controller.
    func drawComparison(_ panes: [Mesh], view: MTKView, pass: MTLRenderPassDescriptor, side: Int) async throws {
        guard panes.count == 2, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw StudioError("Could not prepare the comparison frame.")
        }
        for (i, mesh) in panes.enumerated() {
            upload(mesh, to: view)
            guard count > 0, vertices != nil, !showMannequin || frame == nil || body != nil else {
                encoder.endEncoding()
                throw StudioError("Missing geometry in the comparison frame.")
            }
            encoder.setViewport(MTLViewport(originX: Double(i*side), originY: 0, width: Double(side),
                                            height: Double(side), znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: i*side, y: 0, width: side, height: side))
            encode(encoder, aspect: 1)
        }
        encoder.endEncoding()
        let completed = await withCheckedContinuation { continuation in
            command.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
            command.commit()
        }
        guard completed else { throw StudioError("Metal could not render the comparison frame.") }
    }

    private func encode(_ encoder: MTLRenderCommandEncoder, aspect: Float) {
        if let vertices, let pipeline, count > 0 {
            var uniforms = SIMD4<Float>(Float(camera.yaw), Float(camera.pitch), Float(camera.zoom), aspect)
            encoder.setDepthStencilState(depthState)
            if let wallPipeline {
                encoder.setRenderPipelineState(wallPipeline)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            if showMannequin, let frame, let body, let bodyPipeline, let floorPipeline {
                // Omit only the old grid and primary bones. Keep the measured contacts,
                // matched reference, history and prediction in the same depth buffer.
                if showMatchedPose, frame.skeleton.lowerBound > frame.gridEnd {
                    encoder.drawPrimitives(type: .triangle, vertexStart: frame.gridEnd,
                                           vertexCount: frame.skeleton.lowerBound - frame.gridEnd)
                }
                if count > frame.skeleton.upperBound {
                    encoder.drawPrimitives(type: .triangle, vertexStart: frame.skeleton.upperBound,
                                           vertexCount: count - frame.skeleton.upperBound)
                }
                encoder.setRenderPipelineState(floorPipeline)
                var level = frame.floor
                encoder.setVertexBytes(&level, length: MemoryLayout<Float>.stride, index: 2)
                var ground = frame.groundTransform * frame.metresPerUnit
                encoder.setFragmentBytes(&ground, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
                frame.shadowPoints.withUnsafeBytes { bytes in
                    encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
                }
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.setRenderPipelineState(bodyPipeline)
                encoder.setVertexBuffer(body.vertices, offset: 0, index: 0)
                encoder.setVertexBuffer(body.bindings, offset: 0, index: 2)
                frame.transforms.withUnsafeBytes { bytes in
                    encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 3)
                }
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: frame.indices.count,
                    indexType: .uint16, indexBuffer: body.indices, indexBufferOffset: 0)
            } else {
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            }
        }
    }

    // Only test.sh runs this check, on the app it built. release.sh does not launch the app in the disk image.
    // A background -g launch may never acquire a drawable. Exercise the same vertex buffer,
    // shaders and encoding path in a texture and inspect its contents after GPU completion.
    static func verifySample(_ snapshot: Project) {
        guard let receipt = ProcessInfo.processInfo.environment["STUDIO_SMOKE_RESULT"] else { return }
        let sample = URL(fileURLWithPath: receipt).deletingLastPathComponent().appendingPathComponent("Sample.nmotionproject")
        let result: String
        do {
            let expected = try Project.read(Data(contentsOf: sample))
            guard expected == snapshot else { return }
            let preview = try Engine.stage(snapshot, page: 1, mode: 0, time: 0.25)
            guard let mesh = preview.panes.first, mesh.mannequin != nil else {
                throw StudioError("Sample mannequin could not be fitted.")
            }
            let renderer = Renderer()
            let view = MTKView()
            view.colorPixelFormat = .bgra8Unorm_srgb
            view.depthStencilPixelFormat = .depth32Float
            try renderer.prepare(view, multisample: false)
            renderer.upload(mesh, to: view)
            guard renderer.body != nil else { throw StudioError("Missing mannequin vertex buffers.") }
            let folder = URL(fileURLWithPath: receipt).deletingLastPathComponent()
            let capture = ProcessInfo.processInfo.environment["STUDIO_SMOKE_STILLS"] == "1"
            let triangles = try renderer.verify(view, output: capture ? folder.appendingPathComponent("stage.png") : nil)
            if capture {
                renderer.camera.yaw = .pi / 2
                _ = try renderer.verify(view, output: folder.appendingPathComponent("side.png"))
            }
            result = "Sample: Metal frame completed (\(triangles) triangles, offscreen pixel check)\n"
            if ProcessInfo.processInfo.environment["STUDIO_SMOKE_COMPARISON"] == "1" {
                Task { @MainActor in
                    do {
                        let movie = folder.appendingPathComponent("comparison.mov")
                        try await Engine.writeEditorExport(to: movie, document: { (sample, nil) }) { staged in
                            try await ComparisonMovie.write(snapshot, camera: Camera(), mannequin: true,
                                                            overlay: false, to: staged) { _ in }
                        }
                        finishSample(result, receipt: receipt)
                    } catch {
                        finishSample("Sample failed: \(error.localizedDescription)\n", receipt: receipt)
                    }
                }
                return
            }
        } catch {
            result = "Sample failed: \(error.localizedDescription)\n"
        }
        finishSample(result, receipt: receipt)
    }

    private static func finishSample(_ result: String, receipt: String) {
        try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: receipt + ".pid", atomically: true, encoding: .utf8)
        try? result.write(toFile: receipt, atomically: true, encoding: .utf8)
        // The script started this process for the copied sample only. AppKit can
        // defer quit requests made during document loading indefinitely.
        exit(result.hasPrefix("Sample: Metal frame completed") ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    private func verify(_ view: MTKView, output: URL?) throws -> Int {
        let size = output == nil ? 512 : 1024
        func target(_ format: MTLPixelFormat, _ storage: MTLStorageMode) throws -> MTLTexture {
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            spec.storageMode = storage
            spec.usage = .renderTarget
            guard let texture = view.device?.makeTexture(descriptor: spec) else {
                throw StudioError("Could not allocate the Metal test target.")
            }
            return texture
        }
        let color = try target(view.colorPixelFormat, .shared)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float, .private)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard count > 0, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw StudioError("Could not encode the Metal test frame.")
        }
        encode(encoder, aspect: 1)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw StudioError("GPU completion failed.") }
        var pixels = [UInt32](repeating: 0, count: size*size)
        pixels.withUnsafeMutableBytes { dst in
            color.getBytes(dst.baseAddress!, bytesPerRow: 4*size, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        try MannequinFrame.validateSamplePixels(pixels, side: size)
        if let output {
            let bytes = pixels.withUnsafeBytes { Data($0) }
            let format = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
            guard let source = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let cg = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: size * 4, space: space, bitmapInfo: format, provider: source,
                                   decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  let image = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            else { throw StudioError("Cannot encode the viewport capture.") }
            try image.write(to: output, options: .atomic)
        }
        if let frame, body != nil {
            let omitted = showMatchedPose ? frame.gridEnd : frame.skeleton.lowerBound
            return (count - frame.skeleton.count - omitted + frame.indices.count) / 3
        }
        return count / 3
    }
}
