import Foundation
import simd

/// A take ready for the studio: one root, joints in depth-first order, a rest pose in which
/// every joint sits on the world axes, and uniformly spaced frames.
///
/// Sources report joints in their own local frames. A joint's rest rotation is folded into
/// its rotations and offsets here, so the BVH rest pose is the source's neutral stance and
/// the studio needs no reference rotations for it. World positions are unchanged by this.
public struct MotionTake: Equatable, Sendable {
    public var names: [String]
    public var parents: [Int]
    /// Rest offsets from each parent in metres, on world axes. The root's is zero.
    public var offsets: [SIMD3<Float>]
    public var frameRate: Double
    /// Root position per frame, in metres.
    public var positions: [SIMD3<Float>]
    /// Local rotations, frame by joint.
    public var rotations: [[simd_quatf]]
    /// Whether a body was tracked at each frame. Untracked frames hold the last tracked pose.
    public var bodyTracked: [Bool]
    /// Whether the source ever tracked each joint in this take.
    public var everTracked: [Bool]
    /// Clap markers as frame indices.
    public var markers: [Int]
    /// The raw frames this take covers, first and last inclusive.
    public var rawRange: ClosedRange<Int>
    public var estimatedScale: Double?

    public var frameCount: Int { positions.count }

    /// World positions of every joint at a frame.
    public func worldPositions(_ frame: Int) -> [SIMD3<Float>] {
        var world = [simd_quatf](repeating: simd_quatf(real: 1, imag: .zero), count: names.count)
        var points = [SIMD3<Float>](repeating: .zero, count: names.count)
        for j in names.indices {
            let p = parents[j]
            if p < 0 {
                world[j] = rotations[frame][j]
                points[j] = positions[frame]
            } else {
                world[j] = world[p] * rotations[frame][j]
                points[j] = points[p] + world[p].act(offsets[j])
            }
        }
        return points
    }

    /// The largest frame count the studio's BVH importer accepts for this joint count and rate:
    /// at most 72,000 frames, under two million joint samples before and after its 60 Hz
    /// resampling, at most 20 minutes, and under 64 MiB of text.
    public static func maximumFrames(jointCount: Int, frameRate: Double) -> Int {
        guard (1...256).contains(jointCount), (1...240).contains(frameRate) else { return 0 }
        let samples = (2_000_000 - 1) / jointCount
        let resampled = Int((1_999_000 / (60 * Double(jointCount)) * frameRate).rounded(.down))
        let duration = Int(1200 * frameRate)
        let text = (60 << 20) / ((jointCount * 3 + 3) * 11 + 2)
        return max(2, min(72_000, samples, resampled, duration, text) - 1)
    }

    // MARK: Building from raw frames

