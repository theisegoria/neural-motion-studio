import Foundation

/// Only the positive integer and length-delimited wire types needed by these graphs.
private enum Wire {
    static func varint(_ value: Int) -> Data {
        var n = value, bytes = Data()
        while n >= 128 { bytes.append(UInt8(n & 127) | 128); n >>= 7 }
        bytes.append(UInt8(n)); return bytes
    }
    static func number(_ field: Int,_ value: Int) -> Data {
        varint(field << 3) + varint(value)
    }
    static func block(_ field: Int,_ value: Data) -> Data {
        varint((field << 3) | 2) + varint(value.count) + value
    }
    static func string(_ field: Int,_ value: String) -> Data {
        block(field,Data(value.utf8))
    }
    static func raw(_ values: [Float]) -> Data {
        values.withUnsafeBytes { Data($0) }
    }
}

extension Regressor {
    // Two dense layers with a tanh nonlinearity. See the Core ML Model, FeatureTypes
    // and NeuralNetwork schemas, and ONNX ModelProto, GraphProto and TensorProto.
    func coreML() -> Data {
        let n = Wire.number, b = Wire.block, s = Wire.string
        func io(_ name: String,_ width: Int) -> Data {
            s(1,name) + b(3,b(5,n(1,width) + n(2,65568)))
        }
        func dense(_ i: Int,_ input: String,_ output: String) -> Data {
            let m = widths[i], k = widths[i+1], weights = layers[i]
            let transposed = (0..<(m*k)).map { weights[($0 % m)*k+($0 / m)] }
            let w = b(20,b(1,Wire.raw(transposed)))
            let bias = b(21,b(1,Wire.raw(Array(weights.suffix(k)))))
            let params = n(1,m) + n(2,k) + n(10,1) + w + bias
            return b(1,s(1,"dense\(i)") + s(2,input) + s(3,output) + b(140,params))
        }
        let description = b(1,io("x",widths[0])) + b(10,io("y",widths[2]))
        let activation = b(1,s(1,"nonlinearity") + s(2,"a") + s(3,"h") + b(130,b(30,Data())))
        let graph = dense(0,"x","a") + activation + dense(1,"h","y")
        return n(1,4) + b(2,description) + b(500,graph)
    }

    func onnx(name: String) -> Data {
        let n = Wire.number, b = Wire.block, s = Wire.string
        func io(_ key: String,_ width: Int) -> Data {
            let shape = b(1,n(1,1)) + b(1,n(1,width))
            return s(1,key) + b(2,b(1,n(1,1) + b(2,shape)))
        }
        func op(_ kind: String,_ inputs: [String],_ output: String) -> Data {
            var item = Data()
            for key in inputs { item += s(1,key) }
            return b(1,item + s(2,output) + s(3,output) + s(4,kind))
        }
        func tensor(_ key: String,_ shape: [Int],_ values: [Float]) -> Data {
            var item = Data()
            for dimension in shape { item += n(1,dimension) }
            return b(5,item + n(2,1) + s(8,key) + b(9,Wire.raw(values)))
        }
        var graph = s(2,name)
        graph += op("MatMul",["x","w0"],"l0")
        graph += op("Add",["l0","b0"],"a")
        graph += op("Tanh",["a"],"h")
        graph += op("MatMul",["h","w1"],"l1")
        graph += op("Add",["l1","b1"],"y")
        for i in 0..<2 {
            let m = widths[i], k = widths[i+1]
            graph += tensor("w\(i)",[m,k],Array(layers[i].prefix(m*k)))
            graph += tensor("b\(i)",[k],Array(layers[i].suffix(k)))
        }
        graph += b(11,io("x",widths[0])) + b(12,io("y",widths[2]))
        return n(1,8) + s(2,"Neural Motion Studio") + b(7,graph) + b(8,n(2,17))
    }
}

/// Commit a whole bundle in a single same-volume move. Never merge with an existing export.
func writeMotionDirectory(to target: URL, populate: (URL) throws -> Void) throws {
    let files = FileManager.default
    let temporary = target.deletingLastPathComponent().appendingPathComponent(".motion-" + UUID().uuidString)
    try Task.checkCancellation()
    try files.createDirectory(at: temporary, withIntermediateDirectories: false)
    var committed = false
    defer { if !committed { try? files.removeItem(at: temporary) } }
    try populate(temporary)
    try Task.checkCancellation()
    try files.moveItem(at: temporary, to: target)
    committed = true
}

extension Engine {
    public static func copyRuntime(_ runtime: URL, to target: URL) throws {
        let files = FileManager.default
        try writeMotionDirectory(to: target) { temporary in
            for source in try files.contentsOfDirectory(at:runtime,includingPropertiesForKeys:nil) {
                try Task.checkCancellation()
                try files.copyItem(at: source, to: temporary.appendingPathComponent(source.lastPathComponent))
            }
        }
    }
}

extension Database {
    func exportNetworks(_ model: MotionModel, directory: URL) throws {
        try writeMotionDirectory(to: directory) { try writeNetworks(model, directory: $0) }
    }

