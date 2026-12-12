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
        view.needsDisplay = true
    }
}

@MainActor final class Renderer: NSObject, MTKViewDelegate {
    var camera = Camera()
    var revision = -1
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var vertices: MTLBuffer?
    private var depthState: MTLDepthStencilState?
    private var count = 0
    private var hasVerified = false

    func prepare(_ view: MTKView) throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let library = gpu.makeDefaultLibrary() else { throw StudioError("Metal is unavailable on this Mac.") }
        self.queue = queue
        view.device = gpu
        view.sampleCount = gpu.supportsTextureSampleCount(4) ? 4 : 1
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "sceneVertex")
        desc.fragmentFunction = library.makeFunction(name: "sceneFragment")
        desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
        desc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
        desc.rasterSampleCount = view.sampleCount
        pipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        let z = MTLDepthStencilDescriptor()
        z.depthCompareFunction = .less
        z.isDepthWriteEnabled = true
        depthState = gpu.makeDepthStencilState(descriptor: z)
        view.delegate = self
    }

    func upload(_ mesh: Mesh, to view: MTKView) {
        count = mesh.vertices.count
        vertices = mesh.vertices.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
            return view.device?.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
        }
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }
    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width > 0, size.height > 0, let pipeline, let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        if let vertices, count > 0 {
            var uniforms = SIMD4<Float>(Float(camera.yaw), Float(camera.pitch), Float(camera.zoom), Float(size.width / size.height))
            encoder.setRenderPipelineState(pipeline)
            encoder.setDepthStencilState(depthState)
            encoder.setVertexBuffer(vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
        }
        encoder.endEncoding()
        command.present(drawable)
        if count > 0, !hasVerified, let receipt = ProcessInfo.processInfo.environment["STUDIO_SMOKE_RESULT"],
           NSDocumentController.shared.documents.contains(where: { $0.fileURL?.deletingPathExtension().lastPathComponent == "Sample" }) {
            hasVerified = true
            let triangles = count / 3
            command.addCompletedHandler { buffer in
                let result = buffer.status == .completed ? "Sample: Metal frame completed (\(triangles) triangles)\n" : "GPU failure\n"
                try? result.write(toFile: receipt, atomically: true, encoding: .utf8)
                Task { @MainActor in NSApplication.shared.terminate(nil) }
            }
        }
        command.commit()
    }
}
