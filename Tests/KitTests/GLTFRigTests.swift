import Foundation
import Testing
import simd
@testable import StudioKit

/// Seeded unit rotations for every non-root joint, as in the reference frame tests.
private func scrambled(_ count: Int, seed initial: UInt32) -> [Q?] {
    var seed = initial
    func next() -> Float {
        seed = 1664525 &* seed &+ 1013904223
        return Float(seed >> 8)/Float(1 << 24)*2-1
    }
    return (0..<count).map { j in
        let axis = simd_normalize(V3(next(),next(),next())+V3(0.001,0,0)), angle = 2.1*next()
        return j == 0 ? nil : Q(angle:angle,axis:axis)
    }
}

/// A binary glTF of the same motion on joints whose rest frames carry `local`.
private func scene(_ clip: Clip, local: [Q?]? = nil, animated: Bool = true, root: Q = identityQ) throws -> Data {
    var rest = Pose(t:clip.poses[0].t,q:Array(repeating:identityQ,count:clip.names.count))
    rest.t[0] = .zero
    var poses = clip.poses
    if let local, let frames = ReferenceFrames(parents:clip.parents,local:local) {
        for j in clip.names.indices.dropFirst() {
            rest.t[j] = frames.world[clip.parents[j]].inverse.act(rest.t[j])
            rest.q[j] = local[j] ?? identityQ
        }
        poses = poses.map { Pose(t:$0.t,q:frames.native($0.q)) }
    }
    rest.q[0] = root
    return try GLTF.encode(names:clip.names,parents:clip.parents,rest:rest,poses:animated ? poses:[])
}

private func project(_ input: Data, mirror: Bool = false) -> Project {
    var p = Project()
    p.input = input
    p.inputName = "walk.glb"
    p.preservePlants = false
    if mirror { p["mirror"] = 1 }
    return p
}

private func largestDistance(_ a: Clip, _ b: Clip, joints: [Int]? = nil) -> Float {
    var worst: Float = 0
    for i in a.poses.indices {
        let p = a.poses[i].world(a.parents).t, q = b.poses[i].world(b.parents).t
        for j in joints ?? Array(p.indices) { worst = max(worst,simd_distance(p[j],q[j])) }
    }
    return worst
}

private func close(_ a: SIMD4<Float>?, _ b: Q?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    return abs(simd_dot(a,b.vector)) > 1-1e-6
}

private let blenderRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

/// One metre of root travel with a separate facial mesh and a single morph weight.
private func facialTake(sibling: Bool, facialPath: String? = "weights", sampler: Int = 1) -> Data {
    var payload = Data()
    payload.floats([0,0,0, 1,0,0, 0,1,0, 0,0,0, 0,0,0, 0,0.1,0])
    payload.floats([0,1, 0,1,0, 0,1,1, 0,1])
    let channel = facialPath.map { ",{\"sampler\":\(sampler),\"target\":{\"node\":8,\"path\":\"\($0)\"}}" } ?? ""
    let file = """
    {"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":\(sibling ? "[7]" : "[7,8]")}],
    "nodes":[{"name":"Hips","children":[1,2]},
    {"name":"LeftThigh","translation":[-0.1,0,0],"children":[3]},
    {"name":"RightThigh","translation":[0.1,0,0],"children":[4]},
    {"name":"LeftShin","translation":[0,-0.5,0],"children":[5]},
    {"name":"RightShin","translation":[0,-0.5,0],"children":[6]},
    {"name":"LeftFoot","translation":[0,-0.5,0]},{"name":"RightFoot","translation":[0,-0.5,0]},
    {"name":"Armature","children":\(sibling ? "[0,8]" : "[0]")},{"name":"Face","mesh":0}],
    "skins":[{"joints":[0,1,2,3,4,5,6]}],
    "meshes":[{"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":1}]}]}],
    "buffers":[{"byteLength":112,"uri":"data:application/octet-stream;base64,\(payload.base64EncodedString())"}],
    "bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":36},
    {"buffer":0,"byteOffset":72,"byteLength":8},{"buffer":0,"byteOffset":80,"byteLength":24},
    {"buffer":0,"byteOffset":104,"byteLength":8}],
    "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},
    {"bufferView":1,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[0,0.1,0]},
    {"bufferView":2,"componentType":5126,"count":2,"type":"SCALAR","min":[0],"max":[1]},
    {"bufferView":3,"componentType":5126,"count":2,"type":"VEC3"},
    {"bufferView":4,"componentType":5126,"count":2,"type":"SCALAR"}],
    "animations":[{"samplers":[{"input":2,"output":3},{"input":2,"output":4}],
    "channels":[{"sampler":0,"target":{"node":0,"path":"translation"}}\(channel)]}]}
    """
    return Data(file.utf8)
}