    /// Builds a take from ARKit body frames.
    /// - Parameters:
    ///   - skeleton: `ARSkeletonDefinition.defaultBody3D` with its neutral pose.
    ///   - rootName: the joint that becomes the BVH root. Joints above it fold into the root
    ///     motion. A joint that hangs from one of those, beside the root, is attached to the root.
    ///   - range: the raw frames to use. Nil uses all of them.
    public init(arkit raw: RawTake, skeleton: MotionSkeleton, rootName: String = ARKitBody.root,
                frameRate: Double, range: ClosedRange<Int>? = nil) throws {
        try skeleton.validate()
        guard raw.source == .arkit, raw.jointCount == skeleton.names.count else {
            throw CaptureError("The raw take and the skeleton definition have different joint counts.")
        }
        guard let root = skeleton.names.firstIndex(of: rootName) else {
            throw CaptureError("The skeleton has no joint named \(rootName).")
        }
        var above = Set<Int>(), id = skeleton.parents[root]
        while id >= 0 {
            above.insert(id)
            id = skeleton.parents[id]
        }
        // Depth-first order below the root, children in source order.
        var children = [[Int]](repeating: [], count: skeleton.names.count)
        for (j, p) in skeleton.parents.enumerated() where j != root && !above.contains(j) {
            children[above.contains(p) ? root : p].append(j)
        }
        var order = [Int](), newParent = [Int]()
        func visit(_ j: Int, _ parent: Int) {
            let id = order.count
            order.append(j)
            newParent.append(parent)
            for child in children[j] { visit(child, id) }
        }
        visit(root, -1)

        let neutral = skeleton.neutralTransforms
        let model = MotionSkeleton.model(neutral, parents: skeleton.parents)
        let rest = model.map(\.orientation)
        let offsets = order.indices.map { new in
            new == 0 ? SIMD3<Float>.zero : model[order[new]].position - model[order[newParent[new]]].position
        }

        let frames = try Self.window(raw, range)
        var times = [Double](), tracked = [Bool](), rootPoints = [SIMD3<Float>](), poses = [[simd_quatf]]()
        var marks = [Double]()
        var seen = [Bool](repeating: false, count: order.count)
        for frame in frames.values {
            if let last = times.last, frame.timestamp <= last { continue }
            let body = frame.flags.contains(.bodyTracked) && frame.root.finite && frame.local.allSatisfy(\.finite)
            if frame.flags.contains(.marker) { marks.append(frame.timestamp) }
            times.append(frame.timestamp)
            tracked.append(body)
            guard body else {
                rootPoints.append(rootPoints.last ?? .zero)
                poses.append(poses.last ?? [])
                continue
            }
            // Joints without tracking rest at their neutral local transform.
            let local = frame.local.indices.map { frame.tracked[$0] ? frame.local[$0] : neutral[$0] }
            let posed = MotionSkeleton.model(local, parents: skeleton.parents)
            rootPoints.append((frame.root * posed[root]).position)
            // Rotations that carry each joint from its rest frame, in model space.
            let turned = order.map { (posed[$0].orientation * rest[$0].inverse).normalized }
            var pose = [simd_quatf]()
            pose.reserveCapacity(order.count)
            pose.append((frame.root.orientation * turned[0]).normalized)
            for new in order.indices.dropFirst() {
                if frame.tracked[order[new]] { seen[new] = true }
                pose.append((turned[newParent[new]].inverse * turned[new]).normalized)
            }
            seen[0] = true
            poses.append(pose)
        }
        guard let first = tracked.firstIndex(of: true) else {
            throw CaptureError("No frame of this take has a tracked body.")
        }
        // Frames before the first tracked one take its pose.
        for f in 0..<first {
            rootPoints[f] = rootPoints[first]
            poses[f] = poses[first]
        }
        try self.init(names: order.map { skeleton.names[$0] }, parents: newParent, offsets: offsets,
                      times: times, tracked: tracked, positions: rootPoints, rotations: poses, everTracked: seen,
                      marks: marks, frameRate: frameRate, rawRange: frames.range)
    }

    static func window(_ raw: RawTake, _ range: ClosedRange<Int>?) throws -> (values: ArraySlice<RawTake.Frame>, range: ClosedRange<Int>) {
        guard raw.frames.count >= 2 else { throw CaptureError("A take needs at least two frames.") }
        let whole = 0...(raw.frames.count - 1)
        let used = range.map { $0.clamped(to: whole) } ?? whole
        guard used.count >= 2 else { throw CaptureError("A take needs at least two frames.") }
        return (raw.frames[used], used)
    }

    /// Resamples irregular samples onto a uniform clock that starts at the first sample.
    init(names: [String], parents: [Int], offsets: [SIMD3<Float>], times: [Double], tracked: [Bool],
         positions: [SIMD3<Float>], rotations: [[simd_quatf]], everTracked: [Bool], marks: [Double],
         frameRate: Double, rawRange: ClosedRange<Int>) throws {
        guard times.count >= 2, frameRate.isFinite, frameRate >= 1, frameRate <= 240 else {
            throw CaptureError("A take needs at least two frames and a frame rate of 1 to 240 Hz.")
        }
        let start = times[0], span = times[times.count - 1] - start
        guard span.isFinite, span >= 0, span <= 1200 else {
            throw CaptureError("The take duration is invalid or too long for one part.")
        }
        let count = Int((span * frameRate + 1e-3).rounded(.down)) + 1
        guard count >= 2 else { throw CaptureError("The take is shorter than two frames at \(frameRate) Hz.") }
        self.names = names
        self.parents = parents
        self.offsets = offsets
        self.frameRate = frameRate
        self.everTracked = everTracked
        self.rawRange = rawRange
        self.positions = []
        self.rotations = []
        self.bodyTracked = []
        var a = 0
        for k in 0..<count {
            let t = start + Double(k) / frameRate
            while a + 2 < times.count && times[a + 1] <= t { a += 1 }
            let u = Float(min(1, max(0, (t - times[a]) / (times[a + 1] - times[a]))))
            if u < 1e-4 || u > 1 - 1e-4 {
                let s = u < 0.5 ? a : a + 1
                self.positions.append(positions[s])
                self.rotations.append(rotations[s])
                bodyTracked.append(tracked[s])
            } else {
                self.positions.append(positions[a] + (positions[a + 1] - positions[a]) * u)
                self.rotations.append(zip(rotations[a], rotations[a + 1]).map { simd_slerp($0, $1, u) })
                bodyTracked.append(tracked[u < 0.5 ? a : a + 1])
            }
        }
        markers = Array(Set(marks.map { min(count - 1, max(0, Int((($0 - start) * frameRate).rounded()))) })).sorted()
    }

