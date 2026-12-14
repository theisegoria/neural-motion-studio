import Foundation
import simd

extension simd_float4x4 {
    public var position: SIMD3<Float> { SIMD3(columns.3.x, columns.3.y, columns.3.z) }

    /// The rotation of the upper 3×3 block with scale removed. A degenerate block gives identity.
    public var orientation: simd_quatf {
        let a = SIMD3(columns.0.x, columns.0.y, columns.0.z), b = SIMD3(columns.1.x, columns.1.y, columns.1.z)
        let c = simd_cross(a, b)
        guard simd_length(a) > 1e-6, simd_length(c) > 1e-6, a.x.isFinite, a.y.isFinite, a.z.isFinite,
              c.x.isFinite, c.y.isFinite, c.z.isFinite else { return simd_quatf(real: 1, imag: .zero) }
        let x = simd_normalize(a), z = simd_normalize(c)
        return simd_quatf(simd_float3x3(x, simd_cross(z, x), z)).normalized
    }

    public init(rotation: simd_quatf, position: SIMD3<Float>) {
        self.init(rotation)
        columns.3 = SIMD4(position, 1)
    }

    /// Sixteen values in column-major order, as stored in `raw.bin`.
    public var flat: [Float] {
        [columns.0, columns.1, columns.2, columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    }

    public init(flat v: [Float]) {
        self.init(SIMD4(v[0], v[1], v[2], v[3]), SIMD4(v[4], v[5], v[6], v[7]),
                  SIMD4(v[8], v[9], v[10], v[11]), SIMD4(v[12], v[13], v[14], v[15]))
    }

    var finite: Bool { flat.allSatisfy(\.isFinite) }
}

/// A capture skeleton as its source reports it: joint names, parents and the neutral pose.
/// Joints are in the source's own order. `raw.bin` stores one local transform per joint in
/// this order.
public struct MotionSkeleton: Codable, Equatable, Sendable {
    public var names: [String]
    /// −1 marks the joint without a parent.
    public var parents: [Int]
    /// Neutral local transforms, sixteen column-major values each, in metres.
    public var neutral: [[Float]]

    public init(names: [String], parents: [Int], neutral: [simd_float4x4]) {
        self.names = names
        self.parents = parents
        self.neutral = neutral.map(\.flat)
    }

    public var neutralTransforms: [simd_float4x4] { neutral.map { simd_float4x4(flat: $0) } }

    public func validate() throws {
        guard (3...256).contains(names.count), parents.count == names.count, neutral.count == names.count,
              Set(names).count == names.count, neutral.allSatisfy({ $0.count == 16 && $0.allSatisfy(\.isFinite) }),
              parents.enumerated().allSatisfy({ $1 >= -1 && $1 < names.count && $1 != $0 }),
              parents.filter({ $0 < 0 }).count == 1 else {
            throw CaptureError("Invalid skeleton definition.")
        }
        // Every joint must reach the root, whatever order the source lists them in.
        for start in names.indices {
            var id = start, steps = 0
            while parents[id] >= 0 {
                id = parents[id]
                steps += 1
                guard steps <= names.count else { throw CaptureError("The skeleton has a parent cycle.") }
            }
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Model-space transforms: each joint relative to the joint without a parent.
    public static func model(_ local: [simd_float4x4], parents: [Int]) -> [simd_float4x4] {
        var result = local, done = parents.map { $0 < 0 }
        func resolve(_ j: Int) {
            guard !done[j] else { return }
            resolve(parents[j])
            result[j] = result[parents[j]] * local[j]
            done[j] = true
        }
        for j in local.indices { resolve(j) }
        return result
    }
}