@Test func gltfMorphOnlyMeshesNeverChangeBodyMotion() throws {
    let baseline = try Clip.gltf(GLTF(facialTake(sibling:false,facialPath:nil)))
    for sibling in [false,true] {
        let scene = try GLTF(facialTake(sibling:sibling))
        let input = try Clip.gltf(scene)
        #expect(input.names == baseline.names && input.parents == baseline.parents)
        #expect(input.names.first == "Hips" && input.names.count == 7)
        #expect(input.poses.map(\.vector) == baseline.poses.map(\.vector))
        #expect(input.poses.last?.t[0].z == 1)
        #expect(try scene.skeleton().names == baseline.names)

        // A body-only first take and a talking second take share the same rig.
        var project = Project()
        project.input = facialTake(sibling:false,facialPath:nil)
        project.inputName = "walk.gltf"
        project.additionalClips = [ClipInput(name:"talk.gltf",bytes:facialTake(sibling:sibling))]
        let combined = try Clip.concatenate(Project.read(project.encoded()))
        #expect(combined.names == baseline.names && combined.feet == baseline.feet)
        #expect(combined.segments == [baseline.poses.count, 2 * baseline.poses.count])
        #expect(combined.poses.map(\.vector) == (baseline.poses + baseline.poses).map(\.vector))
    }
    // A second animated transform root remains unsupported, and a morph
    // channel with a missing sampler must still fail validation.
    #expect(throws:StudioError.self) { try Clip.gltf(GLTF(facialTake(sibling:false,facialPath:"translation",sampler:0))) }
    #expect(throws:StudioError.self) { try Clip.gltf(GLTF(facialTake(sibling:true,sampler:8))) }
}

/// Independent dense keys with an accessor offset inside the animation view.
private func packedTake(_ component: Int, _ values: [Int], mode: String = "LINEAR",
                        times: [Float] = [0, 0.5], normalized: Bool? = true,
                        binary: Bool = false, path: String = "rotation", shortView: Bool = false) throws -> Data {
    var blob = Data()
    blob.floats(times)
    let offset = blob.count
    blob.integer(0xAABBCCDD)
    let size = component <= 5121 ? 1 : (component <= 5123 ? 2 : 4)
    for v in values {
        let bits = component == 5126 ? Float(v).bitPattern : UInt32(truncatingIfNeeded: v)
        withUnsafeBytes(of: bits.littleEndian) { blob.append(contentsOf: $0.prefix(size)) }
    }
    let nodes: [[String:Any]] = [
        ["name":"Hips","children":[1,2]],
        ["name":"LeftThigh","children":[3]], ["name":"RightThigh","children":[4]],
        ["name":"LeftShin","translation":[0,-0.5,0],"children":[5]],
        ["name":"RightShin","translation":[0,-0.5,0],"children":[6]],
        ["name":"LeftFoot","translation":[0,-0.5,0]], ["name":"RightFoot","translation":[0,-0.5,0]]
    ]
    let views = [["buffer":0,"byteLength":offset],
                 ["buffer":0,"byteOffset":offset,"byteLength":blob.count - offset - (shortView ? 1 : 0)]]
    var output: [String:Any] = ["bufferView":1,"byteOffset":4,"componentType":component,
                                 "count":values.count / (path == "rotation" ? 4 : 3),
                                 "type":path == "rotation" ? "VEC4" : "VEC3"]
    if let normalized { output["normalized"] = normalized }
    let input: [String:Any] = ["bufferView":0,"componentType":5126,"count":times.count,
                               "type":"SCALAR","min":[0],"max":[0.5]]
    let sampler: [String:Any] = ["input":0,"output":1,"interpolation":mode]
    let channel: [String:Any] = ["sampler":0,"target":["node":1,"path":path]]
    var buffer: [String:Any] = ["byteLength":blob.count]
    if !binary { buffer["uri"] = "data:application/octet-stream;base64," + blob.base64EncodedString() }
    let file: [String:Any] = [
        "asset":["version":"2.0"],"scene":0,"scenes":[["nodes":[0]]],"nodes":nodes,
        "skins":[["joints":Array(nodes.indices)]],"buffers":[buffer],"bufferViews":views,
        "accessors":[input,output],"animations":[["samplers":[sampler],"channels":[channel]]]
    ]
    var json = try JSONSerialization.data(withJSONObject:file,options:[.sortedKeys])
    if !binary { return json }
    while !json.count.isMultiple(of: 4) { json.append(32) }
    var glb = Data("glTF".utf8)
    glb.integer(2); glb.integer(28 + json.count + blob.count)
    glb.integer(json.count); glb.integer(0x4E4F534A); glb.append(json)
    glb.integer(blob.count); glb.integer(0x004E4942); glb.append(blob)
    return glb
}

