import Foundation
import simd

private struct GLTFFile: Decodable {
    struct Asset: Decodable { let version: String }
    struct Buffer: Decodable { let byteLength: Int; let uri: String? }
    struct View: Decodable { let buffer, byteLength: Int; let byteOffset, byteStride: Int? }
    struct Accessor: Decodable {
        struct Sparse: Decodable {}
        let type: String
        let componentType, count: Int
        let bufferView, byteOffset: Int?
        let normalized: Bool?
        let sparse: Sparse?
    }
    let asset: Asset
    let nodes: [GLTF.Node]
    let buffers: [Buffer]
    let bufferViews: [View]
    let accessors: [Accessor]
    let animations: [GLTF.Animation]?
    let meshes: [GLTF.Shape]?
    let skins: [GLTF.Skin]?
}

/// Reads self-contained glTF 2.0 files without filesystem or network access.
struct GLTF {
    struct Node: Decodable {
        let name: String?
        let children: [Int]?
        let translation, rotation, scale, matrix: [Float]?
        let skin, mesh: Int?
    }
    struct Animation: Decodable {
        struct Sampler: Decodable { let input, output: Int; let interpolation: String? }
        struct Channel: Decodable {
            struct Target: Decodable { let node: Int?; let path: String }
            let sampler: Int
            let target: Target
        }
        let samplers: [Sampler]
        let channels: [Channel]
    }
    struct Shape: Decodable {
        struct Primitive: Decodable {
            let attributes: [String: Int]
            let indices, mode: Int?
        }
        let primitives: [Primitive]
    }
    struct Skin: Decodable { let joints: [Int]; let inverseBindMatrices: Int? }
    private let file: GLTFFile
    private let bytes: [Data]
    var nodes: [Node] { file.nodes }
    var animation: Animation? { file.animations?.first }
    var shapes: [Shape] { file.meshes ?? [] }
    var skins: [Skin] { file.skins ?? [] }
    let parents: [Int]
    let order: [Int]

    init(_ data: Data) throws {
        let invalid = StudioError("Invalid or unsupported glTF 2.0 scene.")
        var json = data
        var binary: Data?
        if data.starts(with: "glTF".utf8) {
            func word(_ offset: Int) -> Int {
                data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
            }
            guard data.count >= 20, word(4) == 2, word(8) == data.count, word(16) == 0x4E4F534A else { throw invalid }
            let end = 20 + word(12)
            guard end <= data.count else { throw invalid }
            json = data.subdata(in: 20..<end)
            if end < data.count {
                guard end + 8 <= data.count, word(end + 4) == 0x004E4942, end + 8 + word(end) <= data.count else { throw invalid }
                binary = data.subdata(in: end+8..<end+8+word(end))
            }
        }
        let file = try JSONDecoder().decode(GLTFFile.self, from: json)
        guard file.asset.version == "2.0", (1...4096).contains(file.nodes.count) else { throw invalid }
        self.file = file
        bytes = try file.buffers.enumerated().map { index, buffer in
            let result: Data
            if let uri = buffer.uri {
                guard uri.hasPrefix("data:"), let i = uri.range(of: ";base64,"),
                      let decoded = Data(base64Encoded: String(uri[i.upperBound...])) else {
                    throw StudioError("Use a .glb or a .gltf with embedded base64 buffers.")
                }
                result = decoded
            } else if index == 0, let binary { result = binary }
            else { throw invalid }
            guard buffer.byteLength > 0, buffer.byteLength <= result.count else { throw invalid }
            return result
        }
        var parents = [Int](repeating: -1, count: file.nodes.count)
        for (i, node) in file.nodes.enumerated() {
            for child in node.children ?? [] {
                guard parents.indices.contains(child), parents[child] == -1 else { throw invalid }
                parents[child] = i
            }
            for (v, n) in [(node.translation,3),(node.rotation,4),(node.scale,3),(node.matrix,16)] {
                if let v, v.count != n || !v.allSatisfy({ $0.isFinite && abs($0) <= 100_000 }) { throw invalid }
            }
        }
        var queue = parents.indices.filter { parents[$0] < 0 }
        var cursor = 0
        while cursor < queue.count {
            queue += file.nodes[queue[cursor]].children ?? []
            cursor += 1
        }
        guard queue.count == parents.count else { throw invalid }
        self.parents = parents
        order = queue
    }

    func read(_ index: Int, _ type: String, allowed: [Int] = [5126]) throws -> [Float] {
        let invalid = StudioError("Invalid glTF accessor \(index). Check data type, bounds and stride.")
        guard file.accessors.indices.contains(index) else { throw invalid }
        let a = file.accessors[index]
        guard a.type == type, allowed.contains(a.componentType),
              let width = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16][type],
              let size = [5121:1, 5123:2, 5125:4, 5126:4][a.componentType],
              let view = a.bufferView, file.bufferViews.indices.contains(view), a.sparse == nil,
              (1...4_000_000).contains(a.count), a.count * width <= 16_000_000 else { throw invalid }
        let v = file.bufferViews[view]
        guard bytes.indices.contains(v.buffer) else { throw invalid }
        let data = bytes[v.buffer]
        let start = v.byteOffset ?? 0, offset = a.byteOffset ?? 0, stride = v.byteStride ?? size * width
        guard start >= 0, start <= data.count, v.byteLength >= 0, v.byteLength <= file.buffers[v.buffer].byteLength - start,
              offset >= 0, offset <= v.byteLength, (size * width...252).contains(stride),
              (a.count-1) * stride + width * size <= v.byteLength - offset else { throw invalid }
        var result = [Float]()
        result.reserveCapacity(a.count * width)
        try data.withUnsafeBytes { bytes in
            for row in 0..<a.count {
                for col in 0..<width {
                    let i = start + offset + row * stride + col * size
                    let value: Float
                    switch a.componentType {
                    case 5121: value = Float(bytes[i]) / (a.normalized == true ? 255 : 1)
                    case 5123: value = Float(bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self)) / (a.normalized == true ? 65535 : 1)
                    case 5125: value = Float(bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                    default: value = bytes.loadUnaligned(fromByteOffset: i, as: Float.self)
                    }
                    guard value.isFinite else { throw invalid }
                    result.append(value)
                }
            }
        }
        return result
    }
}