    // MARK: Facing

    /// Turns the whole take about the vertical axis through the world origin so the mean
    /// facing over the first second is +Z. Facing is taken from the hip line: with +Y up and
    /// the performer's left on +X, forward is left × up. Returns the applied angle in radians.
    @discardableResult
    public mutating func faceForward(leftHip: String, rightHip: String) throws -> Float {
        guard let left = names.firstIndex(of: leftHip), let right = names.firstIndex(of: rightHip) else {
            throw CaptureError("The take has no \(leftHip) and \(rightHip) joints.")
        }
        var sum = SIMD3<Float>.zero
        let window = min(frameCount, max(1, Int(frameRate.rounded())))
        let frames = (0..<window).filter { bodyTracked[$0] }
        for f in frames.isEmpty ? Array(0..<window) : frames {
            let points = worldPositions(f)
            let line = points[left] - points[right]
            let forward = simd_cross(line, SIMD3<Float>(0, 1, 0))
            let flat = SIMD3<Float>(forward.x, 0, forward.z)
            if simd_length(flat) > 1e-6 { sum += simd_normalize(flat) }
        }
        guard simd_length(sum) > 1e-6 else { return 0 }
        let angle = -atan2(sum.x, sum.z)
        let turn = simd_quatf(angle: angle, axis: SIMD3<Float>(0, 1, 0))
        for f in 0..<frameCount {
            positions[f] = turn.act(positions[f])
            rotations[f][0] = (turn * rotations[f][0]).normalized
        }
        return angle
    }

    // MARK: Joints the source never tracked

    /// Removes joints that were never tracked and have no tracked joint below them.
    public func droppingUntracked() -> MotionTake {
        var keep = everTracked
        keep[0] = true
        for j in names.indices.reversed() where keep[j] && parents[j] >= 0 { keep[parents[j]] = true }
        var map = [Int](repeating: -1, count: names.count), next = 0
        for j in names.indices where keep[j] {
            map[j] = next
            next += 1
        }
        var result = self
        let kept = names.indices.filter { keep[$0] }
        result.names = kept.map { names[$0] }
        result.parents = kept.map { parents[$0] < 0 ? -1 : map[parents[$0]] }
        result.offsets = kept.map { offsets[$0] }
        result.everTracked = kept.map { everTracked[$0] }
        result.rotations = rotations.map { pose in kept.map { pose[$0] } }
        return result
    }
}

/// Names and chains of ARKit's 91-joint body skeleton, as used by the BVH and the rig file.
public enum ARKitBody {
    public static let root = "hips_joint"
    public static let leftHip = "left_upLeg_joint"
    public static let rightHip = "right_upLeg_joint"
    /// Roles for the studio's rig schema, proximal joint first. The schema takes exactly a
    /// hip, knee and ankle per leg, and pinned hands need a shoulder, elbow and wrist per arm.
    /// So the toes map by name and each clavicle has its own role. Finger roles use the names
    /// the studio gives detected finger chains.
    public static let chains: [String: [String]] = {
        var chains: [String: [String]] = [
            "spine": (1...7).map { "spine_\($0)_joint" },
            "neck": (1...4).map { "neck_\($0)_joint" },
            "head": ["head_joint"]
        ]
        for side in ["left", "right"] {
            chains[side + "Leg"] = ["\(side)_upLeg_joint", "\(side)_leg_joint", "\(side)_foot_joint"]
            chains[side + "Shoulder"] = ["\(side)_shoulder_1_joint"]
            chains[side + "Arm"] = ["\(side)_arm_joint", "\(side)_forearm_joint", "\(side)_hand_joint"]
            for (role, finger) in [("Index", "Index"), ("Middle", "Mid"), ("Ring", "Ring"), ("Pinky", "Pinky")] {
                chains[side + role] = ["Start", "_1", "_2", "_3", "End"].map { "\(side)_hand\(finger)\($0)_joint" }
            }
            chains[side + "Thumb"] = ["Start", "_1", "_2", "End"].map { "\(side)_handThumb\($0)_joint" }
        }
        return chains
    }()
}
