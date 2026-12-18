import Foundation
import simd

/// Bind the rigid Studio panels to a world-space pose. The caller can draw the
/// original skeleton when a complete pair of arms and legs cannot be resolved.
enum MannequinFit {
    private typealias Basis = simd_float3x3
    private static let x = V3(1, 0, 0), y = V3(0, 1, 0), z = V3(0, 0, 1)

    private struct Side {
        let shoulder, elbow, wrist, hip, knee, ankle: Int
        let toe: Int?

        init?(_ side: String, labels: [String: Int], parents: [Int]) {
            let short = String(side.prefix(1))
            func joint(_ terms: String...) -> Int? {
                for term in terms {
                    for name in [side + term, term + side, short + term, term + short] {
                        if let i = labels[name] { return i }
                    }
                }
                return nil
            }
            // In Switchback, Arm is the elbow. In Mixamo it is the shoulder
            // and ForeArm is the elbow. Skip any twist joints in between.
            guard let wrist = joint("hand", "wrist"),
                  let shoulder = joint("upperarm", "uparm", "humerus", "arm", "shoulder"),
                  let ankle = joint("foot", "ankle"),
                  let hip = joint("thigh", "upleg", "upperleg", "hip", "femur"),
                  let knee = joint("knee", "shin", "calf", "lowerleg", "leg", "tibia")
            else { return nil }
            let elbow = joint("forearm", "lowerarm", "elbow")
            let upper = elbow == nil ? joint("shoulder") : shoulder
            guard let upper, let middle = elbow ?? joint("arm") else { return nil }
            func contains(_ ancestor: Int, _ child: Int) -> Bool {
                var p = parents[child]
                while p >= 0 {
                    if p == ancestor { return true }
                    p = parents[p]
                }
                return false
            }
            guard contains(upper, middle), contains(middle, wrist),
                  contains(hip, knee), contains(knee, ankle) else { return nil }
            self.shoulder = upper
            self.elbow = middle
            self.wrist = wrist
            self.hip = hip
            self.knee = knee
            self.ankle = ankle
            toe = joint("toebase", "toes", "toe", "ball").flatMap { contains(ankle, $0) ? $0 : nil }
        }
    }

    private static func label(_ name: String) -> String {
        let local = name.split(whereSeparator: { $0 == ":" || $0 == "|" || $0 == "/" }).last ?? ""
        var key = local.lowercased().filter { $0.isLetter || $0.isNumber }
        if key.hasPrefix("mixamorig") { key.removeFirst("mixamorig".count) }
        if key.hasSuffix("joint") { key.removeLast("joint".count) }
        return key
    }

    private static func unit(_ v: V3) -> V3? {
        let n = simd_length(v)
        return n.isFinite && n > 1e-5 ? v / n : nil
    }

    private static func anchored(_ axes: Basis, at start: V3, to target: V3) -> simd_float4x4 {
        simd_float4x4(SIMD4(axes.columns.0, 0), SIMD4(axes.columns.1, 0),
                      SIMD4(axes.columns.2, 0), SIMD4(target - axes * start, 1))
    }

    /// Swing in joint-local space. The local offset stays constant through a
    /// turn or a straight knee, so neither needs a world-up or bend-plane pole.
    private static func aim(_ axis: V3, at direction: V3, from basis: Basis) -> Basis {
        let a = basis * axis
        if simd_dot(a, direction) < -0.99999 {
            let pole = basis * simd_normalize(simd_cross(axis, abs(axis.x) < 0.9 ? x : y))
            let halfTurn = Q(angle: .pi, axis: pole)
            return Basis(Q(from: -a, to: direction) * halfTurn) * basis
        }
        return Basis(Q(from: a, to: direction)) * basis
    }

