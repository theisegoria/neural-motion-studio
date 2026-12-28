import Foundation
import simd
import Testing
@testable import StudioKit

/// A glTF written by hand, so the reader is not tested against this package's own writer.
private struct SceneFile {
    static let names = ["Hips","LeftThigh","LeftShin","LeftFoot","RightThigh","RightShin","RightFoot"]
    static let parents = [-1,0,1,2,0,4,5]
    static let offsets: [[Double]] = [[0,0.9,0],[0.1,0,0],[0,-0.45,0],[0,-0.42,0],[-0.1,0,0],[0,-0.45,0],[0,-0.42,0]]
    var binary = Data(), views = [[String:Any]](), accessors = [[String:Any]](), animations = [[String:Any]]()

    mutating func add(_ values: [Float],_ type: String,_ width: Int) -> Int {
        views.append(["buffer":0,"byteOffset":binary.count,"byteLength":values.count*4])
        accessors.append(["bufferView":views.count-1,"componentType":5126,"count":values.count/width,"type":type])
        for v in values { withUnsafeBytes(of:v.bitPattern.littleEndian) { binary.append(contentsOf:$0) } }
        return accessors.count-1
    }

    /// Turns `joints` about X by a different amount on each frame and moves the root forward.
    mutating func animate(_ name: String?, frames: Int, joints: [Int], travel: Bool = true) {
        let times = add((0..<frames).map { Float($0)/60 },"SCALAR",1)
        var samplers = [[String:Any]](), channels = [[String:Any]]()
        func curve(_ node: Int,_ path: String,_ output: Int) {
            samplers.append(["input":times,"output":output])
            channels.append(["sampler":samplers.count-1,"target":["node":node,"path":path]])
        }
        if travel { curve(0,"translation",add((0..<frames).flatMap { [0,0.9,Float($0)*0.01] },"VEC3",3)) }
        for j in joints {
            curve(j,"rotation",add((0..<frames).flatMap { f -> [Float] in
                let a = Float(f)*0.01*Float(j)
                return [sin(a/2),0,0,cos(a/2)]
            },"VEC4",4))
        }
        var animation: [String:Any] = ["samplers":samplers,"channels":channels]
        if let name { animation["name"] = name }
        animations.append(animation)
    }

    /// `skinned` lists the joints the skin names. The rest are known only from animations.
    func data(skinned: [Int] = [0,1,2,3,4,5,6], camera: Bool = false) throws -> Data {
        var nodes: [[String:Any]] = Self.names.indices.map { j in
            var node: [String:Any] = ["name":Self.names[j],"translation":Self.offsets[j]]
            let children = Self.parents.indices.filter { Self.parents[$0] == j }
            if !children.isEmpty { node["children"] = children }
            return node
        }
        if camera { nodes.append(["name":"Camera"]) }
        let json: [String:Any] = ["asset":["version":"2.0"],"nodes":nodes,"skins":[["joints":skinned]],
            "buffers":[["byteLength":binary.count,"uri":"data:application/octet-stream;base64,"+binary.base64EncodedString()]],
            "bufferViews":views,"accessors":accessors,"animations":animations]
        return try JSONSerialization.data(withJSONObject:json,options:.sortedKeys)
    }
}

private func three() throws -> Data {
    var file = SceneFile()
    file.animate("Walk",frames:40,joints:[0,1,2,3,4,5,6])
    file.animate("Turn left",frames:25,joints:[0,1])
    file.animate("Crouch",frames:61,joints:[2,5],travel:false)
    return try file.data()
}

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("takes-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
    return url
}