@Test func gltfPackedRotationsMatchAcrossClipsCLIAndBipedExport() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    // Each endpoint is a unit quaternion after division by its storage maximum.
    let keys = [(5120,127,-75,10,102), (5121,255,153,0,204),
                (5122,32767,-19302,3733,26214), (5123,65535,39321,0,52428)]
    var inputs = [ClipInput](), paths = [String]()
    for (component,one,x,y,w) in keys {
        let binary = component >= 5122
        let data = try packedTake(component,[0,0,0,one, x,y,0,w],binary:binary)
        let name = String(component) + (binary ? ".glb" : ".gltf")
        let url = dir.appendingPathComponent(name)
        try data.write(to:url)
        paths.append(url.path)
        inputs.append(ClipInput(name:name,bytes:data))
    }
    let edited = try Project().editingClips(.replace(inputs))
    let reopened = try Project.read(edited.encoded())
    #expect(reopened.clipInputs == inputs)
    let clip = try Clip.load(reopened)
    let projectURL = dir.appendingPathComponent("Hips.nmotionproject")
    let cli = dir.appendingPathComponent("CLI.nbref"), app = dir.appendingPathComponent("Editor.nbref")
    _ = try Engine.run(["import"] + paths + ["--out",projectURL.path])
    _ = try Engine.run(["biped",projectURL.path,"--out",cli.path])
    try Engine.exportChoice(reopened,name:"Biped",to:app)
    let data = try Data(contentsOf:cli)
    #expect(try Data(contentsOf:app) == data)
    let take = try JSONDecoder().decode(BipedReference.self,from:data)
    try #require(take.clipEndExclusive == [31,62,93,124] && take.poses.count == 124)
    #expect(take.poses == clip.poses.map(\.vector))
    let hip = try #require(take.chains["leftLeg"]?.first)
    for (i,key) in keys.enumerated() {
        let end = SIMD4<Float>(Float(key.2),Float(key.3),0,Float(key.4)) / Float(key.1)
        let middle = simd_normalize(identityQ.vector + end)
        let pose = Pose.from(take.poses[31*i + 15])
        #expect(simd_distance(pose.q[hip].vector,middle) < 1e-6)
        #expect(simd_distance(clip.poses[31*i + 30].q[hip].vector,end) < 1e-6)
    }
}

@Test func gltfPackedStepAndCubicRespectSignedExtremesAndTangentScale() throws {
    let formats = [(5120,-128,127),(5121,255,255),(5122,-32768,32767),(5123,65535,65535)]
    for (component,x,one) in formats {
        let sign: Float = x < 0 ? -1 : 1
        let step = try Clip.gltf(GLTF(packedTake(component,[0,0,0,one, x,0,0,0],mode:"STEP")))
        #expect(simd_distance(step.poses[29].q[1].vector,identityQ.vector) < 1e-6)
        #expect(abs(step.poses[30].q[1].imag.x - sign) < 1e-6)
        // The outgoing tangent has length √2. At u=1/2 its coefficient
        // is 0.5 seconds × 1/8. Only the interpolated quaternion is normalized.
        let curve = [0,0,0,0, 0,0,0,one, x,0,one,0, 0,0,0,0, 0,0,0,one, 0,0,0,0]
        let cubic = try Clip.gltf(GLTF(packedTake(component,curve,mode:"CUBICSPLINE")))
        let expected = simd_normalize(SIMD4<Float>(sign * 0.0625,0,0.0625,1))
        #expect(simd_distance(cubic.poses[15].q[1].vector,expected) < 1e-6)
    }
}

