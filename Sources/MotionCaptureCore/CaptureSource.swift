import CompanionFormat
import Foundation
import simd

/// One frame from a body source, ready to record.
public struct CaptureFrame: Sendable {
    public var raw: RawTake.Frame
    /// Where each joint is in the camera view, x to the right and y down, both 0 to 1.
    /// Empty when the source cannot say.
    public var overlay: [SIMD2<Float>]
    /// The source's estimate of the performer's size against its default skeleton.
    public var estimatedScale: Double?

    public init(raw: RawTake.Frame, overlay: [SIMD2<Float>] = [], estimatedScale: Double? = nil) {
        self.raw = raw
        self.overlay = overlay
        self.estimatedScale = estimatedScale
    }
}

/// A source of body frames: ARKit body tracking, Vision's 3D pose, or a recorded take.
public protocol CaptureSource: AnyObject, Sendable {
    var kind: RawTake.Source { get }
    /// Names, parents and neutral pose of the joints in each frame. Known once frames arrive.
    var skeleton: MotionSkeleton? { get }
    /// Starts delivering frames. The handler may be called on any thread, one frame at a time.
    func start(_ deliver: @escaping @Sendable (CaptureFrame) -> Void) throws
    func stop()
}

/// The joints that must be inside the view for a whole-body take.
public enum BodyExtent {
    public static func names(_ source: RawTake.Source) -> [String] {
        switch source {
        case .arkit: ["head_joint", "left_hand_joint", "right_hand_joint", "left_foot_joint", "right_foot_joint"]
        case .vision: ["topHead", "leftWrist", "rightWrist", "leftAnkle", "rightAnkle"]
        }
    }

    /// True when every listed joint lies inside the view with a small margin.
    public static func inView(_ overlay: [SIMD2<Float>], joints: [Int], margin: Float = 0.02) -> Bool {
        guard !joints.isEmpty, joints.allSatisfy(overlay.indices.contains) else { return false }
        return joints.allSatisfy { j in
            let p = overlay[j]
            return p.x.isFinite && p.y.isFinite && p.x >= margin && p.x <= 1 - margin && p.y >= margin && p.y <= 1 - margin
        }
    }
}
