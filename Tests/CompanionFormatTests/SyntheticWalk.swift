import CompanionFormat
import Foundation
import simd

/// The synthetic fixture: a two-second walk built from the neutral skeleton with sinusoidal
/// hip and knee rotations. It is generated, never recorded. See iOS/docs/FIXTURES.md.
///
/// The walk is laid out facing +Z and then turned and moved as a capture would see it, so the
/// writer's facing step has something to undo. The stance foot stays where it was planted.
enum SyntheticWalk {
    static let frameRate = 60.0
    static let frameCount = 120
    /// Stride cycles per second. One cycle is a left stance followed by a right stance.
    static let cadence = 1.0
    /// The take starts an eighth of a cycle into the first left stance, so it neither starts
    /// nor ends on a landing.
    static let startPhase = 0.125
    static let hipSwing: Float = 0.42
    static let kneeBend: Float = 0.95
    /// How far the capture's world is turned from the walk's own axes, in radians.
    static let captureYaw: Float = 0.7
    static let start = SIMD3<Float>(0.4, 0, -2.5)
    static let firstTimestamp = 1000.0
    static let markerFrame = 30
    static let captureId = UUID(uuidString: "5B6F2C1E-7A0D-4C55-9E21-3D4F8A9B0C11")!
    static let createdAt = Date(timeIntervalSince1970: 1_797_000_000)
    static let app = CaptureManifest.App(name: "Motion Capture", version: "0.1.0", build: "1")
    static let device = CaptureManifest.Device(model: "Synthetic", systemVersion: "27.0", capabilities: ["bodytracking"])

    /// Joints the fixture marks as never tracked, as ARKit leaves fingers and toe ends.
    static func untracked(_ name: String) -> Bool {
        ["Thumb", "Index", "Mid", "Ring", "Pinky", "toesEnd"].contains { name.contains($0) }
    }

    struct Walk {
        var raw: RawTake
        /// World positions of every skeleton joint per frame on the walk's own axes, facing +Z.
        var positions: [[SIMD3<Float>]]
        /// How many times a foot took over the body's weight, the first stance included.
        var plants: Int
    }

    static func make(_ skeleton: MotionSkeleton) throws -> Walk {
        try skeleton.validate()
        func index(_ name: String) throws -> Int {
            guard let id = skeleton.names.firstIndex(of: name) else { throw CaptureError("The skeleton has no \(name).") }
            return id
        }
        let hips = try index("hips_joint")
        let legs = try ["left", "right"].map {
            (thigh: try index("\($0)_upLeg_joint"), shin: try index("\($0)_leg_joint"), foot: try index("\($0)_foot_joint"))
        }
        let neutral = skeleton.neutralTransforms
        let rest = MotionSkeleton.model(neutral, parents: skeleton.parents)
        let axis = SIMD3<Float>(1, 0, 0)
        /// The neutral local transform with a further turn about the world X axis of the rest pose.
        func bent(_ j: Int, _ angle: Float) -> simd_float4x4 {
            let frame = rest[j].orientation
            let turn = frame.inverse * simd_quatf(angle: angle, axis: axis) * frame
            return simd_float4x4(rotation: (neutral[j].orientation * turn).normalized, position: neutral[j].position)
        }
        let turn = simd_float4x4(rotation: simd_quatf(angle: captureYaw, axis: SIMD3<Float>(0, 1, 0)), position: .zero)
        let tracked = skeleton.names.map { !untracked($0) }

        var frames = [RawTake.Frame](), positions = [[SIMD3<Float>]]()
        var plant = SIMD3<Float>.zero, support = -1, lastHips = start, plants = 0
        for f in 0..<frameCount {
            let phase = startPhase + Double(f) / frameRate * cadence
            var local = neutral
            for (i, leg) in legs.enumerated() {
                // Each leg stands for half a cycle and swings for the other half. The left leg
                // stands first. In stance the thigh goes from forward to back as a cosine. In
                // swing it comes forward again, ahead of time, with the knee bent as a sine,
                // so the foot clears the floor and the knee is straight again before it lands.
                let cycle = (phase + (i == 0 ? 0 : 0.5)).truncatingRemainder(dividingBy: 1)
                var thigh = hipSwing * Float(cos(2 * Double.pi * cycle)), knee: Float = 0
                if cycle >= 0.5 {
                    let early = sin(Double.pi * (cycle - 0.5))
                    thigh = -hipSwing * Float(cos(Double.pi * early))
                    knee = kneeBend * Float(sin(Double.pi * early))
                }
                local[leg.thigh] = bent(leg.thigh, -thigh)
                local[leg.shin] = bent(leg.shin, knee)
            }
            let model = MotionSkeleton.model(local, parents: skeleton.parents)
            // The lower ankle carries the body, so neither foot sinks below the floor at y = 0.
            let feet = legs.map { model[$0.foot].position - model[hips].position }
            let side = support >= 0 && abs(feet[0].y - feet[1].y) < 1e-4 ? support : (feet[0].y <= feet[1].y ? 0 : 1)
            let foot = feet[side]
            if side != support {
                // A new stance starts where that foot is, given where the hips just were.
                plant = lastHips + foot
                plant.y = 0
                support = side
                plants += 1
            }
            let hipPoint = plant - foot
            lastHips = hipPoint
            let anchor = simd_float4x4(rotation: simd_quatf(real: 1, imag: .zero), position: hipPoint - model[hips].position)
            positions.append(model.map { (anchor * $0).position })
            var flags: RawTake.Flags = [.bodyTracked, .cameraTracking]
            if f == markerFrame { flags.insert(.marker) }
            frames.append(RawTake.Frame(timestamp: firstTimestamp + Double(f) / frameRate, flags: flags,
                                        root: turn * anchor, local: local, tracked: tracked))
        }
        return Walk(raw: RawTake(source: .arkit, jointCount: skeleton.names.count, frames: frames), positions: positions, plants: plants)
    }

    static func options(filter: FilterSettings = FilterSettings()) -> MotionCapture.Options {
        MotionCapture.Options(frameRate: frameRate, filter: filter, performer: "Synthetic walk",
                              action: "walk", notes: "Generated by SyntheticWalk. Not a recording.")
    }

    /// Writes the fixture bundle. The same inputs always give the same bytes.
    @discardableResult
    static func write(_ skeleton: MotionSkeleton, to url: URL) throws -> CaptureBundle {
        let walk = try make(skeleton)
        return try MotionCapture.write(raw: walk.raw, rawData: walk.raw.encoded(), skeleton: skeleton,
                                       options: options(), captureId: captureId, createdAt: createdAt,
                                       app: app, device: device, to: url)
    }
}
