import CryptoKit
import Foundation
import Testing
import simd
@testable import StudioKit

@Suite struct MannequinAssetTests {
    @Test func sampleReadbackRequiresVisibleShellWithClearMargins() throws {
        let side = 100
        let background = [UInt32](repeating: 0xFF355373, count: side * side)
        var pixels = background
        for y in 25..<75 {
            for x in 44..<56 { pixels[y * side + x] = 0xFFE3E6EA }
        }
        pixels[0] = 0xFFFFB326 // Orange diagnostics do not count as shell.
        try MannequinFrame.validateSamplePixels(pixels, side: side)
        for (x, y) in [(50, 0), (50, 99), (1, 50), (98, 50)] {
            var cropped = pixels
            cropped[y * side + x] = 0xFFFFFFFF
            #expect(throws: StudioError.self) { try MannequinFrame.validateSamplePixels(cropped, side: side) }
        }
        var fragment = background
        for x in 30..<70 { fragment[50 * side + x] = 0xFFFFFFFF }
        for invalid in [background, fragment, Array(pixels.dropLast())] {
            #expect(throws: StudioError.self) { try MannequinFrame.validateSamplePixels(invalid, side: side) }
        }
        #expect(throws: StudioError.self) { try MannequinFrame.validateSamplePixels([], side: 0) }
    }

    private func files() throws -> (body: Data, coatings: Data) {
        let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Mannequin")
        return try (Data(contentsOf:folder.appendingPathComponent("mannequin.nbsbody")),
                    Data(contentsOf:folder.appendingPathComponent("mannequin.nbsshade")))
    }

    @Test func originalBytesAndRigidTopology() throws {
        let (body,coatings) = try files()
        func digest(_ data: Data) -> String {
            SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
        }
        #expect(digest(body) == "44a8325d6f379cbe3739179077271f0a44182487b7281aadb2d7463013635d42")
        #expect(digest(coatings) == "3cc047fd90870c8c37039b4d13ca5f5f03e620af4ff3648e124f1ad5946b0e76")
        let asset = try #require(MannequinAsset(body:body,coatings:coatings))
        #expect(asset.rest.count == 18)
        #expect(asset.vertices.count == 17_370)
        #expect(asset.indices.count == 34_232 * 3)
        #expect(asset.links.count == asset.vertices.count)
        #expect(MemoryLayout<SIMD2<UInt8>>.stride == 2)
        #expect(asset.bindings.map(\.x) == asset.links)
        #expect(Set(asset.bindings.map(\.y)) == Set(UInt8(0)...UInt8(6)))
        #expect(Set(asset.links) == Set(UInt8(0)..<UInt8(18)))
        #expect(asset.rest[4].0.z < 0 && asset.rest[7].0.z > 0)
        #expect(asset.rest[10].0.z < 0 && asset.rest[14].0.z > 0)
        // The CC0 head endpoint is a stored Float32. Compare to its exact bits.
        #expect(asset.rest[3].1.y == Float(1.6899610757827759))
        #expect(asset.vertices.map { $0.position.y }.min() == 0)
        #expect(Array(asset.indices.prefix(3)) == [0,1,33])
        #expect(Array(asset.indices.suffix(3)) == [17369,17367,17340])
        #expect(asset.indices.allSatisfy { Int($0) < asset.vertices.count })
        #expect(stride(from:0,to:asset.indices.count,by:3).allSatisfy { t in
            let a = Int(asset.indices[t]), b = Int(asset.indices[t+1]), c = Int(asset.indices[t+2])
            return asset.links[a] == asset.links[b] && asset.links[b] == asset.links[c]
        })
    }

    @Test func sevenLinearFinishesAndSmoothRestNormals() throws {
        let (body,coatings) = try files()
        // Slices have nonzero start indices and may lack word alignment.
        let asset = try #require(MannequinAsset(body:(Data([0])+body).dropFirst(),
                                                coatings:(Data([0])+coatings).dropFirst()))
        let samples: [(Int, V3, Float)] = [
            (130,V3(0.80,0.83,0.85),171), (0,V3(0.028,0.038,0.052),255),
            (502,V3(0.27,0.33,0.39),148), (2874,V3(0.008,0.019,0.031),255),
            (1834,V3(1,0.182,0.025),199), (3164,V3(0.015,0.52,0.81),255),
            (632,V3(0.098,0.13,0.165),148)
        ]
        for (index,base,shade) in samples {
            let expected = base * (0.3 + 0.7 * (shade / 255))
            #expect(simd_distance(asset.vertices[index].color,expected) < 1e-6)
        }
        #expect(asset.vertices.allSatisfy { abs(simd_length($0.normal)-1) < 1e-5 })
        // Independent double-precision samples. The second lies on a crease where
        // smoothing changes the raw area-weighted normal by about 0.13.
        #expect(simd_distance(asset.vertices[0].normal,V3(0.634843,-0.772405,-0.019120)) < 1e-4)
        #expect(simd_distance(asset.vertices[1646].normal,V3(-0.025182,-0.852139,-0.522709)) < 1e-4)
    }

    @Test func rejectsInconsistentBuffersBeforeIndexing() throws {
        let (body,coatings) = try files()
        #expect(MannequinAsset(body:Data(),coatings:coatings) == nil)
        #expect(MannequinAsset(body:body.dropLast(),coatings:coatings) == nil)
        #expect(MannequinAsset(body:body,coatings:coatings.dropLast()) == nil)
        #expect(MannequinAsset(body:body + Data([0]),coatings:coatings) == nil)
        for offset in [0,8,12,16,20] {
            var bad = body
            bad[offset] ^= 255
            #expect(MannequinAsset(body:bad,coatings:coatings) == nil)
        }
        for offset in [0,8,12] {
            var bad = coatings
            bad[offset] ^= 255
            #expect(MannequinAsset(body:body,coatings:bad) == nil)
        }
    }

    @Test func rejectsBadLinksGeometryAndFinishes() throws {
        let (body,coatings) = try files()
        let points = 24 + 18 * 24
        let links = points + 12 * 17_370
        let weights = links + 4 * 17_370
        let triangles = weights + 4 * 17_370
        func rejected(_ offset: Int, _ bytes: [UInt8]) -> Bool {
            var changed = body
            changed.replaceSubrange(offset..<(offset+bytes.count),with:bytes)
            return MannequinAsset(body:changed,coatings:coatings) == nil
        }
        #expect(rejected(24,[0,0,192,127])) // NaN endpoint
        #expect(rejected(36,Array(body[24..<36]))) // zero length
        #expect(rejected(points,[0,0,128,127])) // infinite coordinate
        #expect(rejected(links,[18]))
        #expect(rejected(links,[1])) // valid link, wrong triangle
        #expect(rejected(weights,[128,127,0,0]))
        #expect(rejected(triangles,[255,255]))
        #expect(rejected(triangles,[1,0])) // duplicate corner
        var mixed = coatings
        mixed[12] = 2 // a different valid finish on the first corner
        #expect(MannequinAsset(body:body,coatings:mixed) == nil)
    }
}
