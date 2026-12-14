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