@Test func gltfPackedRotationsRejectAmbiguousEncodingAndMissingKeys() throws {
    let keys = [0,0,0,1, 1,0,0,0]
    let invalid = [
        try packedTake(5120,keys,normalized:nil), try packedTake(5123,keys,normalized:false),
        try packedTake(5126,keys), try packedTake(5125,keys),
        try packedTake(5121,[0,0,0, 1,1,1],path:"translation"),
        try packedTake(5122,keys,shortView:true),
        // The zero key and both neighbours fall between ticks 6 and 7.
        try packedTake(5121,[0,0,0,255, 0,0,0,255, 0,0,0,0, 0,0,0,255, 0,0,0,255],
                       mode:"STEP",times:[0,0.101,0.102,0.103,0.5])
    ]
    for data in invalid { #expect(throws:StudioError.self) { try Clip.gltf(GLTF(data)) } }
}

/// An authored three-joint glTF independent of Motion's linear GLB writer.
/// The three tracks use different clocks. Each key has in, value, out vectors.
private struct CubicTake {
    var times: [Float] = [0.25,0.75,1.75]
    var translation: [Float] = [
        0,0,0, 0,1,1, 0,0,4,
        0,0,-2, 0,1,3, 0,0,0,
        0,0,4, 0,1,6, 0,0,0
    ]
    var rotation: [Float] = [
        0,0,0,0, 0,0,0,1, 0,0,4,0,
        0,0,0,0, 0,0,0.8,-0.6, 0,0,0,0
    ]
    var scale: [Float] = [0,0,0, 1,1,1, 0,0,0, 0,0,0, 1,1,1, 0,0,0]

    func bytes() throws -> Data {
        var blob = Data(), views = [[String:Int]](), accessors = [[String:Any]]()
        func add(_ values: [Float], _ width: Int) {
            let kind = width == 1 ? "SCALAR" : "VEC\(width)"
            var row: [String:Any] = ["type":kind,"componentType":5126,"bufferView":views.count,"count":values.count/width]
            if width == 1 { row["min"] = [values.first!]; row["max"] = [values.last!] }
            accessors.append(row)
            views.append(["buffer":0,"byteOffset":blob.count,"byteLength":values.count*4])
            blob.floats(values)
        }
        add(times,1); add(translation,3)
        add([0,0.5],1); add(rotation,4)
        add([0,1],1); add(scale,3)
        let nodes: [[String:Any]] = [
            ["name":"Hips","children":[1,2]],
            ["name":"LeftFoot","translation":[-0.1,-1,0]],
            ["name":"RightFoot","translation":[0.1,-1,0]]
        ]
        let samplers: [[String:Any]] = (0..<3).map { ["input":2*$0,"output":2*$0+1,"interpolation":"CUBICSPLINE"] }
        let channels: [[String:Any]] = [
            ["sampler":0,"target":["node":0,"path":"translation"]],
            ["sampler":1,"target":["node":1,"path":"rotation"]],
            ["sampler":2,"target":["node":2,"path":"scale"]]
        ]
        let file: [String:Any] = [
            "asset":["version":"2.0"],"scene":0,"scenes":[["nodes":[0]]],"nodes":nodes,
            "buffers":[["byteLength":blob.count,"uri":"data:application/octet-stream;base64,"+blob.base64EncodedString()]],
            "bufferViews":views,"accessors":accessors,"animations":[["samplers":samplers,"channels":channels]]
        ]
        return try JSONSerialization.data(withJSONObject:file,options:[.sortedKeys])
    }
}

@Test func gltfCubicPreservesCurveTimingAndQuaternionSignsThroughImport() throws {
    let bytes = try CubicTake().bytes()
    let input = ClipInput(name:"spline.gltf",bytes:bytes)
    let edited = try Project().editingClips(.replace([input]))
    let opened = try Project.read(edited.encoded())
    #expect(opened.clipInputs == [input])
    let clip = try Database(project:opened).clip
    try #require(clip.poses.count == 106)
    // Hold until the first key. Segment lengths are 0.5 s and 1 s.
    #expect(clip.poses[0].t[0].z == 1)
    #expect(clip.poses[15].t[0].z == 1)
    #expect(clip.poses[30].t[0].z == 2.375)
    #expect(clip.poses[45].t[0].z == 3)
    #expect(clip.poses[75].t[0].z == 4)
    #expect(clip.poses[105].t[0].z == 6)
    let halfway = simd_normalize(SIMD4<Float>(0,0,0.65,0.2))
    #expect(simd_distance(clip.poses[15].q[1].vector,halfway) < 1e-6)
    #expect(simd_distance(clip.poses[105].q[1].vector,SIMD4<Float>(0,0,0.8,-0.6)) < 1e-6)

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    let source = dir.appendingPathComponent(input.name)
    let target = dir.appendingPathComponent("spline.nmotionproject")
    try bytes.write(to:source)
    #expect(try Engine.run(["import",source.path,"--out",target.path]) == "Imported 106 frames at 60 Hz.")
    let imported = try Clip.load(Project.read(Data(contentsOf:target)))
    #expect(imported.poses.map(\.vector) == clip.poses.map(\.vector))
}

@Test func gltfCubicRejectsMalformedOrUnrepresentableMotionBeforeAppend() throws {
    let good = ClipInput(name:"good.gltf",bytes:try CubicTake().bytes())
    let original = try Project().editingClips(.replace([good]))
    func rejects(_ change: (inout CubicTake) -> Void) throws {
        var take = CubicTake()
        change(&take)
        let input = ClipInput(name:"bad.gltf",bytes:try take.bytes())
        #expect(throws:StudioError.self) { try original.editingClips(.append([input])) }
    }
    try rejects { $0.times = [0]; $0.translation = Array($0.translation.prefix(9)) }
    try rejects { $0.translation.removeLast(3) }
    try rejects { $0.scale[6] = 1 } // Unit keys conceal stretching between samples.
    try rejects { $0.scale[10] = 1 }
    try rejects { $0.rotation[7] = 0 }
    try rejects { $0.rotation[10] = 0; $0.rotation[18] = 0; $0.rotation[19] = -1 } // Midpoint vanishes.
    try rejects { $0.translation[5] = 99_999; $0.translation[14] = 99_999; $0.translation[8] = 80_000 }
    #expect(original.clipInputs == [good])
}

@Test func gltfLegacyFootAndMirrorAssignmentsFollowJointIdentity() throws {
    let bytes = facialTake(sibling:true)
    var old = project(bytes)
    // The former breadth-first order began with Armature, Hips, Face.
    // Each shin now occupies the slot two places before its former index.
    old["leftFoot"] = 5
    old["rightFoot"] = 6
    old.mirrorPairs = [MirrorPair(3,4),MirrorPair(5,6),MirrorPair(7,8)]
    func unmarked(_ bytes: Data) throws -> Data {
        var json = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
        json.removeValue(forKey:"rigidJointSlots")
        return try JSONSerialization.data(withJSONObject:json)
    }
    let restored = try Project.read(unmarked(old.encoded()))
    let clip = try Clip.load(restored)
    #expect(clip.feet.map { clip.names[$0] } == ["LeftShin","RightShin"])
    #expect(restored.mirrorPairs == [MirrorPair(1,2),MirrorPair(3,4),MirrorPair(5,6)])
    #expect(restored.input == bytes)
    #expect(try Project.read(restored.encoded()) == restored)

    let record = try TrainingRecord(project:old)
    var saved = try #require(JSONSerialization.jsonObject(with:JSONEncoder().encode(record)) as? [String:Any])
    saved["settings"] = try unmarked(record.settings).base64EncodedString()
    let previous = try JSONDecoder().decode(TrainingRecord.self,from:JSONSerialization.data(withJSONObject:saved))
    let recovered = try project(bytes).restoring(previous)
    #expect(recovered == restored)
    var current = restored
    current["leftFoot"] = 5
    #expect(try Clip.load(Project.read(current.encoded())).feet == [5,4])
    old["leftFoot"] = 2 // The old mesh slot can never silently select a different joint.
    #expect(throws:StudioError.self) { try Project.read(unmarked(old.encoded())) }
}

@Test func blenderWalkMatchesEvaluatedWorldPositionsAndTransfers() throws {
    let data = try Data(contentsOf: blenderRoot.appendingPathComponent("Examples/Blender/Walk.glb"))
    let expected = try JSONDecoder().decode([Int: [String: V3]].self, from:
        Data(contentsOf: blenderRoot.appendingPathComponent("Tests/Blender/WalkReference.json")))
    let g = try GLTF(data)
    let rig = try RetargetRig(gltf: g)
    let input = try Clip.gltf(g)
    // Blender's scene starts at frame 1. The first animation key is at 1/60 s, with
    // the initial pose held over tick zero. Do not move other curves to a new origin.
    try #require(input.names.count == 17 && input.names.first == "Hips" && input.poses.count == 122)
    #expect(rig.names == input.names && !input.names.contains("Armature"))
    #expect(rig.chains["leftLeg"] == ["Thigh.L", "Shin.L", "Foot.L"])
    #expect(rig.chains["rightArm"] == ["UpperArm.R", "Forearm.R", "Hand.R"])
    #expect(input.poses[0].t == input.poses[1].t)
    var p = project(data)
    try p.setTarget(data, filename: "Walk.glb")
    let db = try Database(project: p)
    let result = try #require(db.retarget)
    #expect(result.dropped.isEmpty && result.atRest.isEmpty)
    try #require(db.clip.names == input.names && db.clip.poses.count == input.poses.count)
    var peak: Float = 0, transferred: Float = 0
    try #require(expected.count == 11)
    for (tick, sample) in expected {
        try #require(input.poses.indices.contains(tick + 1) && sample.count == input.names.count)
        let source = input.poses[tick + 1].world(input.parents).t
        let target = db.clip.poses[tick + 1].world(db.clip.parents).t
        for (joint, name) in input.names.enumerated() {
            let reference = try #require(sample[name])
            peak = max(peak, simd_distance(reference, source[joint]))
            transferred = max(transferred, simd_distance(reference, target[joint]))
        }
    }
    print("Blender walk maximum world error in metres: import \(peak), transfer \(transferred)")
    #expect(peak < 0.00002)
    #expect(transferred < 0.00002)
    #expect(simd_distance(input.poses[1].t[0], input.poses[121].t[0]) > 2)
}

@Test func blenderScaleChecksAndWrapperSelection() throws {
    let data = try Data(contentsOf: blenderRoot.appendingPathComponent("Examples/Blender/Walk.glb"))
    let size = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self))) }
    let json = try #require(JSONSerialization.jsonObject(with: data[20..<20+size]) as? [String: Any])
    let payload = Data(data[(28+size)...])
    func scene(nodes: [[String: Any]], bytes: Data) throws -> GLTF {
        var result = json
        result["nodes"] = nodes
        result["buffers"] = [["uri": "data:application/octet-stream;base64," + bytes.base64EncodedString(),
                               "byteLength": bytes.count]]
        return try GLTF(JSONSerialization.data(withJSONObject: result))
    }
    let original = try #require(json["nodes"] as? [[String: Any]])
    let wrapper = try #require(original.firstIndex { ($0["name"] as? String) == "Armature" })
    var translated = original
    translated[wrapper]["translation"] = [1, 0, 0]
    let preserved = try scene(nodes: translated, bytes: payload).skeleton()
    #expect(preserved.names.first == "Armature" && preserved.rest.t[0] == V3(1, 0, 0))
    var scaled = original
    scaled[wrapper]["scale"] = [1, 1.001, 1]
    let stretched = try scene(nodes: scaled, bytes: payload)
    #expect(throws: StudioError.self) { try stretched.skeleton() }
    // Modify one scale sample in the export. The reader must inspect every component.
    let source = try GLTF(data)
    let anim = try #require(source.animation)
    let index = try #require(anim.channels.first { $0.target.path == "scale" }?.sampler)
    let accessors = try #require(json["accessors"] as? [[String: Any]])
    let accessor = accessors[anim.samplers[index].output]
    let views = try #require(json["bufferViews"] as? [[String: Any]])
    let view = views[try #require(accessor["bufferView"] as? Int)]
    let offset = (view["byteOffset"] as? Int ?? 0) + (accessor["byteOffset"] as? Int ?? 0)
    var keys = payload
    try #require(offset + 12 <= keys.count)
    withUnsafeBytes(of: Float(0.99).bitPattern.littleEndian) {
        keys.replaceSubrange((offset+8)..<(offset+12), with: $0)
    }
    let animated = try scene(nodes: original, bytes: keys)
    #expect(throws: StudioError.self) { try Clip.gltf(animated) }
}

