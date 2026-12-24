import Foundation
import simd

/// Rigid-link subset of Neural Biped Studio's NBSBODY1 and NBSCOAT1.
struct MannequinAsset: Sendable {
    /// Start and end of each link in metres. +X forward, +Y up, −Z left.
    /// Pelvis, abdomen, chest, head, then left/right arms (3 each) and legs (4 each).
    let rest: [(V3,V3)]
    let vertices: [Vertex]
    let links: [UInt8]
    /// Static Metal stream. Both link and finish are constant within each triangle.
    let bindings: [SIMD2<UInt8>]
    let indices: [UInt16]

    static let bundled: MannequinAsset? = {
        guard let shape = Bundle.main.url(forResource:"mannequin",withExtension:"nbsbody"),
              let paint = Bundle.main.url(forResource:"mannequin",withExtension:"nbsshade"),
              let body = try? Data(contentsOf:shape,options:.mappedIfSafe),
              let coatings = try? Data(contentsOf:paint,options:.mappedIfSafe) else { return nil }
        return MannequinAsset(body:body,coatings:coatings)
    }()

    /// Linear base reflectance in the order used by Biped's StageSkinShading.
    private static let finishes: [V3] = [
        V3(0.80,0.83,0.85), V3(0.028,0.038,0.052), V3(0.27,0.33,0.39),
        V3(0.008,0.019,0.031), V3(1,0.182,0.025), V3(0.015,0.52,0.81), V3(0.098,0.13,0.165)
    ]

    init?(body: Data, coatings: Data) {
        guard body.count >= 24, body.starts(with:"NBSBODY1".utf8),
              coatings.count >= 12, coatings.starts(with:"NBSCOAT1".utf8) else { return nil }
        let asset: Self? = body.withUnsafeBytes { (shape: UnsafeRawBufferPointer) in
            coatings.withUnsafeBytes { (paint: UnsafeRawBufferPointer) in
                Self(shape:shape,paint:paint)
            }
        }
        guard let asset else { return nil }
        self = asset
    }

    private init?(shape: UnsafeRawBufferPointer, paint: UnsafeRawBufferPointer) {
        func word(_ offset: Int) -> UInt32 {
            UInt32(littleEndian:shape.loadUnaligned(fromByteOffset:offset,as:UInt32.self))
        }
        func point(_ offset: Int) -> V3 {
            V3(Float(bitPattern:word(offset)),Float(bitPattern:word(offset+4)),Float(bitPattern:word(offset+8)))
        }
        let count = Int(word(8)), triangles = Int(word(12))
        let positionOffset = 24 + 18 * 24
        guard word(16) == 18, word(20) == 0, (1...65_536).contains(count),
              (1...1_000_000).contains(triangles),
              shape.count == positionOffset + 20 * count + 6 * triangles,
              paint.count == 12 + 2 * count,
              UInt32(littleEndian:paint.loadUnaligned(fromByteOffset:8,as:UInt32.self)) == word(8)
        else { return nil }

        var bones = [(V3,V3)]()
        for i in 0..<18 {
            let a = point(24 + i*24), b = point(36 + i*24)
            let length = simd_length(b-a)
            guard length.isFinite, length > 1e-5 else { return nil }
            bones.append((a,b))
        }

        // Positions, four bone slots and four weight slots are separate planes.
        // Reject blended skinning instead of silently dropping other influences.
        let boneOffset = positionOffset + 12 * count
        let weightOffset = boneOffset + 4 * count
        let indexOffset = weightOffset + 4 * count
        var points = [Vertex](), links = [UInt8]()
        points.reserveCapacity(count)
        links.reserveCapacity(count)
        for i in 0..<count {
            let position = point(positionOffset + 12*i)
            let link = word(boneOffset + 4*i)
            let finish = Int(paint[12 + 2*i])
            guard simd_length_squared(position).isFinite, link < 18, word(weightOffset + 4*i) == 255,
                  Self.finishes.indices.contains(finish) else { return nil }
            let shade = Float(paint[13 + 2*i]) / 255
            let color = Self.finishes[finish] * (0.3 + 0.7 * shade)
            points.append(Vertex(position:position,normal:.zero,color:color))
            links.append(UInt8(link))
        }

        var indices = [UInt16](), spread = [Float](repeating:0,count:count)
        indices.reserveCapacity(triangles * 3)
        for i in 0..<(triangles * 3) {
            let id = UInt16(littleEndian:shape.loadUnaligned(fromByteOffset:indexOffset + i*2,as:UInt16.self))
            guard Int(id) < count else { return nil }
            indices.append(id)
        }
        for t in stride(from:0,to:indices.count,by:3) {
            let a = Int(indices[t]), b = Int(indices[t+1]), c = Int(indices[t+2])
            guard links[a] == links[b], links[b] == links[c],
                  paint[12+2*a] == paint[12+2*b], paint[12+2*b] == paint[12+2*c] else { return nil }
            let face = simd_cross(points[b].position - points[a].position,points[c].position - points[a].position)
            let area = simd_length(face)
            guard area.isFinite, area > 0 else { return nil }
            points[a].normal += face
            points[b].normal += face
            points[c].normal += face
            spread[a] += area
            spread[b] += area
            spread[c] += area
        }
        guard Self.smooth(&points,spread:spread,indices:indices) else { return nil }
        rest = bones
        vertices = points
        self.links = links
        bindings = links.indices.map { SIMD2(links[$0], paint[12 + 2 * $0]) }
        self.indices = indices
    }

    /// Biped uses area-weighted normals. When faces around a vertex partly cancel,
    /// blend toward the reliable adjacent normals in four simultaneous passes.
    private static func smooth(_ points: inout [Vertex], spread: [Float], indices: [UInt16]) -> Bool {
        var firmness = [Float](repeating:1,count:points.count)
        for i in points.indices {
            let length = simd_length(points[i].normal)
            guard length.isFinite, length > 0, spread[i].isFinite else { return false }
            points[i].normal /= length
            let t = min(max((length / spread[i] - 0.3) / (0.75 - 0.3),0),1)
            firmness[i] = t * t * (3 - 2*t)
        }
        let creases = points.indices.filter { firmness[$0] < 1 }
        guard !creases.isEmpty else { return true }
        // The original face order and the repeated adjacent vertices matter to the blend.
        var neighbours = [Int:[Int]]()
        for t in stride(from:0,to:indices.count,by:3) {
            let a = Int(indices[t]), b = Int(indices[t+1]), c = Int(indices[t+2])
            if firmness[a] < 1 { neighbours[a,default:[]] += [b,c] }
            if firmness[b] < 1 { neighbours[b,default:[]] += [a,c] }
            if firmness[c] < 1 { neighbours[c,default:[]] += [a,b] }
        }
        for _ in 0..<4 {
            let next = creases.map { i in
                let adjacent = neighbours[i] ?? []
                var sum = V3.zero
                for k in stride(from:0,to:adjacent.count,by:2) {
                    let a = adjacent[k], b = adjacent[k+1]
                    sum += points[a].normal * firmness[a] + points[b].normal * firmness[b]
                }
                let around = simd_length(sum) > 1e-5 ? simd_normalize(sum) : .zero
                let blended = points[i].normal * firmness[i] + around * (1-firmness[i])
                return simd_length(blended) > 1e-5 ? simd_normalize(blended) : points[i].normal
            }
            for (i,n) in zip(creases,next) { points[i].normal = n }
        }
        return true
    }
}
