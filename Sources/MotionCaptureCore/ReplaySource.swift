import CompanionFormat
import Foundation
import simd

/// Plays a recorded take as if it were live. Tests and the simulator use it in place of a camera.
public final class ReplaySource: CaptureSource, @unchecked Sendable {
    public let kind: RawTake.Source
    public let skeleton: MotionSkeleton?
    private let frames: [RawTake.Frame]
    private let parents: [Int]
    private let loop: Bool
    private let clock: Bool
    private let queue = DispatchQueue(label: "motion-capture.replay")
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var deliver: (@Sendable (CaptureFrame) -> Void)?
    private var next = 0
    private var laps = 0

    /// - Parameters:
    ///   - emptyJoints: deliver every joint at the identity, as the faulty iOS builds do.
    ///   - loop: start again after the last frame, with timestamps that keep rising.
    ///   - clock: deliver frames at the take's own rate. Without it the caller sends each frame with `step`.
    public init(_ raw: RawTake, skeleton: MotionSkeleton?, emptyJoints: Bool = false, loop: Bool = true, clock: Bool = true) {
        kind = raw.source
        self.skeleton = raw.source == .vision ? VisionBody.skeleton(lengths: Self.lengths(raw)) : skeleton
        parents = raw.source == .vision ? VisionBody.parents : skeleton?.parents ?? []
        self.loop = loop
        self.clock = clock
        frames = emptyJoints ? raw.frames.map { frame in
            var empty = frame
            empty.local = [simd_float4x4](repeating: matrix_identity_float4x4, count: frame.local.count)
            return empty
        } : raw.frames
    }

    /// Reads the take of a bundle.
    public convenience init(bundle url: URL, emptyJoints: Bool = false, loop: Bool = true, clock: Bool = true) throws {
        let bundle = try CaptureBundle.open(url)
        let raw = try RawTake(data: bundle.data(role: "raw"))
        let skeleton = try? JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton"))
        self.init(raw, skeleton: skeleton, emptyJoints: emptyJoints, loop: loop, clock: clock)
    }

    private static func lengths(_ raw: RawTake) -> [Float] {
        VisionBody.boneLengths(raw.frames.filter { $0.flags.contains(.bodyTracked) }.map(VisionBody.modelPositions))
    }

    public var frameCount: Int { frames.count }

    /// The seconds between frames, from the take's own timestamps.
    public var interval: Double {
        guard frames.count > 1, let first = frames.first, let last = frames.last, last.timestamp > first.timestamp else { return 1.0 / 60 }
        return (last.timestamp - first.timestamp) / Double(frames.count - 1)
    }

    public func start(_ deliver: @escaping @Sendable (CaptureFrame) -> Void) throws {
        guard !frames.isEmpty else { throw CaptureError("The replay take has no frames.") }
        lock.lock()
        self.deliver = deliver
        next = 0
        laps = 0
        timer?.cancel()
        timer = nil
        guard clock else { lock.unlock(); return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        lock.unlock()
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in _ = self?.step() }
        timer.resume()
    }

    public func stop() {
        lock.lock()
        timer?.cancel()
        timer = nil
        deliver = nil
        lock.unlock()
    }

    /// Delivers the next frame. Returns false when the take has ended or the source is stopped.
    @discardableResult public func step() -> Bool {
        lock.lock()
        guard let deliver, !frames.isEmpty else { lock.unlock(); return false }
        if next >= frames.count {
            guard loop else { lock.unlock(); return false }
            next = 0
            laps += 1
        }
        var frame = frames[next]
        // A marker belongs to the take that was recorded, not to the one being recorded now.
        frame.flags.remove(.marker)
        frame.timestamp += Double(laps) * interval * Double(frames.count)
        next += 1
        lock.unlock()
        deliver(CaptureFrame(raw: frame, overlay: Self.overlay(frame, parents: parents, vision: kind == .vision)))
        return true
    }

    /// The body seen from the front with the hips in the middle of the view, two and a half
    /// metres from top to bottom. A replay has no camera, so this stands in for its projection.
    static func overlay(_ frame: RawTake.Frame, parents: [Int], vision: Bool) -> [SIMD2<Float>] {
        guard frame.flags.contains(.bodyTracked), parents.count == frame.local.count else { return [] }
        let points = vision ? VisionBody.modelPositions(frame)
            : MotionSkeleton.model(frame.local, parents: parents).map(\.position)
        guard let hips = vision ? points.first : points.indices.first(where: { parents[$0] == 0 }).map({ points[$0] }) ?? points.first else { return [] }
        return points.map { SIMD2(0.5 + ($0.x - hips.x) / 2.5, 0.5 - ($0.y - hips.y) / 2.5) }
    }

    /// The ARKit joint each Vision joint is taken from when an ARKit take stands in for the camera pose path.
    static let visionFromARKit: [String: String] = [
        "root": "hips_joint", "spine": "spine_4_joint", "centerShoulder": "neck_1_joint", "centerHead": "head_joint",
        "leftShoulder": "left_arm_joint", "leftElbow": "left_forearm_joint", "leftWrist": "left_hand_joint",
        "rightShoulder": "right_arm_joint", "rightElbow": "right_forearm_joint", "rightWrist": "right_hand_joint",
        "leftHip": "left_upLeg_joint", "leftKnee": "left_leg_joint", "leftAnkle": "left_foot_joint",
        "rightHip": "right_upLeg_joint", "rightKnee": "right_leg_joint", "rightAnkle": "right_foot_joint"
    ]

    /// The same motion as Vision's seventeen joints would report it: positions only, relative
    /// to the point between the hips. The top of the head sits 12 cm above its centre.
    public static func visionTake(from raw: RawTake, skeleton: MotionSkeleton) throws -> RawTake {
        guard raw.source == .arkit, raw.jointCount == skeleton.names.count else {
            throw CaptureError("A Vision replay is derived from an ARKit take and its skeleton.")
        }
        let index = try VisionBody.names.map { name -> Int? in
            guard let from = visionFromARKit[name] else { return nil }
            guard let found = skeleton.names.firstIndex(of: from) else { throw CaptureError("The take has no joint named \(from).") }
            return found
        }
        guard let hips = index[0] else { throw CaptureError("The take has no hips joint.") }
        let frames = raw.frames.map { frame in
            let model = MotionSkeleton.model(frame.local, parents: skeleton.parents)
            let origin = model[hips].position
            var points = index.map { $0.map { model[$0].position - origin } ?? .zero }
            if let head = VisionBody.names.firstIndex(of: "centerHead"), let top = VisionBody.names.firstIndex(of: "topHead"),
               let neck = VisionBody.names.firstIndex(of: "centerShoulder") {
                let up = points[head] - points[neck]
                points[top] = points[head] + (simd_length(up) > 1e-5 ? simd_normalize(up) : SIMD3(0, 1, 0)) * 0.12
            }
            let root = frame.root * simd_float4x4(rotation: simd_quatf(real: 1, imag: .zero), position: origin)
            return VisionBody.frame(timestamp: frame.timestamp, flags: frame.flags, root: root, model: points)
        }
        return RawTake(source: .vision, jointCount: VisionBody.names.count, frames: frames)
    }
}
