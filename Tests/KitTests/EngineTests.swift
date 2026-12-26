import Foundation
import Testing
import simd
@testable import StudioKit

@Test func demoFeatureMatching() throws {
    let db = try Database(Clip.demo(),threshold: 0.055)
    #expect(db.features.count == 360)
    #expect(db.features.allSatisfy { $0.count == 27 && $0.allSatisfy(\.isFinite) })
    #expect(db.nearest(db.standardized[96],emphasis: 1) == 96)
    #expect(db.contacts.count == 2)
    #expect(db.contacts.allSatisfy { $0.contains(0) && $0.contains(1) })
    #expect(db.pack(model: nil).starts(with: "NMOT".utf8))
}

@Test func switchbackUsesTheSameRotationsInDebugAndRelease() throws {
    // Float32 reference samples from the original 360-frame Release fixture.
    // A one-bit change here can change the trained stepper after many steps.
    let poses = try Clip.demo().poses
    #expect(poses[215].q[1].imag.y.bitPattern == 0xbcd55e34)
    #expect(poses[117].q[5].imag.x.bitPattern == 0xbe72b1a7)
    #expect(poses[47].q[6].imag.x.bitPattern == 0x3e9d08e1)
    #expect(poses[17].q[7].imag.x.bitPattern == 0x3e222a0a)
    #expect(poses[44].q[9].imag.x.bitPattern == 0xbe718bd7)
    #expect(poses[18].q[10].imag.x.bitPattern == 0x3e70bc39)
    #expect(poses[75].q[11].imag.x.bitPattern == 0xbea24c1c)
}

