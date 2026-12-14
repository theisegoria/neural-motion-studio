import Foundation
import simd

/// Detects body anchors that arrive without joint data.
///
/// On some iOS builds `ARBodyAnchor` is delivered while every joint stays at the identity or
/// at the neutral pose. A real performer never holds either exactly, so a run of such frames
/// means the tracker is not producing joints and the app should use the camera pose path.
public struct BodyTrackingCheck: Sendable {
    public static let message = "Body tracking returns no joints on this iOS build; switching to camera pose"
    public let window: Int
    public let tolerance: Float
    let neutral: [simd_float4x4]
    public private(set) var run = 0

    /// - Parameter neutralModel: the neutral skeleton's model transforms, joint 0 first.
    public init(neutralModel: [simd_float4x4], window: Int = 30, tolerance: Float = 1e-5) {
        neutral = neutralModel
        self.window = window
        self.tolerance = tolerance
    }

    /// True when every joint after the first equals the identity, or every one equals the
    /// neutral pose, or any holds a value that is not finite.
    public func empty(_ model: [simd_float4x4]) -> Bool {
        guard model.count > 1 else { return true }
        func same(_ a: simd_float4x4, _ b: simd_float4x4) -> Bool {
            zip(a.flat, b.flat).allSatisfy { abs($0 - $1) <= tolerance }
        }
        let joints = model.indices.dropFirst()
        if joints.contains(where: { !model[$0].finite }) { return true }
        if joints.allSatisfy({ same(model[$0], matrix_identity_float4x4) }) { return true }
        return model.count == neutral.count && joints.allSatisfy { same(model[$0], neutral[$0]) }
    }

    /// Feeds one frame in which a body anchor was present. Returns true once `window`
    /// consecutive frames were empty.
    public mutating func add(model: [simd_float4x4]) -> Bool {
        run = empty(model) ? run + 1 : 0
        return run >= window
    }

    /// Frames without a body anchor say nothing either way and break the run.
    public mutating func addMissing() { run = 0 }
}
