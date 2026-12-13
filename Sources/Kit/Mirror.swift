import Foundation
import simd

public struct MirrorPair: Codable, Hashable, Sendable, Identifiable {
    public let left, right: Int
    public var id: String { "\(left)-\(right)" }
    public init(_ left: Int,_ right: Int) { self.left = left; self.right = right }

    public static func discover(_ names: [String]) -> [MirrorPair] {
        var index = [String:Int]()
        for (i,name) in names.enumerated() { index[name.lowercased()] = i }
        var used = Set<Int>(), pairs = [MirrorPair]()
        for (i,name) in names.enumerated() where !used.contains(i) {
            let n = name.lowercased()
            var options = [String]()
            if n.contains("left") { options.append(n.replacingOccurrences(of:"left",with:"right")) }
            for delimiter in [".","_","-"," ",":"] {
                if n.hasSuffix(delimiter+"l") { options.append(String(n.dropLast())+"r") }
                if n.hasPrefix("l"+delimiter) { options.append("r"+String(n.dropFirst())) }
            }
            for candidate in options {
                guard let j = index[candidate], j != i, !used.contains(j) else { continue }
                pairs.append(MirrorPair(i,j))
                used.insert(i); used.insert(j)
                break
            }
        }
        return pairs
    }
}

extension Clip {
    func mirrored(_ pairs: [MirrorPair]) throws -> Clip {
        var permutation = Array(names.indices)
        for pair in pairs {
            let l = pair.left, r = pair.right
            guard l != r, l > 0, r > 0, names.indices.contains(l), names.indices.contains(r),
                  permutation[l] == l, permutation[r] == r else {
                throw StudioError("Mirror pairs must use distinct non-root joints exactly once.")
            }
            permutation[l] = r; permutation[r] = l
        }
        for (i,parent) in parents.enumerated() where parent >= 0 {
            guard parents[permutation[i]] == permutation[parent] else {
                throw StudioError("Mirror pairs must preserve the parent hierarchy. Pair left and right ancestors too.")
            }
        }
        var output = [Pose]()
        output.reserveCapacity(poses.count)
        for (i,pose) in poses.enumerated() {
            if i.isMultiple(of:64) { try Task.checkCancellation() }
            var reflected = pose
            for j in names.indices {
                let other = permutation[j]
                reflected.t[j] = pose.t[other] * V3(-1,1,1)
                // Reflection around the YZ plane conjugates the rotation by diag(-1,1,1).
                reflected.q[j] = Q(vector:pose.q[other].vector * SIMD4<Float>(1,-1,-1,1))
            }
            output.append(reflected)
        }
        return try Clip(names:names,parents:parents,poses:output,segments:segments)
    }
}
