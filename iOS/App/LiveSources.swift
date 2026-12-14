import ARKit
import CompanionFormat
import CoreVideo
import Foundation
import MotionCaptureCore
import Vision
import simd

/// A camera image on its way to the preview or the reference video.
struct CameraImage: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let time: Double
}

/// What the live sources share: a view size for the overlay and a tap for camera images.
class LiveSource: NSObject, @unchecked Sendable {
    let session = ARSession()
    let queue = DispatchQueue(label: "motion-capture.session")
    private let lock = NSLock()
    private var size = CGSize(width: 390, height: 844)
    private var imageHandler: (@Sendable (CameraImage) -> Void)?
    private var handler: (@Sendable (CaptureFrame) -> Void)?

    /// The size of the camera view in points. The overlay is projected for it.
    var viewport: CGSize {
        get { lock.lock(); defer { lock.unlock() }; return size }
        set { lock.lock(); if newValue.width > 1, newValue.height > 1 { size = newValue }; lock.unlock() }
    }

    func onImage(_ handler: (@Sendable (CameraImage) -> Void)?) {
        lock.lock(); imageHandler = handler; lock.unlock()
    }

    func setDeliver(_ next: (@Sendable (CaptureFrame) -> Void)?) {
        lock.lock(); handler = next; lock.unlock()
    }

    func deliver(_ frame: CaptureFrame) {
        lock.lock(); let handler = handler; lock.unlock()
        handler?(frame)
    }

    func publish(_ frame: ARFrame) {
        lock.lock(); let handler = imageHandler; lock.unlock()
        handler?(CameraImage(buffer: frame.capturedImage, time: frame.timestamp))
    }

    func stop() {
        setDeliver(nil)
        session.pause()
    }

    /// The 60 Hz video format with the most pixels, or the default.
    static func format<C: ARConfiguration>(_ type: C.Type) -> ARConfiguration.VideoFormat? {
        C.supportedVideoFormats.filter { $0.framesPerSecond >= 60 }
            .max { $0.imageResolution.width * $0.imageResolution.height < $1.imageResolution.width * $1.imageResolution.height }
    }
}

/// ARKit body tracking: 91 joints with rotations, at the camera's rate.
final class ARKitBodySource: LiveSource, CaptureSource, ARSessionDelegate, @unchecked Sendable {
    let kind = RawTake.Source.arkit
    let skeleton: MotionSkeleton?
    private let neutral: [simd_float4x4]

    /// True when this device tracks bodies. False in the simulator.
    static var supported: Bool { ARBodyTrackingConfiguration.isSupported }

    /// ARKit's own skeleton definition. Nil where ARKit delivers none, as in the simulator.
    static func definition() -> MotionSkeleton? {
        let definition = ARSkeletonDefinition.defaultBody3D
        guard let pose = definition.neutralBodySkeleton3D, definition.jointCount > 2,
              pose.jointLocalTransforms.count == definition.jointCount else { return nil }
        let skeleton = MotionSkeleton(names: definition.jointNames, parents: definition.parentIndices,
                                      neutral: pose.jointLocalTransforms)
        return (try? skeleton.validate()) == nil ? nil : skeleton
    }

    override init() {
        skeleton = Self.definition()
        neutral = skeleton?.neutralTransforms ?? []
        super.init()
    }

    func start(_ deliver: @escaping @Sendable (CaptureFrame) -> Void) throws {
        guard Self.supported, skeleton != nil else { throw CaptureError("This device does not track bodies with ARKit.") }
        setDeliver(deliver)
        let configuration = ARBodyTrackingConfiguration()
        configuration.automaticSkeletonScaleEstimationEnabled = true
        if let format = Self.format(ARBodyTrackingConfiguration.self) { configuration.videoFormat = format }
        session.delegate = self
        session.delegateQueue = queue
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        publish(frame)
        var flags = RawTake.Flags()
        if case .normal = frame.camera.trackingState { flags.insert(.cameraTracking) }
        let body = frame.anchors.lazy.compactMap { $0 as? ARBodyAnchor }.first
        guard let body, body.isTracked, body.skeleton.jointLocalTransforms.count == neutral.count else {
            deliver(CaptureFrame(raw: .init(timestamp: frame.timestamp, flags: flags, root: matrix_identity_float4x4, local: neutral,
                                            tracked: [Bool](repeating: false, count: neutral.count))))
            return
        }
        flags.insert(.bodyTracked)
        let joints = body.skeleton
        let size = viewport
        let overlay = joints.jointModelTransforms.map { model -> SIMD2<Float> in
            let world = body.transform * model.columns.3
            let point = frame.camera.projectPoint(SIMD3(world.x, world.y, world.z), orientation: .portrait, viewportSize: size)
            return SIMD2(Float(point.x / size.width), Float(point.y / size.height))
        }
        let raw = RawTake.Frame(timestamp: frame.timestamp, flags: flags, root: body.transform, local: joints.jointLocalTransforms,
                                tracked: neutral.indices.map(joints.isJointTracked))
        deliver(CaptureFrame(raw: raw, overlay: overlay, estimatedScale: Double(body.estimatedScaleFactor)))
    }
}

