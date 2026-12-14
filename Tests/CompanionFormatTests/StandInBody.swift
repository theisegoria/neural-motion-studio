import CompanionFormat
import Foundation
import simd

/// A stand-in for ARKit's 91-joint body skeleton, used only to generate fixtures.
///
/// ARKit's own definition is empty in the iOS Simulator and on macOS, so its neutral pose
/// cannot be read without an iPhone. This skeleton has the same joint count. Its joint names
/// follow ARKit's naming, its proportions are made up, and its joint frames are deliberately
/// turned away from the world axes so the rest-rotation folding is exercised. Nothing here
/// was measured on a device. See iOS/docs/FIXTURES.md.
enum StandInBody {
    private static func side(_ s: String) -> [String] {
        let fingers = ["Index", "Mid", "Pinky", "Ring"].flatMap { f in
            ["\(s)_hand\(f)Start_joint", "\(s)_hand\(f)_1_joint", "\(s)_hand\(f)_2_joint", "\(s)_hand\(f)_3_joint", "\(s)_hand\(f)End_joint"]
        }
        return ["\(s)_shoulder_1_joint", "\(s)_arm_joint", "\(s)_forearm_joint", "\(s)_hand_joint"] + fingers
            + ["\(s)_handThumbStart_joint", "\(s)_handThumb_1_joint", "\(s)_handThumb_2_joint", "\(s)_handThumbEnd_joint"]
    }

    private static func leg(_ s: String) -> [String] {
        ["\(s)_upLeg_joint", "\(s)_leg_joint", "\(s)_foot_joint", "\(s)_toes_joint", "\(s)_toesEnd_joint"]
    }

    private static func eye(_ s: String) -> [String] {
        ["\(s)_eye_joint", "\(s)_eyeLowerLid_joint", "\(s)_eyeUpperLid_joint", "\(s)_eyeball_joint"]
    }

    static let names: [String] = ["root", "hips_joint"] + leg("left") + leg("right")
        + (1...7).map { "spine_\($0)_joint" } + side("left") + (1...4).map { "neck_\($0)_joint" }
        + ["head_joint", "jaw_joint", "chin_joint"] + eye("left") + ["nose_joint"] + eye("right") + side("right")

    /// The spine hangs from `root`, beside the hips, so the take builder has to attach it.
    static let parents = [
        -1, 0, 1, 2, 3, 4, 5, 1, 7, 8, 9, 10, 0, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 22, 28,
        29, 30, 31, 22, 33, 34, 35, 36, 22, 38, 39, 40, 41, 22, 43, 44, 45, 18, 47, 48, 49, 50, 51, 52, 51, 54, 54,
        54, 51, 51, 59, 59, 59, 18, 63, 64, 65, 66, 67, 68, 69, 70, 66, 72, 73, 74, 75, 66, 77, 78, 79, 80, 66, 82,
        83, 84, 85, 66, 87, 88, 89
    ]

    /// Rest offset of a joint from its parent on world axes, in metres: a T-pose facing +Z.
    private static func offset(_ name: String) -> SIMD3<Float> {
        let x: Float = name.hasPrefix("right_") ? -1 : 1
        let part = name.replacingOccurrences(of: "left_", with: "").replacingOccurrences(of: "right_", with: "")
            .replacingOccurrences(of: "_joint", with: "")
        if part.hasPrefix("hand"), part != "hand" {
            let fingers = ["Index": Float(0.03), "Mid": 0.01, "Ring": -0.01, "Pinky": -0.03, "Thumb": 0.045]
            let finger = fingers.first { part.contains($0.key) }
            if part.hasSuffix("Start") { return SIMD3(x * 0.03, 0, finger?.value ?? 0) }
            return SIMD3(x * (part.contains("Thumb") ? 0.03 : 0.025), 0, 0)
        }
        switch part {
        case "root", "hips": return .zero
        case "upLeg": return SIMD3(x * 0.09, -0.05, 0)
        case "leg": return SIMD3(0, -0.42, 0)
        case "foot": return SIMD3(0, -0.41, 0)
        case "toes": return SIMD3(0, -0.06, 0.13)
        case "toesEnd": return SIMD3(0, 0, 0.07)
        case "spine_1": return SIMD3(0, 0.06, 0)
        case "neck_1": return SIMD3(0, 0.05, 0)
        case "head": return SIMD3(0, 0.03, 0)
        case "jaw": return SIMD3(0, 0, 0.02)
        case "chin": return SIMD3(0, -0.05, 0.07)
        case "eye": return SIMD3(x * 0.03, 0.06, 0.08)
        case "eyeLowerLid": return SIMD3(0, -0.01, 0.01)
        case "eyeUpperLid": return SIMD3(0, 0.01, 0.01)
        case "eyeball": return SIMD3(0, 0, 0.01)
        case "nose": return SIMD3(0, 0.03, 0.1)
        case "shoulder_1": return SIMD3(x * 0.03, 0.03, 0)
        case "arm": return SIMD3(x * 0.13, 0, 0)
        case "forearm": return SIMD3(x * 0.27, 0, 0)
        case "hand": return SIMD3(x * 0.25, 0, 0)
        default: return part.hasPrefix("spine") ? SIMD3(0, 0.055, 0) : SIMD3(0, 0.025, 0)
        }
    }

    /// The rest orientation of a joint's own frame in model space. Limbs point their local X
    /// along the bone, as many rigs do.
    private static func frame(_ name: String) -> simd_quatf {
        let z = SIMD3<Float>(0, 0, 1), y = SIMD3<Float>(0, 1, 0)
        if name == "root" { return simd_quatf(real: 1, imag: .zero) }
        if name.contains("Leg") || name.contains("leg") || name.contains("foot") || name.contains("toes") {
            return simd_quatf(angle: -.pi / 2, axis: z)
        }
        if name.hasPrefix("right_") { return simd_quatf(angle: .pi, axis: y) }
        if name.hasPrefix("left_") { return simd_quatf(angle: 0.3, axis: y) }
        return simd_quatf(angle: .pi / 2, axis: z)
    }

    static func skeleton() -> MotionSkeleton {
        var points = [SIMD3<Float>](), frames = [simd_quatf](), neutral = [simd_float4x4]()
        for (j, name) in names.enumerated() {
            let p = parents[j]
            let frame = frame(name)
            let point = (p < 0 ? .zero : points[p]) + offset(name)
            points.append(point)
            frames.append(frame)
            neutral.append(p < 0 ? simd_float4x4(rotation: frame, position: point)
                           : simd_float4x4(rotation: (frames[p].inverse * frame).normalized,
                                           position: frames[p].inverse.act(point - points[p])))
        }
        return MotionSkeleton(names: names, parents: parents, neutral: neutral)
    }

    /// The same skeleton with the spine under the hips instead of beside them.
    static func skeletonWithSpineUnderHips() -> MotionSkeleton {
        var body = skeleton()
        guard let spine = names.firstIndex(of: "spine_1_joint"), let hips = names.firstIndex(of: "hips_joint") else { return body }
        let neutral = body.neutralTransforms
        body.parents[spine] = hips
        body.neutral[spine] = (neutral[hips].inverse * neutral[spine]).flat
        return body
    }
}