@Test func matchedOverlayFollowsTheDisplayedRowAcrossSearchBoundaries() throws {
    var project = Project()
    project.marks = [Annotation(first: 20, last: 59, tag: "walk", left: nil, right: nil)]
    project.matchTag = "walk"
    // Tied searches always choose row 0. Ticks 3 and 13 therefore show the
    // same raw row 3, even though the playhead and the blended pose differ.
    project["interval"] = 10
    for weight in Engine.weighting { project[weight.key] = 0 }
    let cache = MotionCache()
    func stage(_ tick: Int, mode: Int) throws -> StageFrame {
        try Engine.stage(project, page: 2, mode: mode, time: (Double(tick) + 0.5) / 40, session: cache)
    }
    func overlay(_ mesh: Mesh) -> [V3] {
        mesh.vertices.compactMap { $0.color == V3(0.38, 0.21, 0.075) ? $0.position : nil }
    }
    let first = try stage(3, mode: 0)
    let reference = try overlay(#require(first.panes.first))
    try #require(!reference.isEmpty)
    #expect(first.current == 3 && first.sourceFrame == 23)
    let comparison = try stage(13, mode: 2)
    #expect(comparison.current == 3 && comparison.sourceFrame == 23)
    #expect(comparison.panes.count == 2)
    for pane in comparison.panes {
        let points = overlay(pane)
        try #require(points.count == reference.count)
        let worst = zip(points, reference).map { simd_distance($0, $1) }.max()
        #expect(worst == 0)
    }
    let advanced = try stage(14, mode: 1)
    #expect(advanced.current == 4 && advanced.sourceFrame == 24)
    let next = try overlay(#require(advanced.panes.first))
    #expect(!next.elementsEqual(reference))
}

@Test func cachedJointMarkersKeepTheOriginalTriangleOrderAndNormals() {
    let center = V3(0.13, 0.4, -0.27), color = V3(0.38, 0.21, 0.075)
    for radius: Float in [0.015, 0.088] {
        var actual = Mesh(), expected = Mesh()
        actual.sphere(center, radius: radius, color: color)
        func point(_ i: Int, _ j: Int) -> V3 {
            let x = Float(i) * .pi / 6, y = Float(j) * .pi / 8 - .pi / 2
            return center + V3(cos(y)*cos(x), sin(y), cos(y)*sin(x)) * radius
        }
        for j in 0..<8 {
            for i in 0..<12 {
                let a = point(i,j), b = point(i+1,j), c = point(i+1,j+1), d = point(i,j+1)
                if j > 0 { expected.triangle(a,b,c,color) }
                if j < 7 { expected.triangle(a,c,d,color) }
            }
        }
        #expect(actual.vertices.count == 504)
        let matches = actual.vertices.elementsEqual(expected.vertices) { a, b in
            a.position == b.position && a.normal == b.normal && a.color == b.color
        }
        #expect(matches)
    }
}

@Test func trainingAndRendering() throws {
    let db = try Database(Clip.demo(),threshold: 0.055)
    let model = try MotionModel(db)
    #expect(model.stepper.widths == [59,96,59])
    #expect(model.projector.widths == [27,96,59])
    #expect(db.pack(model: model).count < db.pack(model: nil).count)
    let pose = model.predict(db.standardized[6], steps: 3)
    #expect(pose.vector.allSatisfy { $0.isFinite })
    #expect(pose.q.allSatisfy { abs(simd_length($0.vector)-1) < 0.0001 })
    let single = try Engine.preview(Project(),mode: 0,time: 0.23)
    let both = try Engine.preview(Project(),mode: 2,time: 0.23)
    #expect(both.mesh.vertices.count > single.mesh.vertices.count)
}

@Test func bvhResamplingAndForwardKinematics() throws {
    let raw = """
    HIERARCHY
    ROOT Hips { OFFSET 0 100 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
    JOINT LeftFoot { OFFSET -10 -100 0 CHANNELS 3 Zrotation Xrotation Yrotation End Site { OFFSET 0 0 10 } }
    JOINT RightFoot { OFFSET 10 -100 0 CHANNELS 3 Zrotation Xrotation Yrotation End Site { OFFSET 0 0 10 } }
    }
    MOTION
    Frames: 2
    Frame Time: 0.03333333
    0 0 0 0 0 0 0 0 0 0 0 0
    0 0 100 0 0 0 0 0 0 0 0 0
    """
    var p = Project()
    p.inputName = "walk.bvh"; p.input = Data(raw.utf8)
    let clip = try Clip.load(p)
    #expect(clip.poses.count == 3)
    #expect(abs(clip.poses[1].world(clip.parents).t[1].z - 0.5) < 1e-5)
    p.input = Data(raw.dropLast(5).utf8)
    #expect(throws: (any Error).self) { try Clip.load(p) }
}

@Test func bvhFinalPoseKeepsTravelAndTurnWhenTheLastTickRoundsDown() throws {
    // A 25 Hz take ending at 1.04 s. Tick 62 lands one sixth of a source
    // frame early. The last 90-degree turn used to stop at 75 degrees.
    let header = """
    HIERARCHY
    ROOT Hips { OFFSET 0 100 0 CHANNELS 2 Zposition Yrotation
    JOINT LeftFoot { OFFSET -10 -100 0 CHANNELS 0 }
    JOINT RightFoot { OFFSET 10 -100 0 CHANNELS 0 }
    }
    MOTION
    Frames: 27
    Frame Time: 0.04
    """
    let rows = (0...26).map { "\($0 * 4) \($0 == 26 ? 90 : 0)" }
    let data = Data(([header] + rows).joined(separator: "\n").utf8)
    var project = Project()
    project.inputName = "Turn.bvh"
    project.input = data
    let source = try Clip.load(project)
    let capture = try Clip.captureBVH(data, scale: 0.01, frameCount: 27, frameRate: 25)
    for clip in [source, capture] {
        try #require(clip.poses.count == 63)
        #expect(abs(clip.poses[61].t[0].z - 61.0 / 60) < 1e-5)
        #expect(abs(clip.poses[62].t[0].z - 1.04) < 1e-5)
        let forward = clip.poses[62].q[0].act(V3(0,0,1))
        #expect(simd_distance(forward, V3(1,0,0)) < 1e-5)
    }
}

@Test(arguments: [Float(1.04), Float(1.06)])
func gltfFinalPoseKeepsStepKeysAndFootClockAtTakeCuts(end: Float) throws {
    // Both rounding directions. Only the terminal key lifts the left foot.
    var blob = Data()
    blob.floats([0,end, 0,1,0, 0,1,end, -0.1,-1,0, -0.1,-0.8,0, 0,0,0,1, 0,1,0,0])
    let gltf = """
    {"asset":{"version":"2.0"},"nodes":[{"name":"Hips","children":[1,2]},{"name":"LeftFoot"},
    {"name":"RightFoot","translation":[0.1,-1,0]}],"skins":[{"joints":[0,1,2]}],
    "buffers":[{"uri":"data:application/octet-stream;base64,\(blob.base64EncodedString())","byteLength":88}],
    "bufferViews":[{"buffer":0,"byteLength":88}],
    "accessors":[{"type":"SCALAR","bufferView":0,"componentType":5126,"count":2},
    {"type":"VEC3","componentType":5126,"count":2,"bufferView":0,"byteOffset":8},
    {"type":"VEC3","componentType":5126,"count":2,"bufferView":0,"byteOffset":32},
    {"type":"VEC4","componentType":5126,"count":2,"bufferView":0,"byteOffset":56}],
    "animations":[{"samplers":[{"input":0,"output":1},{"input":0,"output":2,"interpolation":"STEP"},
    {"input":0,"output":3,"interpolation":"STEP"}],"channels":[
    {"sampler":0,"target":{"node":0,"path":"translation"}},
    {"sampler":1,"target":{"node":1,"path":"translation"}},
    {"sampler":2,"target":{"node":1,"path":"rotation"}}]}]}
    """
    let takes = ["A.gltf","B.gltf"].map { ClipInput(name: $0, bytes: Data(gltf.utf8)) }
    let project = try Project().editingClips(.replace(takes))
    let db = try Database(project: project)
    let count = Int((end * 60).rounded()) + 1
    try #require(db.clip.segments == [count, count * 2])
    let left = db.clip.feet[0], clock = db.footClock
    for start in [0,count] {
        let last = start + count - 1
        let previous = db.clip.poses[last - 1], final = db.clip.poses[last]
        #expect(abs(previous.t[0].z - Float(count - 2) / 60) < 1e-5)
        #expect(previous.t[left].y == -1 && final.t[left].y == -0.8)
        #expect(final.t[0].z == end)
        #expect(abs(final.q[left].imag.y) > 0.999)
        #expect(clock.contact(0, at: start) != nil)
        #expect(clock.contact(0, at: last) == nil)
        #expect(clock.contact(1, at: last) != nil)
    }
}

@Test func gltfAnimationImport() throws {
    var blob = Data()
    blob.floats([0,1,0,1,0,0,1,2])
    let gltf = """
    {"asset":{"version":"2.0"},"nodes":[{"children":[1,2]},{"name":"LeftFoot"},{"name":"RightFoot"}],
    "skins":[{"joints":[0,1,2]}],"buffers":[{"uri":"data:application/octet-stream;base64,\(blob.base64EncodedString())","byteLength":32}],
    "bufferViews":[{"buffer":0,"byteLength":32}],
    "accessors":[{"type":"SCALAR","bufferView":0,"componentType":5126,"count":2},
    {"type":"VEC3","componentType":5126,"count":2,"bufferView":0,"byteOffset":8}],
    "animations":[{"samplers":[{"input":0,"output":1}],"channels":[{"sampler":0,"target":{"node":0,"path":"translation"}}]}]}
    """
    let clip = try Clip.gltf(GLTF(Data(gltf.utf8)))
    #expect(clip.poses.count == 61)
    #expect(clip.poses[30].t[0].z == 1)
}

@Test func annotationAndClipDuration() throws {
    var p = Project()
    p.marks = [Annotation(first:10,last:24,tag:"Pivot",left:true,right:false)]
    let loaded = try Project.read(p.encoded())
    let result = try Engine.preview(loaded,mode:0,time:0.25)
    #expect(result.duration == 6)
    #expect(result.curves[0][10...24].allSatisfy { $0 == 1 })
    #expect(result.curves[1][10...24].allSatisfy { $0 == 0 })
    p.marks = [Annotation(first:10,last:3,tag:"Bad range",left:nil,right:nil)]
    #expect(throws: StudioError.self) { try Project.read(p.encoded()) }
}

@Test func boundedSearchMatchesFullSearch() throws {
    let db = try Database(Clip.demo(),threshold:0.05)
    for f in [0,42,119,220,355] {
        let q = db.query(frame:f,project:Project())
        var best = Float.infinity, id = 0
        for (i,x) in db.standardized.enumerated() {
            var cost: Float = 0
            for j in 0..<27 { cost += (x[j]-q[j])*(x[j]-q[j])*(j<15 ? 1:0.9) }
            if cost < best { best = cost; id = i }
        }
        #expect(db.nearest(q,emphasis:0.9) == id)
    }
}

@Test func networkAndPoseInterchange() throws {
    let db = try Database(Clip.demo(),threshold:0.055)
    let mlp = try MotionModel(db)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let poses = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try db.exportNetworks(mlp,directory:directory)
    try db.cloth(poses)
    for name in ["projector","stepper","decompressor"] {
        for ext in ["json","onnx","mlmodel"] {
            let data = try Data(contentsOf:directory.appendingPathComponent(name+"."+ext))
            #expect(!data.isEmpty)
        }
    }
    let rotations = try Data(contentsOf:poses.appendingPathComponent("pose.0.rotations.f32"))
    #expect(rotations.count == 360*19*4*4)
    #expect(throws: (any Error).self) { try db.cloth(poses) }
    try FileManager.default.removeItem(at:directory)
    try FileManager.default.removeItem(at:poses)
}

@Test func clipsKeepTheirOwnDerivatives() throws {
    let input = """
    HIERARCHY
    ROOT rig:Hips { OFFSET 0 100 0 CHANNELS 3 Xposition Yposition Zposition
    JOINT rig:LeftFoot { OFFSET -10 -100 0 CHANNELS 0 }
    JOINT rig:RightFoot { OFFSET 10 -100 0 CHANNELS 0 }
    }
    MOTION
    Frames: 2
    Frame Time: 0.016666667
    0 0 0
    0 0 100
    """
    var p = Project()
    p.inputName = "walk.bvh"; p.input = Data(input.utf8)
    p.additionalClips = [ClipInput(name:"turn.bvh",bytes:Data(input.utf8))]
    let clip = try Clip.load(Project.read(p.encoded()))
    #expect(clip.segments == [2,4])
    let db = Database(clip,threshold:0.05)
    #expect(abs(db.features[1][14]-60) < 0.001)
    #expect(db.features[1][16] == 0)
    #expect(db.pack(model:nil)[4] == 2)
    p.additionalClips = [ClipInput(name:"bad.bvh",bytes:Data(input.replacingOccurrences(of:"rig:Hips",with:"Pelvis").utf8))]
    #expect(throws: StudioError.self) { try Clip.load(p) }
}

@Test func workspaceStagesAndExports() throws {
    var p = Project()
    p["trimStart"] = 10; p["trimEnd"] = 109
    p["leftFoot"] = 8; p["rightFoot"] = 12
    let source = try Engine.stage(p,page:0,mode:0,time:0)
    #expect(source.count == 100)
    #expect(source.feet == [8,12])
    let timeline = try Engine.stage(p,page:1,mode:0,time:0.5)
    #expect(timeline.current == 50)
    #expect(timeline.curves.count == 2)
    p["facing"] = 3
    let match = try Engine.stage(p,page:2,mode:2,time:0.4)
    #expect(match.panes.count == 2)
    #expect(match.panes.allSatisfy { !$0.vertices.isEmpty })
    let result = try Engine.train(p) {_,_,_ in try Task.checkCancellation() }
    #expect(result["comparisonFrames"] == 100)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Engine.exportChoice(p,name:"Database",to:dir)
    let data = try Data(contentsOf:dir)
    #expect(data.starts(with:"NMOT".utf8))
    try FileManager.default.removeItem(at:dir)
}

@Test func sagittalMirroringIsInvolutive() throws {
    let source = try Clip.demo()
    let pairs = MirrorPair.discover(source.names)
    #expect(pairs.count == 7)
    let mirrored = try source.mirrored(pairs)
    #expect(mirrored.poses[40].t[0].x == -source.poses[40].t[0].x)
    #expect(mirrored.poses[12].t[5].x == -source.poses[12].t[9].x)
    let restored = try mirrored.mirrored(pairs)
    #expect(restored.poses[56].vector == source.poses[56].vector)
    #expect(throws: StudioError.self) { try source.mirrored([MirrorPair(7,11)]) }
    #expect(throws: StudioError.self) { try source.mirrored([MirrorPair(1,2),MirrorPair(2,3)]) }
    var p = Project()
    p["mirror"] = 1; p.mirrorPairs = pairs
    #expect(try Clip.load(Project.read(p.encoded())).poses[88].vector == mirrored.poses[88].vector)
}

@Test func trainingRecordsSurviveReopenAndRestore() throws {
    var p = Project()
    let key = Engine.controls[0].key
    let initial = p[key]
    var record = try TrainingRecord(project:p)
    record.state = .cancelled
    record.fraction = 0.3
    record.samples = [Measurement(name:"Measured",step:1,value:0.125)]
    p.record(record)
    p[key] = Engine.controls[0].range.lowerBound
    let loaded = try Project.read(p.encoded())
    #expect(loaded.history == [record])
    let restored = try loaded.restoring(record)
    #expect(restored[key] == initial)
    #expect(restored.history == loaded.history)
    let metrics = try record.metricsJSONL()
    #expect(try JSONDecoder().decode(StudioKit.Measurement.self,from:metrics).value == 0.125)
    for _ in 0..<15 { p.record(try TrainingRecord(project:p)) }
    #expect(p.history.count == 12)
    #expect(p.history[0].number == 16)
    let gate = TrainingGate()
    gate.append(record.samples[0])
    #expect(gate.samples == record.samples)
    gate.pause(true); gate.cancel()
    #expect(throws: CancellationError.self) { try gate.check() }
}

@Test func bipedReferencePreservesTravelAndContactSides() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    let out = dir.appendingPathComponent("walk.nbref"), project = Project()
    let input = dir.appendingPathComponent("input.nmotionproject")
    let saved = try JSONEncoder().encode(project)
    try saved.write(to:input)
    #expect(throws:StudioError.self) { try Engine.run(["biped",input.path,"--out",input.path]) }
    #expect(try Data(contentsOf:input) == saved)
    try Engine.exportChoice(project,name:"Biped",to:out)
    let bytes = try Data(contentsOf:out)
    let ref = try JSONDecoder().decode(BipedReference.self,from:bytes)
    let db = try Database(project:project)
    #expect(ref.schema == "neural-motion.reference/1" && ref.fps == 60)
    #expect(ref.clipEndExclusive == [360])
    #expect(ref.chains["leftLeg"] == [5,6,7] && ref.chains["rightLeg"] == [9,10,11])
    #expect(ref.rest.count == 19*7 && ref.poses.count == 360)
    for i in db.clip.poses.indices {
        #expect(ref.poses[i] == db.clip.poses[i].vector)
        #expect(ref.contacts[i] == Int(db.contacts[0][i]) + 2*Int(db.contacts[1][i]))
    }
    #expect(ref.poses[359][2] > ref.poses[0][2] + 1)
    try db.biped(project,to:out)
    #expect(try Data(contentsOf:out) == bytes)
}
