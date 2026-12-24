import simd

/// Only the character triangles change when switching display style. Keep diagnostic
/// geometry in the same coordinates, including the trajectory and the matched pose.
public struct MannequinFrame: Sendable {
    public let transforms: [simd_float4x4]
    public let gridEnd: Int
    public let skeleton: Range<Int>
    public let floor: Float
    /// Source displacement in stage units, then sin and cos of the source heading.
    public let groundTransform: SIMD4<Float>
    public let metresPerUnit: Float
    public let shadowPoints: [SIMD4<Float>]
    private let asset: MannequinAsset

    public var vertices: [Vertex] { asset.vertices }
    public var indices: [UInt16] { asset.indices }
    public var links: [UInt8] { asset.links }
    public var bindings: [SIMD2<UInt8>] { asset.bindings }

    /// Check the fixed Switchback sample in a square BGRA8 sRGB readback.
    /// Interactive close-ups are intentionally unrestricted.
    public static func validateSamplePixels(_ pixels: [UInt32], side: Int) throws {
        guard side > 0, pixels.count / side == side, pixels.count % side == 0 else {
            throw StudioError("Invalid Metal sample dimensions.")
        }
        let inset = max(1, side / 40)
        var shell = 0, top = side, bottom = -1
        for (index, pixel) in pixels.enumerated() {
            // Ignore the blue floor, dark surround and orange diagnostics.
            guard pixel & 255 > 140, (pixel >> 8) & 255 > 140, (pixel >> 16) & 255 > 140 else { continue }
            let x = index % side, y = index / side
            guard x >= inset, x < side - inset, y >= inset, y < side - inset else {
                throw StudioError("The sample mannequin reaches the edge of the Metal preview.")
            }
            shell += 1
            top = min(top, y)
            bottom = max(bottom, y)
        }
        guard shell > pixels.count / 500, bottom - top + 1 >= side / 3 else {
            throw StudioError("Missing or incomplete visible shell in the Metal preview.")
        }
    }

    init?(names: [String], parents: [Int], pose: Pose, gridEnd: Int, skeleton: Range<Int>,
          floor: Float, groundTransform: SIMD4<Float> = [0, 0, 0, 1], metresPerUnit: Float = 1,
          asset: MannequinAsset? = .bundled) {
        guard let asset, let maps = MannequinFit.transforms(names: names, parents: parents, pose: pose,
                                                           rest: asset.rest),
              maps.count == 18, maps.allSatisfy({ map in
                  let determinant = simd_determinant(map)
                  return determinant.isFinite && abs(determinant) > 1e-8
              }) else { return nil }
        self.asset = asset
        transforms = maps
        self.gridEnd = gridEnd
        self.skeleton = skeleton
        self.floor = floor
        self.groundTransform = groundTransform
        self.metresPerUnit = metresPerUnit
        // Shadow anchors are transformed alongside the boots, pelvis, chest and head.
        shadowPoints = [12,13,16,17,0,2,3,10,11,14,15].map { link in
            let (a,b) = asset.rest[link]
            return maps[link] * SIMD4<Float>((a + b) * 0.5, 1)
        }
    }
}