/// Vision's 3D body pose on the world-tracking camera: seventeen joint positions, no twist.
final class VisionPoseSource: LiveSource, CaptureSource, ARSessionDelegate, @unchecked Sendable {
    let kind = RawTake.Source.vision
    var skeleton: MotionSkeleton? { VisionBody.skeleton(lengths: VisionBody.restDirections.map { simd_length($0) * 0.3 }) }
    private let work = DispatchQueue(label: "motion-capture.vision", qos: .userInitiated)
    private let busy = NSLock()
    private var running = false

    /// Vision's joint for each of `VisionBody.names`, in that order.
    static let joints: [VNHumanBodyPose3DObservation.JointName] = [
        .root, .spine, .centerShoulder, .centerHead, .topHead,
        .leftShoulder, .leftElbow, .leftWrist, .rightShoulder, .rightElbow, .rightWrist,
        .leftHip, .leftKnee, .leftAnkle, .rightHip, .rightKnee, .rightAnkle
    ]

    /// The portrait camera's axes in ARKit's camera frame, which follows the sensor: the image's
    /// right is the sensor's up. Vision sees the image turned upright, so its camera is this one.
    static let portraitCamera = simd_float4x4(simd_quatf(angle: .pi / 2, axis: SIMD3(0, 0, 1)))

    func start(_ deliver: @escaping @Sendable (CaptureFrame) -> Void) throws {
        guard ARWorldTrackingConfiguration.isSupported else { throw CaptureError("This device has no camera tracking for the camera pose path.") }
        setDeliver(deliver)
        let configuration = ARWorldTrackingConfiguration()
        if let format = Self.format(ARWorldTrackingConfiguration.self) { configuration.videoFormat = format }
        session.delegate = self
        session.delegateQueue = queue
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        publish(frame)
        // Vision is slower than the camera. A frame that arrives while it works is skipped.
        busy.lock()
        guard !running else { busy.unlock(); return }
        running = true
        busy.unlock()
        let flags: RawTake.Flags = if case .normal = frame.camera.trackingState { [.cameraTracking] } else { [] }
        let image = CameraImage(buffer: frame.capturedImage, time: frame.timestamp)
        let camera = frame.camera.transform * Self.portraitCamera
        let resolution = frame.camera.imageResolution
        let size = viewport
        work.async { [weak self] in
            guard let self else { return }
            let result = Self.detect(image, camera: camera, flags: flags, imageAspect: Float(resolution.height / resolution.width),
                                     viewAspect: Float(size.width / size.height))
            self.busy.lock(); self.running = false; self.busy.unlock()
            self.deliver(result)
        }
    }

    /// Where a point of the upright image lands in a view that fills itself with that image.
    static func viewPoint(_ point: SIMD2<Float>, imageAspect: Float, viewAspect: Float) -> SIMD2<Float> {
        // Vision's origin is the lower left. The view's is the upper left.
        let x = point.x, y = 1 - point.y
        guard imageAspect > 0, viewAspect > 0 else { return SIMD2(x, y) }
        return imageAspect > viewAspect ? SIMD2(0.5 + (x - 0.5) * imageAspect / viewAspect, y)
            : SIMD2(x, 0.5 + (y - 0.5) * viewAspect / imageAspect)
    }

    private static func detect(_ image: CameraImage, camera: simd_float4x4, flags: RawTake.Flags, imageAspect: Float,
                               viewAspect: Float) -> CaptureFrame {
        let count = VisionBody.names.count
        let missing = CaptureFrame(raw: VisionBody.frame(timestamp: image.time, flags: flags, root: matrix_identity_float4x4,
                                                         model: [SIMD3<Float>](repeating: .zero, count: count)))
        let request = VNDetectHumanBodyPose3DRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: image.buffer, orientation: .right)
        guard (try? handler.perform([request])) != nil, let observation = request.results?.first else { return missing }
        var model = [SIMD3<Float>](), overlay = [SIMD2<Float>]()
        for joint in joints {
            guard let point = try? observation.recognizedPoint(joint) else { return missing }
            let position = point.position.columns.3
            model.append(SIMD3(position.x, position.y, position.z))
            if let seen = try? observation.pointInImage(joint) {
                overlay.append(viewPoint(SIMD2(Float(seen.x), Float(seen.y)), imageAspect: imageAspect, viewAspect: viewAspect))
            }
        }
        guard model.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return missing }
        var found = flags
        found.insert(.bodyTracked)
        let measured = observation.heightEstimation == .measured
        if measured { found.insert(.measuredHeight) }
        // The camera sits at `cameraOriginMatrix` in the skeleton's space, so the skeleton's
        // root is at the inverse of that from the camera.
        let root = camera * observation.cameraOriginMatrix.inverse
        return CaptureFrame(raw: VisionBody.frame(timestamp: image.time, flags: found, root: root, model: model),
                            overlay: overlay.count == count ? overlay : [],
                            estimatedScale: measured ? Double(observation.bodyHeight) / 1.8 : nil)
    }
}