@Test func everyAnimationBecomesANamedTake() throws {
    let file = try ClipFile(name:"Moves.gltf",bytes:three())
    #expect(file.takes.map(\.name) == ["Walk","Turn left","Crouch"])
    #expect(file.notes.isEmpty)
    let project = try Project().editingClips(.replace(file.takes))
    let clip = try Clip.load(project)
    #expect(clip.spans.map(\.count) == [40,25,61])
    #expect(clip.spans.map(\.name) == ["Walk","Turn left","Crouch"])
    #expect(Set(clip.names) == Set(SceneFile.names))
    func joint(_ name: String) throws -> Int { try #require(clip.names.firstIndex(of:name)) }
    // Joints that an animation leaves alone hold the rest pose.
    let turn = clip.poses[50], crouch = clip.poses[70]
    #expect(try turn.q[joint("RightShin")] == identityQ)
    #expect(try turn.t[joint("LeftThigh")] == V3(0.1,0,0))
    #expect(crouch.t[0] == V3(0,0.9,0))
    #expect(abs(clip.poses[40+24].t[0].z-0.24) < 1e-6)
    #expect(try abs(simd_dot(clip.poses[65+30].q[joint("RightShin")].vector,Q(angle:1.5,axis:V3(1,0,0)).vector)) > 1-1e-6)
}

@Test func takesOfOneFileAreSavedOnceAndSurviveEdits() throws {
    let bytes = try three()
    let project = try Project().editingClips(.replace(ClipFile(name:"Moves.gltf",bytes:bytes).takes))
    let saved = try project.encoded()
    #expect(saved.count < bytes.count*2)
    let opened = try Project.read(saved)
    #expect(opened == project)
    #expect(try opened.encoded() == saved)
    // Any order, with another file between two takes of the same one.
    let id = project.clipInputs[2].id
    var edited = try opened.editingClips(.move(id,to:0))
    #expect(try Clip.load(edited).spans.map(\.count) == [61,40,25])
    var single = SceneFile()
    single.animate("ArmatureAction",frames:30,joints:[0,1,2,3,4,5,6])
    edited = try edited.editingClips(.append(ClipFile(name:"Jog.gltf",bytes:single.data()).takes))
    let last = try #require(edited.clipInputs.last)
    edited = try edited.editingClips(.move(last.id,to:1))
    let again = try Project.read(edited.encoded())
    #expect(again == edited)
    #expect(try Clip.load(again).spans.map(\.name) == ["Crouch","Jog.gltf","Walk","Turn left"])
    #expect(try Clip.load(again.editingClips(.remove(id))).spans.map(\.count) == [30,40,25])
    // A take whose file is gone is an error, not another take's motion.
    var broken = try #require(try JSONSerialization.jsonObject(with:saved) as? [String:Any])
    broken["input"] = nil
    #expect(throws:(any Error).self) { try Project.read(JSONSerialization.data(withJSONObject:broken)) }
}

@Test func jointsComeFromTheSkinAndEveryAnimation() throws {
    // The skin names one leg. The first animation adds nothing, the second the other foot.
    var file = SceneFile()
    file.animate("A",frames:20,joints:[1])
    file.animate("B",frames:20,joints:[6])
    let takes = try ClipFile(name:"Split.gltf",bytes:file.data(skinned:[0,1,2,3])).takes
    let clip = try Clip.load(Project().editingClips(.replace(takes)))
    #expect(clip.names.count == 7 && clip.segments == [20,40])
    // A project saved before takes named their animation keeps the first one's layout.
    var old = Project()
    old.input = takes[0].bytes
    old.inputName = "Split.gltf"
    old.values["leftFoot"] = 3; old.values["rightFoot"] = 2
    #expect(try Clip.load(old).names == ["Hips","LeftThigh","LeftShin","LeftFoot"])
}

@Test func animationsThatMoveNoJointAreSkippedAndNamed() throws {
    var file = SceneFile()
    file.animate("Walk",frames:40,joints:[0,1,2])
    file.animate("Pose",frames:1,joints:[0,1,2])
    file.animate(nil,frames:12,joints:[1])
    file.animate("Walk",frames:20,joints:[4])
    let result = try ClipFile(name:"Moves.glb",bytes:file.data())
    #expect(result.takes.map(\.name) == ["Walk","Moves 3","Walk 2"])
    #expect(result.takes.map(\.animation) == [0,2,3])
    #expect(result.notes.count == 1 && result.notes[0].contains("Pose"))
}

@Test func anAnimatedCameraDoesNotBlockTheFirstTake() throws {
    var file = SceneFile()
    file.animate("Walk",frames:40,joints:[0,1,2,3,4,5,6])
    file.animate("Camera",frames:40,joints:[7],travel:false)
    let result = try ClipFile(name:"Shot.gltf",bytes:file.data(camera:true))
    #expect(result.takes.map(\.name) == ["Shot.gltf"])
    #expect(result.takes[0].animation == nil && result.notes.count == 1)
    #expect(try Clip.load(Project().editingClips(.replace(result.takes))).poses.count == 40)
}

@Test func oneUnusableAnimationDoesNotStopTheOthers() throws {
    var file = SceneFile()
    file.animate("Walk",frames:40,joints:[0,1,2,3,4,5,6])
    file.animate("Squash",frames:40,joints:[1])
    file.animate("Camera",frames:40,joints:[7],travel:false)
    file.animate("Run",frames:25,joints:[0,1,2])
    // Squash also animates scale, which has to be baked first.
    let times = file.add([0,0.5],"SCALAR",1), scale = file.add([1,1,1,1.2,1.2,1.2],"VEC3",3)
    var squash = file.animations[1]
    var samplers = try #require(squash["samplers"] as? [[String:Any]]), channels = try #require(squash["channels"] as? [[String:Any]])
    samplers.append(["input":times,"output":scale])
    channels.append(["sampler":samplers.count-1,"target":["node":1,"path":"scale"]])
    squash["samplers"] = samplers; squash["channels"] = channels
    file.animations[1] = squash
    let bytes = try file.data(camera:true), result = try ClipFile(name:"Shot.gltf",bytes:bytes)
    #expect(result.takes.map(\.name) == ["Walk","Run"] && result.notes.count == 2)
    let project = try Project().editingClips(.replace(result.takes))
    #expect(try Clip.load(Project.read(project.encoded())).spans.map(\.count) == [40,25])
    // The check reports the animation it cannot read, with its reason, and still reads the others.
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    try bytes.write(to:work.appendingPathComponent("Shot.gltf"))
    let report = try ClipCheck.run(work)
    #expect(report.rows.map(\.take) == ["Walk","Squash","Run"])
    #expect(report.rows.map { $0.error?.contains("scale") == true } == [false,true,false])
    #expect(report.notes == ["Shot.gltf: skipped Camera. It moves nodes outside the rig."])
}

@Test func shortStepPopIsFoundBetweenSparseKeys() throws {
    var file = SceneFile()
    let times = file.add([0,0.5,0.5+1/60,1],"SCALAR",1), curve = file.add([0,0.9,0,0,1.4,0,0,0.9,0,0,0.9,0],"VEC3",3)
    file.animations.append(["name":"Pop","samplers":[["input":times,"output":curve,"interpolation":"STEP"]],
                            "channels":[["sampler":0,"target":["node":0,"path":"translation"]]]])
    let row = try #require(ClipCheck.measured(clip:file.data(),animation:nil))
    let pop = try #require(row.findings.first { $0.check == .rootPop })
    let height = try #require(pop.value)
    #expect(pop.joint == "Hips" && pop.frame == 30 && abs(height-50) < 0.01)
}

@Test func importCommandListsTakesAndHoldsTheClipLimit() throws {
    let work = try folder()
    defer { try? FileManager.default.removeItem(at:work) }
    let source = work.appendingPathComponent("Moves.gltf"), out = work.appendingPathComponent("Moves.nmotionproject")
    try three().write(to:source)
    let report = try Engine.run(["import",source.path,"--out",out.path])
    #expect(report.contains("126 frames"))
    #expect(report.contains("Takes: Walk, Turn left, Crouch."))
    var many = SceneFile()
    for i in 0..<65 { many.animate("Take \(i)",frames:3,joints:[1]) }
    try many.data().write(to:source)
    #expect(throws:StudioError.self) { try Engine.run(["import",source.path,"--out",work.appendingPathComponent("B.nmotionproject").path]) }
    // One animation keeps the file's name and writes no animation field.
    var single = SceneFile()
    single.animate("ArmatureAction",frames:30,joints:[0,1,2,3,4,5,6])
    try single.data().write(to:source)
    let one = work.appendingPathComponent("One.nmotionproject")
    _ = try Engine.run(["import",source.path,"--out",one.path])
    let text = try String(contentsOf:one,encoding:.utf8)
    #expect(text.contains("Moves.gltf") && !text.contains("nimation"))
}