@Test func gltfRestRotationsFillBothRigs() throws {
    let (input,_) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    let (expected,_) = try referenceStride(spine:3,legs:1.2,arms:0.8,fingers:false)
    let sourceLocal = scrambled(input.names.count,seed:77), targetLocal = scrambled(expected.names.count,seed:78)

    // Shared axes: identity rest frames and a version 1 rig, kept byte for byte.
    var shared = project(try scene(input))
    let template = try JSONEncoder().encode(RetargetRig(Clip.gltf(GLTF(scene(expected)))))
    try shared.setTarget(template,filename:"Target.json")
    #expect(shared.retarget?.bytes == template && shared.targetName == "Target.json")
    #expect(!String(decoding:template,as:UTF8.self).contains("otation"))

    // Rotated rest frames on both rigs. Nothing is typed.
    var rotated = project(try scene(input,local:sourceLocal))
    try rotated.setTarget(scene(expected,local:targetLocal,animated:false),filename:"Target.glb")
    #expect(rotated.targetName == "Target.rig.json")
    let rig = try #require(try rotated.retarget?.decode())
    #expect(rig.version == 2 && rig.names.count == expected.names.count)
    for (j,name) in expected.names.enumerated() {
        let joint = try #require(rig.joints.first { $0.name == name })
        #expect(close(joint.rotation,targetLocal[j]),"target \(name)")
    }
    #expect(rig.sourceRotations?.count == input.names.count-1)
    for (j,name) in input.names.enumerated() {
        #expect(close(rig.sourceRotations?[name],sourceLocal[j]),"source \(name)")
    }
    // The filled rig survives a save and reopen and is not filled twice.
    let saved = try #require(rotated.retarget?.bytes)
    rotated = try Project.read(rotated.encoded())
    var again = rotated
    try again.setTarget(saved,filename:"Target.rig.json")
    #expect(again.retarget?.bytes == saved)

    let a = try Database(project:shared), b = try Database(project:rotated)
    #expect(a.clip.names == b.clip.names && a.clip.feet == b.clip.feet)
    #expect(b.retarget?.atRest == a.retarget?.atRest && b.retarget?.dropped == a.retarget?.dropped)
    #expect(b.retarget?.mappedChains == a.retarget?.mappedChains && (a.retarget?.mappedChains.count ?? 0) >= 5)
    let direct = largestDistance(a.clip,b.clip)

    // One side at a time.
    var sourceOnly = project(try scene(input,local:sourceLocal))
    var second = try RetargetRig(Clip.gltf(GLTF(scene(expected))))
    second.version = 2
    try sourceOnly.setTarget(second.encoded(),filename:"Target.json")
    #expect(try sourceOnly.retarget?.decode().sourceRotations?.count == input.names.count-1)
    var targetOnly = project(try scene(input))
    try targetOnly.setTarget(scene(expected,local:targetLocal,animated:false),filename:"Target.gltf")
    #expect(try targetOnly.retarget?.decode().sourceRotations == nil)
    let fromSource = try largestDistance(a.clip,Database(project:sourceOnly).clip)
    let fromTarget = try largestDistance(a.clip,Database(project:targetOnly).clip)

    // Plants use the same contacts after conversion.
    shared.preservePlants = true; rotated.preservePlants = true
    let c = try Database(project:shared), d = try Database(project:rotated)
    #expect(c.contacts == d.contacts)
    #expect(d.retarget?.plants?.unreachableFrames == c.retarget?.plants?.unreachableFrames)
    let feet = largestDistance(c.clip,d.clip,joints:c.clip.feet), interior = largestDistance(c.clip,d.clip)
    print("glTF rest rotations against shared axes: both rigs \(direct) m, source only \(fromSource) m, target only \(fromTarget) m, planted feet \(feet) m, every joint with plants \(interior) m")
    #expect(direct < 1e-5 && fromSource < 1e-5 && fromTarget < 1e-5)
    #expect(feet < 2e-5)
    // Fully extended planted legs magnify rounding at the knee, as in the reference frame tests.
    #expect(interior < 1e-3)
}