    static func transforms(names: [String], parents: [Int], pose: Pose,
                           rest: [(V3, V3)]) -> [simd_float4x4]? {
        let p = pose.t
        guard rest.count == 18, (14...256).contains(names.count),
              parents.count == names.count, p.count == names.count, pose.q.count == names.count,
              parents[0] == -1, parents.indices.dropFirst().allSatisfy({ (0..<$0).contains(parents[$0]) }),
              p.allSatisfy({ simd_length_squared($0).isFinite }),
              pose.q.allSatisfy({ (0.5...1.5).contains(simd_length_squared($0.vector)) }),
              rest.allSatisfy({ unit($0.1 - $0.0) != nil }) else { return nil }
        var labels: [String: Int] = [:]
        for (i, name) in names.enumerated() { labels[label(name)] = i }
        guard let left = Side("left", labels: labels, parents: parents),
              let right = Side("right", labels: labels, parents: parents),
              parents[left.hip] >= 0, parents[left.hip] == parents[right.hip] else { return nil }

        let hips = (p[left.hip] + p[right.hip]) * 0.5
        let shoulders = (p[left.shoulder] + p[right.shoulder]) * 0.5
        let hipLine = p[right.hip] - p[left.hip]
        let shoulderLine = p[right.shoulder] - p[left.shoulder]
        let height = rest[2].1.y - rest[0].0.y
        let hipWidth = simd_distance(rest[10].0, rest[14].0)
        let shoulderWidth = simd_distance(rest[4].0, rest[7].0)
        guard let up = unit(shoulders - hips), height > 1e-5, hipWidth > 1e-5, shoulderWidth > 1e-5,
              let pelvicFront = unit(simd_cross(hipLine, up)),
              let chestFront = unit(simd_cross(shoulderLine, up)) else { return nil }

        // Switchback puts left on -X, camera captures on +X. Measure that
        // convention in the pelvis frame so turning past 90° cannot swap sides.
        let pelvis = pose.q[parents[left.hip]].normalized
        let sign: Float = simd_dot(hipLine, pelvis.act(x)) < 0 ? -1 : 1
        let bind = Basis(z, y, sign * x) // asset +X forward, +Y up, +Z right
        func frame(_ joint: Int) -> Basis { Basis(pose.q[joint].normalized) * bind }

        // Use fixed segment lengths for thickness, even during a crouch.
        func legLength(_ side: Side) -> Float {
            simd_distance(p[side.hip], p[side.knee]) + simd_distance(p[side.knee], p[side.ankle])
        }
        func length(_ i: Int) -> Float { simd_distance(rest[i].0, rest[i].1) }
        let size = (legLength(left) + legLength(right)) / (length(10) + length(11) + length(14) + length(15))
        guard size.isFinite, size > 1e-5 else { return nil }
        var result = Array(repeating: matrix_identity_float4x4, count: 18)
        func place(_ i: Int, _ axes: Basis, _ target: V3) {
            result[i] = anchored(axes, at: rest[i].0, to: target)
        }

        // The collar sits just above the shoulder pivots. A short or missing
        // neck must not shrink the helmet to the length of the final head joint.
        let head = labels["centerhead"] ?? labels["head"] ?? labels["neck"]
        let neck = shoulders + up * (0.06 * size)
        let lift = simd_distance(hips, neck) / height
        let hipScale = simd_length(hipLine) / hipWidth
        let chestScale = simd_length(shoulderLine) / shoulderWidth
        var pivot = hips
        for i in 0...2 {
            let blend = Float(i) / 2
            guard let front = unit(pelvicFront * (1 - blend) + chestFront * blend) else { return nil }
            let width = min(1.35 * size, max(0.75 * size, hipScale + (chestScale - hipScale) * blend))
            let axes = Basis(front * (sign * size), up * lift, simd_cross(up, front) * width)
            place(i, axes, pivot)
            pivot += axes * (rest[i].1 - rest[i].0)
        }
        let helmet = head.map(frame) ?? Basis(chestFront * sign, up, simd_cross(up, chestFront))
        place(3, helmet * size, pivot)

        for (side, arm, leg) in [(left, 4, 10), (right, 7, 14)] {
            for (i, a, b) in [(arm, side.shoulder, side.elbow), (arm + 1, side.elbow, side.wrist),
                              (leg, side.hip, side.knee), (leg + 1, side.knee, side.ankle)] {
                let delta = p[b] - p[a]
                guard let axis = unit(rest[i].1 - rest[i].0), let direction = unit(delta) else { return nil }
                let rotation = aim(axis, at: direction, from: frame(a))
                // Scale only along the bone. The two endpoints coincide with
                // the animated joints even when limb proportions differ.
                let stretch = simd_length(delta) / length(i) - size
                let along = Basis(axis * axis.x, axis * axis.y, axis * axis.z)
                place(i, rotation * (matrix_identity_float3x3 * size + along * stretch), p[a])
                if i == arm + 1 {
                    let wrist = pose.q[b].normalized * pose.q[a].normalized.inverse
                    place(i + 1, Basis(wrist) * rotation * size, p[b])
                }
            }

            // Remove the bind pose's toe-out. Preserve ankle pitch and roll,
            // using the toe marker for heading when the capture provides one.
            let foot = leg + 2, toe = foot + 1
            var flat = rest[foot].1 - rest[foot].0
            flat.y = 0
            guard let sole = unit(flat) else { return nil }
            let ankle = p[side.ankle]
            var axes = aim(sole, at: frame(side.ankle).columns.0, from: frame(side.ankle)) * size
            if let marker = side.toe {
                let delta = p[marker] - ankle
                let normal = frame(side.ankle).columns.1
                let horizontal = delta - normal * simd_dot(delta, normal)
                guard let forward = unit(horizontal) else { return nil }
                let basis = aim(sole, at: forward, from: frame(side.ankle))
                let stretch = simd_length(horizontal) / simd_length(flat) - size
                axes = basis * (matrix_identity_float3x3 * size + Basis(sole * sole.x, .zero, sole * sole.z) * stretch)
            }
            place(foot, axes, ankle)
            let toePivot = ankle + axes * (rest[toe].0 - rest[foot].0)
            let bend = side.toe.map { pose.q[$0].normalized * pose.q[side.ankle].normalized.inverse } ?? identityQ
            place(toe, Basis(bend) * axes, toePivot)
        }
        guard result.allSatisfy({ $0.determinant.isFinite && abs($0.determinant) > 1e-8 }) else { return nil }
        return result
    }
}