    private func writeNetworks(_ model: MotionModel, directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        for (name,mlp) in [("projector",model.projector),("stepper",model.stepper),("decompressor",model.decompressor)] {
            try Task.checkCancellation()
            try mlp.coreML().write(to:directory.appendingPathComponent(name + ".mlmodel"),options:.atomic)
            try mlp.onnx(name:name).write(to:directory.appendingPathComponent(name + ".onnx"),options:.atomic)
            let input = (0..<mlp.widths[0]).map { sin(Float($0) * 0.37) }
            let check = try encoder.encode(["x":input,"y":mlp(input)])
            try check.write(to:directory.appendingPathComponent(name + ".json"),options:.atomic)
        }
        // Include actual motion features and the states they reach, plus the original synthetic probes.
        let count = min(16, standardized.count)
        var probes = [String: [[String: [Float]]]]()
        for i in 0..<count {
            let row = i * (standardized.count - 1) / max(1, count - 1)
            let query = standardized[row], state = model.projector(query)
            probes["projector", default: []].append(["x":query, "y":state])
            probes["stepper", default: []].append(["x":state, "y":model.stepper(state)])
            probes["decompressor", default: []].append(["x":state, "y":model.decompressor(state)])
        }
        try encoder.encode(probes).write(to:directory.appendingPathComponent("motion-vectors.json"),options:.atomic)
        try encoder.encode(["mean":mean,"inverseSD":invSD]).write(to:directory.appendingPathComponent("normalization.json"),options:.atomic)
        try skeleton(directory)
    }

    private func skeleton(_ directory: URL) throws {
        let meta: [String:Any] = ["joints":clip.names,"parents":clip.parents,"fps":60,"frames":clip.poses.count,"clipEndExclusive":clip.segments,"units":"m","up":"+Y"]
        let data = try JSONSerialization.data(withJSONObject:meta,options:[.prettyPrinted,.sortedKeys])
        try data.write(to:directory.appendingPathComponent("skeleton.json"),options:.atomic)
    }

    func cloth(_ directory: URL) throws {
        try writeMotionDirectory(to: directory, populate: writeCloth)
    }

    private func writeCloth(_ directory: URL) throws {
        try skeleton(directory)
        var rotations = Data(), translations = Data(), roots = Data()
        for pose in clip.poses {
            try Task.checkCancellation()
            let root = pose.t[0]; roots.floats([root.x,root.y,root.z])
            for i in pose.q.indices {
                let q = pose.q[i].vector, t = pose.t[i]
                rotations.floats([q.x,q.y,q.z,q.w])
                translations.floats([t.x,t.y,t.z])
            }
        }
        for (part,data) in [("rotations",rotations),("translations",translations),("root",roots)] {
            try data.write(to:directory.appendingPathComponent("pose.0.\(part).f32"),options:.atomic)
        }
    }
}

/// Full source transforms stay independent of the root-stripped matching database.
struct BipedReference: Codable {
    var schema = "neural-motion.reference/1"
    var fps = 60, units = "m", up = "+Y", forward = "+Z"
    var names: [String], parents: [Int], chains: [String:[Int]]
    var rest: [Float], clipEndExclusive: [Int]
    var poses: [[Float]], contacts: [Int]
}

extension Database {
    /// The exporter and its preflight use exactly the same prepared, filtered take.
    func bipedReference(_ project: Project) throws -> BipedReference {
        var rig = try project.retarget?.decode() ?? RetargetRig(clip)
        if project.retarget == nil {
            _ = try Clip.restRotations(project)
            if let data = project.input, !data.starts(with:"HIERARCHY".utf8),
               project.inputName?.lowercased().hasSuffix(".bvh") != true {
                let source = try GLTF(data).skeleton()
                guard source.names == clip.names, source.parents == clip.parents else {
                    throw StudioError("Source rig differs from the motion.")
                }
                var bind = source.rest
                if project["mirror"] > 0.5 {
                    let layout = try Clip(names:clip.names,parents:clip.parents,poses:[bind,bind])
                    bind = try layout.mirrored(project.mirrorPairs ?? MirrorPair.discover(clip.names)).poses[0]
                }
                rig.version = 2
                for j in rig.joints.indices {
                    if j > 0 { rig.joints[j].offset = bind.t[j] }
                    rig.joints[j].rotation = bind.q[j].vector
                }
            }
        }
        let chains = try rig.resolved()
        guard rig.names == clip.names, rig.parents == clip.parents,
              chains["leftLeg"]?.count == 3, chains["rightLeg"]?.count == 3 else {
            throw StudioError("Biped export requires a hip, knee and ankle on each side.")
        }
        let rest = Pose(t:rig.joints.map(\.offset),q:rig.joints.map { Q(vector:$0.rotation ?? identityQ.vector) })
        var poses = [[Float]](), flags = [Int]()
        for i in clip.poses.indices {
            try Task.checkCancellation()
            poses.append(clip.poses[i].vector)
            flags.append((contacts[0][i] > 0.5 ? 1 : 0) | (contacts[1][i] > 0.5 ? 2 : 0))
        }
        return BipedReference(names:clip.names,parents:clip.parents,chains:chains,rest:rest.vector,
                              clipEndExclusive:clip.segments,poses:poses,contacts:flags)
    }

    @discardableResult
    func biped(_ project: Project, to url: URL) throws -> BipedReadiness {
        let take = try bipedReference(project)
        let report = try take.readiness(sourceRows:clip.sourceRows)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(take)
        try BipedReference.checkSize(bytes.count)
        try Task.checkCancellation()
        try bytes.write(to:url,options:.atomic)
        return report
    }
}