@Test func gltfSmallRestRotationsSurviveTransferAndReopening() throws {
    let (input,_) = try referenceStride(spine:8,legs:1,arms:1,fingers:false,framesPerStep:5)
    let (target,_) = try referenceStride(spine:5,legs:1.2,arms:0.8,fingers:false,framesPerStep:5)
    let turn = Q(angle:.pi/1800,axis:V3(0,0,1)) // 0.1 degree at each joint
    let sourceLocal: [Q?] = input.names.indices.map { $0 == 0 ? nil : turn }
    let targetLocal: [Q?] = target.names.indices.map { $0 == 0 ? nil : turn.inverse }
    var plain = project(try scene(input))
    try plain.setTarget(scene(target,animated:false),filename:"Target.glb")
    var corrected = project(try scene(input,local:sourceLocal))
    try corrected.setTarget(scene(target,local:targetLocal,animated:false),filename:"Target.glb")
    let reopened = try Project.read(corrected.encoded())
    let rig = try #require(try reopened.retarget?.decode())
    #expect(rig.sourceRotations?.count == input.names.count-1)
    #expect(rig.joints.compactMap(\.rotation).count == target.names.count-1)
    let error = try largestDistance(Database(project:plain).clip,Database(project:reopened).clip)
    print("0.1 degree glTF rest rotations, peak world joint error in metres: \(error)")
    #expect(error < 1e-5)

    // Negating the quaternion describes the same axes. A small, real difference
    // between two captures must fail before committing to a single source rig.
    let negated: [Q?] = input.names.indices.map { $0 == 0 ? nil : Q(vector:-turn.vector) }
    var collection = project(try scene(input,local:sourceLocal))
    collection.additionalClips = [ClipInput(name:"sign.glb",bytes:try scene(input,local:negated))]
    #expect(try Clip.restRotations(collection).count == input.names.count-1)
    collection.additionalClips = [ClipInput(name:"different.glb",bytes:try scene(input))]
    #expect(throws:StudioError.self) { try Clip.restRotations(collection) }
}

