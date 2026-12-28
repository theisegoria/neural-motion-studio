import Foundation
import simd

extension MotionTake {
    /// Writes the take as BVH for the studio's importer: offsets and root translation in
    /// centimetres, the root with six channels, every other joint with three rotation
    /// channels in Z, X, Y order, and an end site under every leaf.
    public func bvh() throws -> Data {
        guard (3..<256).contains(names.count), frameCount >= 2,
              frameCount <= Self.maximumFrames(jointCount: names.count, frameRate: frameRate) + 1 else {
            throw CaptureError("The take is too long for one BVH file. Split it into shorter takes.")
        }
        guard names.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }) else {
            throw CaptureError("BVH joint names cannot contain spaces.")
        }
        var out = [UInt8]()
        out.reserveCapacity(frameCount * (names.count * 3 + 3) * 10 + names.count * 160)
        func text(_ s: String) { out.append(contentsOf: Array(s.utf8)) }
        var children = [[Int]](repeating: [], count: names.count)
        for (j, p) in parents.enumerated() where p >= 0 { children[p].append(j) }

        text("HIERARCHY\n")
        func joint(_ j: Int, _ depth: Int) {
            let pad = String(repeating: "\t", count: depth)
            text("\(pad)\(j == 0 ? "ROOT" : "JOINT") \(names[j])\n\(pad){\n\(pad)\tOFFSET")
            for value in [offsets[j].x, offsets[j].y, offsets[j].z] {
                out.append(32)
                Self.append(Double(value) * 100, decimals: 5, to: &out)
            }
            text(j == 0 ? "\n\(pad)\tCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation\n"
                        : "\n\(pad)\tCHANNELS 3 Zrotation Xrotation Yrotation\n")
            if children[j].isEmpty {
                text("\(pad)\tEnd Site\n\(pad)\t{\n\(pad)\t\tOFFSET 0 0 0\n\(pad)\t}\n")
            }
            for child in children[j] { joint(child, depth + 1) }
            text("\(pad)}\n")
        }
        joint(0, 0)
        text("MOTION\nFrames: \(frameCount)\nFrame Time: ")
        Self.append(1 / frameRate, decimals: 9, to: &out)
        out.append(10)
        for f in 0..<frameCount {
            for value in [positions[f].x, positions[f].y, positions[f].z] {
                Self.append(Double(value) * 100, decimals: 5, to: &out)
                out.append(32)
            }
            for j in names.indices {
                let angles = Self.eulerZXY(rotations[f][j])
                for (i, angle) in [angles.z, angles.x, angles.y].enumerated() {
                    Self.append(Double(angle) * 180 / .pi, decimals: 4, to: &out)
                    out.append(i == 2 && j == names.count - 1 ? 10 : 32)
                }
            }
        }
        return Data(out)
    }

    /// Angles of q = Rz(z) · Rx(x) · Ry(y), the order the BVH channels are listed in.
    public static func eulerZXY(_ q: simd_quatf) -> SIMD3<Float> {
        let m = simd_float3x3(q.normalized)
        let sx = max(-1, min(1, m.columns.1.z))
        if abs(sx) > 0.999999 {
            // Gimbal lock: Z and Y turn about the same axis, so Y takes zero.
            return SIMD3(sx > 0 ? .pi / 2 : -.pi / 2, 0, atan2(m.columns.0.y, m.columns.0.x))
        }
        return SIMD3(asin(sx), atan2(-m.columns.0.z, m.columns.2.z), atan2(-m.columns.1.x, m.columns.1.y))
    }

    /// Fixed-point decimal text without locale, exponent or trailing zeros.
    public static func append(_ value: Double, decimals: Int, to out: inout [UInt8]) {
        var scale = 1.0
        for _ in 0..<decimals { scale *= 10 }
        let scaled = (abs(value) * scale).rounded()
        guard scaled.isFinite, scaled < 9e15 else {
            out.append(48)
            return
        }
        var n = UInt64(scaled)
        if n == 0 {
            out.append(48)
            return
        }
        if value < 0 { out.append(45) }
        var digits = [UInt8]()
        while n > 0 || digits.count <= decimals {
            digits.append(48 + UInt8(n % 10))
            n /= 10
        }
        // `digits` holds the least significant digit first.
        var fraction = Array(digits.prefix(decimals).reversed())
        while fraction.last == 48 { fraction.removeLast() }
        out.append(contentsOf: digits.dropFirst(decimals).reversed())
        if !fraction.isEmpty {
            out.append(46)
            out.append(contentsOf: fraction)
        }
    }

    /// The studio's rig JSON, version 2, for this take's skeleton: joints in the BVH's order,
    /// offsets in metres and the given chains. Chain joints that the take does not have are
    /// left out, and a chain left empty is omitted. `sourceChains` repeats the chains, so a
    /// clip on this skeleton maps onto the rig without relying on name detection, and so the
    /// block can be copied into another target rig. No joint states a `rotation`, because the
    /// rest pose is already on the world axes.
    public func rig(chains: [String: [String]]) throws -> Data {
        func rounded(_ v: Float) -> Double { (Double(v) * 1e6).rounded() / 1e6 }
        let joints: [[String: Any]] = names.indices.map { j in
            ["name": names[j], "parent": parents[j],
             "offset": j == 0 ? [0.0, 0.0, 0.0] : [rounded(offsets[j].x), rounded(offsets[j].y), rounded(offsets[j].z)]]
        }
        let present = Set(names)
        var kept = [String: [String]]()
        for (role, chain) in chains {
            let filtered = chain.filter(present.contains)
            if !filtered.isEmpty { kept[role] = filtered }
        }
        for side in ["leftLeg", "rightLeg"] {
            guard kept[side]?.count == 3 else {
                throw CaptureError("The rig needs a hip, knee and ankle in \(side).")
            }
        }
        let rig: [String: Any] = ["version": 2, "joints": joints, "chains": kept, "sourceChains": kept]
        return try JSONSerialization.data(withJSONObject: rig, options: [.sortedKeys, .prettyPrinted])
    }
}
