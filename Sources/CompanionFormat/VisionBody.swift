import Foundation
import simd

/// The 17 joints of Vision's 3D body pose as a rig, and the swing-only solve that turns joint
/// positions into rotations.
///
/// Vision reports positions, not twists. Each bone is aimed at its observed direction by the
/// shortest arc from its rest direction, so rotation about the bone's own axis is unknown.
/// The pelvis and the shoulder girdle have several children, which fixes their rotation fully.
public enum VisionBody {
    public static let names = [
        "root", "spine", "centerShoulder", "centerHead", "topHead",
        "leftShoulder", "leftElbow", "leftWrist", "rightShoulder", "rightElbow", "rightWrist",
        "leftHip", "leftKnee", "leftAnkle", "rightHip", "rightKnee", "rightAnkle"
    ]
    public static let parents = [-1, 0, 1, 2, 3, 2, 5, 6, 2, 8, 9, 0, 11, 12, 0, 14, 15]
    public static let leftHip = "leftHip"
    public static let rightHip = "rightHip"
    public static let chains: [String: [String]] = [
        "leftLeg": ["leftHip", "leftKnee", "leftAnkle"],
        "rightLeg": ["rightHip", "rightKnee", "rightAnkle"],
        "leftArm": ["leftShoulder", "leftElbow", "leftWrist"],
        "rightArm": ["rightShoulder", "rightElbow", "rightWrist"],
        "spine": ["spine", "centerShoulder"],
        "neck": ["centerHead"],
        "head": ["topHead"]
    ]
    /// Rest directions from each parent: a T-pose facing +Z with the left side on +X.
    public static let restDirections: [SIMD3<Float>] = {
        let up = SIMD3<Float>(0, 1, 0), left = SIMD3<Float>(1, 0, 0)
        return [.zero, up, up, up, up, left, left, left, -left, -left, -left, left, -up, -up, -left, -up, -up]
    }()

    /// The rig as a skeleton definition, for code that treats both sources alike.
    public static func skeleton(lengths: [Float]) -> MotionSkeleton {
        MotionSkeleton(names: names, parents: parents, neutral: names.indices.map {
            simd_float4x4(rotation: simd_quatf(real: 1, imag: .zero), position: restDirections[$0] * lengths[$0])
        })
    }

    /// Model-space joint positions of a raw frame: each local translation added to its parent's.
    public static func modelPositions(_ frame: RawTake.Frame) -> [SIMD3<Float>] {
        var points = [SIMD3<Float>](repeating: .zero, count: names.count)
        for j in names.indices {
            points[j] = frame.local[j].position + (parents[j] < 0 ? .zero : points[parents[j]])
        }
        return points
    }

    /// A raw frame from model-space joint positions in `names` order and the root's world transform.
    public static func frame(timestamp: Double, flags: RawTake.Flags, root: simd_float4x4,
                             model: [SIMD3<Float>]) -> RawTake.Frame {
        let identity = simd_quatf(real: 1, imag: .zero)
        let local = names.indices.map { j in
            simd_float4x4(rotation: identity, position: model[j] - (parents[j] < 0 ? .zero : model[parents[j]]))
        }
        return RawTake.Frame(timestamp: timestamp, flags: flags, root: root, local: local,
                             tracked: [Bool](repeating: flags.contains(.bodyTracked), count: names.count))
    }

    /// The median length of each bone over the tracked frames.
    public static func boneLengths(_ frames: [[SIMD3<Float>]]) -> [Float] {
        names.indices.map { j in
            guard parents[j] >= 0, !frames.isEmpty else { return 0 }
            let lengths = frames.map { simd_distance($0[j], $0[parents[j]]) }.sorted()
            return lengths[lengths.count / 2]
        }
    }

    /// An orthonormal frame whose X axis is `x` and whose Y axis is as near `y` as that allows.
    static func basis(x: SIMD3<Float>, y: SIMD3<Float>, fallback: simd_quatf) -> simd_quatf {
        let z = simd_cross(x, y)
        guard simd_length(x) > 1e-6, simd_length(z) > 1e-6 else { return fallback }
        let ex = simd_normalize(x), ez = simd_normalize(z)
        return simd_quatf(simd_float3x3(ex, simd_cross(ez, ex), ez)).normalized
    }