@Test func gltfMirrorUsesTheReflectedShoulderFrameWithinSymmetryTolerance() throws {
    let (input,_) = try referenceStride(spine:3,legs:1,arms:1,fingers:false,framesPerStep:5)
    let target = try scene(input,animated:false)
    var local = [Q?](repeating:nil,count:input.names.count)
    let shoulder = try #require(input.names.firstIndex(of:"LeftShoulder"))
    local[shoulder] = Q(angle:.pi/1800,axis:V3(0,0,1))
    var plain = project(try scene(input),mirror:true)
    var rotated = project(try scene(input,local:local),mirror:true)
    try plain.setTarget(target,filename:"Target.glb")
    try rotated.setTarget(target,filename:"Target.glb")
    let error = try largestDistance(Database(project:plain).clip,Database(project:rotated).clip)
    print("Mirrored 0.1 degree shoulder roll, peak world joint error in metres: \(error)")
    #expect(error < 1e-5)
}

@Test func gltfRestRotationLimitsAreReported() throws {
    let (input,_) = try referenceStride(spine:5,legs:1,arms:1,fingers:false)
    let (expected,_) = try referenceStride(spine:3,legs:1.2,arms:0.8,fingers:false)
    let turned = Q(angle:.pi/2,axis:V3(1,0,0))
    func message(_ body: () throws -> Void) -> String {
        do { try body() } catch { return error.localizedDescription }
        return ""
    }
    var plain = try RetargetRig(Clip.gltf(GLTF(scene(expected))))
    let first = try plain.encoded()
    plain.version = 2
    let second = try plain.encoded()

    // A rotated target root is rejected when the skeleton is read.
    var p = project(try scene(input))
    let rootedTarget = try scene(expected,local:scrambled(expected.names.count,seed:3),animated:false,root:turned)
    #expect(message { try p.setTarget(rootedTarget,filename:"Target.glb") }.contains("target glTF root joint Root"))
    #expect(p.retarget == nil)

    // A rotated source root stops the automatic fill. Version 1 and stated rotations pass through.
    var rooted = project(try scene(input,local:scrambled(input.names.count,seed:4),root:turned))
    #expect(message { try rooted.setTarget(second,filename:"Target.json") }.contains("source glTF root joint Root"))
    try rooted.setTarget(first,filename:"Target.json")
    #expect(rooted.retarget?.bytes == first)
    plain.sourceRotations = [:]
    let stated = try plain.encoded()
    try rooted.setTarget(stated,filename:"Target.json")
    #expect(rooted.retarget?.bytes == stated)

    // BVH and the built-in sample have no rest rotations to add.
    let long = try Data(contentsOf:URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/LongLegs.json"))
    var legs = try JSONDecoder().decode(RetargetRig.self,from:long)
    legs.version = 2
    let upgraded = try legs.encoded()
    var sample = Project()
    try sample.setTarget(upgraded,filename:"LongLegs.json")
    #expect(sample.retarget?.bytes == upgraded)
    #expect(try Clip.restRotations(sample).isEmpty && Clip.restRotations(project(scene(input))).isEmpty)

    // Clips of one project must share a rest pose.
    var mixed = project(try scene(input,local:scrambled(input.names.count,seed:5)))
    mixed.additionalClips = [ClipInput(name:"other.glb",bytes:try scene(input,local:scrambled(input.names.count,seed:6)))]
    #expect(message { try mixed.setTarget(second,filename:"Target.json") }.contains("other.glb rests in a different pose"))
    mixed.additionalClips = [ClipInput(name:"other.glb",bytes:try #require(mixed.input))]
    try mixed.setTarget(second,filename:"Target.json")
    #expect(try Database(project:mixed).clip.segments.count == 2)

    // Mirroring needs mirror-symmetric rest frames.
    let pairs = MirrorPair.discover(input.names)
    #expect(pairs.count == 6)
    var world = [Q](repeating:identityQ,count:input.names.count)
    let seeds = scrambled(input.names.count,seed:32)
    for pair in pairs {
        world[pair.left] = seeds[pair.left]!
        world[pair.right] = Q(vector:world[pair.left].vector*SIMD4<Float>(1,-1,-1,1))
    }
    func local(_ world: [Q]) -> [Q?] {
        world.indices.map { $0 == 0 ? nil : world[input.parents[$0]].inverse*world[$0] }
    }
    var reference = project(try scene(input),mirror:true)
    try reference.setTarget(first,filename:"Target.json")
    var symmetric = project(try scene(input,local:local(world)),mirror:true)
    try symmetric.setTarget(second,filename:"Target.json")
    let mirrored = try largestDistance(Database(project:reference).clip,Database(project:symmetric).clip)
    print("glTF rest rotations with mirroring: \(mirrored) m")
    #expect(mirrored < 1e-5)
    world[pairs[0].right] = seeds[pairs[0].right]!
    var skewed = project(try scene(input,local:local(world)),mirror:true)
    try skewed.setTarget(second,filename:"Target.json")
    #expect(message { _ = try Database(project:skewed) }.contains("Mirroring needs mirror-symmetric source joint frames"))
    skewed["mirror"] = 0
    _ = try Database(project:skewed)
}

@Test func gltfSkeletonsBecomeRigsOnTheCommandLine() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gltf-rig-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    let (input,_) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    let (expected,_) = try referenceStride(spine:3,legs:1.2,arms:0.8,fingers:false)
    let targetLocal = scrambled(expected.names.count,seed:12)
    let walk = dir.appendingPathComponent("walk.glb"), target = dir.appendingPathComponent("Target.glb")
    try scene(input,local:scrambled(input.names.count,seed:11)).write(to:walk)
    try scene(expected,local:targetLocal,animated:false).write(to:target)
    let source = dir.appendingPathComponent("Walk.nmotionproject"), json = dir.appendingPathComponent("Target.json")
    #expect(try Engine.run(["import",walk.path,"--out",source.path]) == "Imported 192 frames at 60 Hz.")
    #expect(try Engine.run(["rig",target.path,"--out",json.path])
            == "Wrote a version 2 rig with \(expected.names.count) joints and \(expected.names.count-1) rest rotations.")
    let rig = try JSONDecoder().decode(RetargetRig.self,from:Data(contentsOf:json))
    #expect(rig.version == 2 && rig.sourceRotations == nil && rig.chains["leftLeg"] == ["LeftHip","LeftKnee","LeftFoot"])
    // The skeleton and the rig written from it give the same project bytes apart from the file name.
    let direct = dir.appendingPathComponent("Direct.nmotionproject"), staged = dir.appendingPathComponent("Staged.nmotionproject")
    let report = try Engine.run(["retarget",source.path,target.path,"--out",direct.path,"--no-plants"])
    #expect(report.contains("\"legScale\""))
    _ = try Engine.run(["retarget",source.path,json.path,"--out",staged.path,"--no-plants"])
    let a = try Project.read(Data(contentsOf:direct)), b = try Project.read(Data(contentsOf:staged))
    #expect(a.targetName == "Target.rig.json" && b.targetName == "Target.json")
    #expect(a.retarget?.bytes == b.retarget?.bytes)
    #expect(try a.retarget?.decode().sourceRotations?.count == input.names.count-1)
    #expect(throws:StudioError.self) { try Engine.run(["rig",walk.path,"--out",walk.path]) }
    // A scene without a skin or animation names no rig.
    let bare = dir.appendingPathComponent("bare.gltf")
    try Data(#"{"asset":{"version":"2.0"},"nodes":[{"name":"A"}],"buffers":[],"bufferViews":[],"accessors":[]}"#.utf8).write(to:bare)
    #expect(throws:StudioError.self) { try Engine.run(["rig",bare.path,"--out",json.path+".none"]) }
}