    /// The shortest rotation between two unit vectors. Opposite vectors turn half a circle
    /// about an axis square to them.
    static func arc(from a: SIMD3<Float>, to b: SIMD3<Float>) -> simd_quatf {
        if simd_dot(a, b) < -0.99999 {
            let side = simd_cross(a, abs(a.x) < 0.9 ? SIMD3<Float>(1, 0, 0) : SIMD3<Float>(0, 1, 0))
            return simd_quatf(angle: .pi, axis: simd_normalize(side))
        }
        return simd_quatf(from: a, to: b)
    }

    /// Local rotations for one frame of world-space joint positions.
    public static func solve(_ world: [SIMD3<Float>], previous: [simd_quatf]? = nil) -> [simd_quatf] {
        let identity = simd_quatf(real: 1, imag: .zero)
        var global = [simd_quatf](repeating: identity, count: names.count)
        var children = [[Int]](repeating: [], count: names.count)
        for (j, p) in parents.enumerated() where p >= 0 { children[p].append(j) }
        for j in names.indices {
            let parent = parents[j] < 0 ? identity : global[parents[j]]
            switch names[j] {
            case "root":
                global[j] = basis(x: world[11] - world[14], y: world[1] - world[0], fallback: previous?[j] ?? identity)
            case "centerShoulder":
                global[j] = basis(x: world[5] - world[8], y: world[3] - world[2], fallback: parent)
            default:
                guard let child = children[j].first else {
                    global[j] = parent
                    continue
                }
                let seen = world[child] - world[j]
                guard simd_length(seen) > 1e-6 else {
                    global[j] = parent
                    continue
                }
                // The shortest arc from where the parent leaves the bone to where it was seen.
                let rest = parent.act(restDirections[child])
                global[j] = (arc(from: rest, to: simd_normalize(seen)) * parent).normalized
            }
        }
        return names.indices.map { j in
            parents[j] < 0 ? global[j] : (global[parents[j]].inverse * global[j]).normalized
        }
    }
}

extension MotionTake {
    /// Builds a take from Vision frames. Rest offsets use the median bone lengths of the take.
    public init(vision raw: RawTake, frameRate: Double, range: ClosedRange<Int>? = nil) throws {
        guard raw.source == .vision, raw.jointCount == VisionBody.names.count else {
            throw CaptureError("A Vision take has 17 joints.")
        }
        let frames = try Self.window(raw, range)
        var times = [Double](), tracked = [Bool](), roots = [SIMD3<Float>](), poses = [[simd_quatf]]()
        var marks = [Double](), seen = [[SIMD3<Float>]]()
        for frame in frames.values {
            if let last = times.last, frame.timestamp <= last { continue }
            let body = frame.flags.contains(.bodyTracked) && frame.root.finite && frame.local.allSatisfy(\.finite)
            if frame.flags.contains(.marker) { marks.append(frame.timestamp) }
            times.append(frame.timestamp)
            tracked.append(body)
            guard body else {
                roots.append(roots.last ?? .zero)
                poses.append(poses.last ?? [])
                continue
            }
            let model = VisionBody.modelPositions(frame)
            seen.append(model)
            let world = model.map { p -> SIMD3<Float> in
                let v = frame.root * SIMD4(p, 1)
                return SIMD3(v.x, v.y, v.z)
            }
            roots.append(world[0])
            poses.append(VisionBody.solve(world, previous: poses.last.flatMap { $0.isEmpty ? nil : $0 }))
        }
        guard let first = tracked.firstIndex(of: true) else {
            throw CaptureError("No frame of this take has a tracked body.")
        }
        for f in 0..<first {
            roots[f] = roots[first]
            poses[f] = poses[first]
        }
        let lengths = VisionBody.boneLengths(seen)
        try self.init(names: VisionBody.names, parents: VisionBody.parents,
                      offsets: VisionBody.names.indices.map { VisionBody.restDirections[$0] * lengths[$0] },
                      times: times, tracked: tracked, positions: roots, rotations: poses,
                      everTracked: [Bool](repeating: true, count: VisionBody.names.count), marks: marks,
                      frameRate: frameRate, rawRange: frames.range)
    }
}
