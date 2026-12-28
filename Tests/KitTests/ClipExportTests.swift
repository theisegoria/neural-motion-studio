import Foundation
import simd
import Testing
@testable import StudioKit

private final class Output {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("clips-out-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
    }
    deinit { try? FileManager.default.removeItem(at:url) }
    func callAsFunction(_ name: String) -> URL { url.appendingPathComponent(name) }
}

private func longLegs() throws -> Data {
    try Data(contentsOf:URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/LongLegs.json"))
}

/// A BVH whose spine has its own position channels, a name with a tab apart from another, and a root offset.
private func moving() -> Data {
    var text = """
    HIERARCHY
    ROOT Hips { OFFSET 0 0 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
    JOINT Spine { OFFSET 0 20 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation JOINT Head { OFFSET 0 30 0 CHANNELS 0 } }
    JOINT LeftThigh { OFFSET 10 0 0 CHANNELS 3 Zrotation Xrotation Yrotation JOINT LeftShin { OFFSET 0 -45 0 CHANNELS 3 Zrotation Xrotation Yrotation JOINT LeftFoot { OFFSET 0 -45 0 CHANNELS 0 } } }
    JOINT RightThigh { OFFSET -10 0 0 CHANNELS 3 Zrotation Xrotation Yrotation JOINT RightShin { OFFSET 0 -45 0 CHANNELS 3 Zrotation Xrotation Yrotation JOINT RightFoot { OFFSET 0 -45 0 CHANNELS 0 } } }
    }
    MOTION
    Frames: 90
    Frame Time: 0.0166666667

    """
    for f in 0..<90 {
        let a = 20*sin(Double(f)*0.1)
        text += "0 90 \(f) 0 0 \(f) \(a/10) \(20+a/5) 0 \(a) 0 0 0 \(a) 0 0 \(-abs(a)) 0 0 \(-a) 0 0 \(-abs(a)) 0\n"
    }
    return Data(text.utf8)
}

/// Largest distance between the written files and the project's own takes, over every frame and joint.
private func distance(_ project: Project, _ format: ClipExport.Format, _ out: Output) throws -> Float {
    let takes = try ClipExport.takes(project), folder = out(format.rawValue)
    let written = try ClipExport.write(project,format:format,to:folder)
    #expect(written.count == takes.count)
    var worst: Float = 0
    for (take,record) in zip(takes,written) {
        let file = try ClipFile(folder.appendingPathComponent(record.file))
        #expect(file.takes.count == 1)
        let read = try Clip.load(Project().editingClips(.replace(file.takes)))
        #expect(read.poses.count == take.clip.poses.count && Set(read.names).count == read.names.count)
        let renamed = Dictionary(uniqueKeysWithValues:record.renamedJoints.map { ($0.from,$0.to) })
        let map = try take.clip.names.map { name in try #require(read.names.firstIndex(of:renamed[name] ?? name)) }
        for (a,b) in zip(take.clip.poses,read.poses) {
            let u = a.world(take.clip.parents), v = b.world(read.parents)
            for (i,j) in map.enumerated() { worst = max(worst,simd_distance(u.t[i],v.t[j])) }
        }
        // Clean feet stay clean in the file.
        let before = ClipCheck.feet(take.clip,take.clip.poses.map { $0.world(take.clip.parents) })
        let after = ClipCheck.feet(read,read.poses.map { $0.world(read.parents) })
        for (x,y) in zip(before,after) {
            #expect(abs((x.slideCmPerSecond ?? 0)-(y.slideCmPerSecond ?? 0)) <= 0.01)
            #expect(x.plantedPercent == y.plantedPercent)
        }
    }
    return worst
}

@Test(arguments: ["sample","cleaned","retargeted","trimmed","mirrored","moving","contract"])
func exportedClipsReadBackAtEveryFrame(kind: String) throws {
    var project = Project()
    switch kind {
    case "cleaned": project.cleanFeet = true
    case "retargeted":
        project.cleanFeet = true
        try project.setTarget(longLegs(),filename:"LongLegs.json")
    case "trimmed":
        project = try project.editingClips(.trim(Clip.load(project).spans[0].id,first:40,last:200))
    case "mirrored": project["mirror"] = 1
    case "moving": project = try project.editingClips(.replace([ClipInput(name:"Moving.bvh",bytes:moving())]))
    case "contract": project = try project.editingClips(.replace(ClipFile(name:"Walk.glb",bytes:ContractClip.glb()).takes))
    default: break
    }
    let out = try Output()
    #expect(try distance(project,.glb,out) < 0.000_01)
    #expect(try distance(project,.bvh,out) < 0.000_05)
    if kind == "trimmed" { #expect(try ClipExport.takes(project).map(\.clip.poses.count) == [161]) }
}

@Test func everyMovingJointGetsACurve() throws {
    let out = try Output()
    let project = try Project().editingClips(.replace([ClipInput(name:"Moving.bvh",bytes:moving())]))
    let written = try ClipExport.write(project,format:.glb,to:out("a"))
    #expect(written[0].movingJoints == ["Spine"] && written[0].file == "Moving.glb")
    let scene = try GLTF(Data(contentsOf:out("a/Moving.glb")))
    let animation = try #require(scene.animation)
    #expect(animation.name == "Moving")
    #expect(animation.channels.filter { $0.target.path == "translation" }.count == 2)
    // glTF requires the range of every animation input.
    let bytes = try Data(contentsOf:out("a/Moving.glb"))
    let length = bytes[12..<16].enumerated().reduce(0) { $0 | Int($1.element) << (8*$1.offset) }
    let json = try #require(try JSONSerialization.jsonObject(with:bytes[20..<(20+length)]) as? [String:Any])
    let accessors = try #require(json["accessors"] as? [[String:Any]])
    let inputs = accessors.filter { $0["type"] as? String == "SCALAR" }
    #expect(inputs.count == 1 && inputs.allSatisfy { ($0["min"] as? [Double]) == [0] && ($0["max"] as? [Double])?.first == Double(Float(89)/60) })
}

@Test func namesOriginsAndRepeatsAreStable() throws {
    #expect(ClipExport.fileNames(["Walk","walk","Walk","a/b:c","..",""," x. "]) == ["Walk","walk 2","Walk 3","a_b_c","Take","Take 2","x"])
    let out = try Output()
    var file = ContractClip.glb()
    // A joint with a space, and one that would collide with its replacement.
    let text = String(decoding:file[20...],as:UTF8.self)
    #expect(text.contains("LeftToe"))
    file.replaceSubrange(file.range(of:Data("\"RightToe\"".utf8))!,with:Data("\"Left To\"".utf8)+Data(" ".utf8))
    file.replaceSubrange(file.range(of:Data("\"LeftToe\"".utf8))!,with:Data("\"Left_To\"".utf8))
    let input = ClipInput(id:UUID(),name:"Walk",bytes:file,animation:0,origin:ClipOrigin(motion:.simulated,commercialUse:.yes))
    let other = ClipInput(id:UUID(),name:"Walk",bytes:file,animation:1)
    let project = try Project().editingClips(.replace([input,other]))
    for format in ClipExport.Format.allCases {
        let a = out("1"+format.rawValue), b = out("2"+format.rawValue)
        let written = try ClipExport.write(project,format:format,to:a)
        _ = try ClipExport.write(project,format:format,to:b)
        #expect(written.map(\.file) == ["Walk."+format.rawValue,"Walk 2."+format.rawValue])
        #expect(written.map(\.commercialUse) == ["yes","unknown"])
        let names = try FileManager.default.contentsOfDirectory(atPath:a.path).sorted()
        let repeated = try FileManager.default.contentsOfDirectory(atPath:b.path).sorted()
        #expect(names.count == 4 && names == repeated)
        for name in names { #expect(try Data(contentsOf:a.appendingPathComponent(name)) == Data(contentsOf:b.appendingPathComponent(name))) }
        if format == .bvh {
            #expect(written[0].renamedJoints.count == 1)
            let rename = try #require(written[0].renamedJoints.first)
            #expect(["Left To","Left_To"].contains(rename.from) && rename.to == "Left_To_2")
        }
        let origin = try #require(ClipOrigin(beside:a.appendingPathComponent(written[0].file),bytes:Data(contentsOf:a.appendingPathComponent(written[0].file))))
        #expect(origin.motion == .simulated && origin.commercialUse == .yes)
        // A statement about another file is not believed.
        #expect(ClipOrigin(beside:a.appendingPathComponent(written[0].file),bytes:Data()) == nil)
    }
    // A target rig is one more source, and nothing is known about it.
    var adapted = try Project().editingClips(.replace([input]))
    try adapted.setTarget(longLegs(),filename:"LongLegs.json")
    #expect(try ClipExport.write(adapted,format:.glb,to:out("rig"))[0].commercialUse == "unknown")
}

@Test func tagsSelectIntervalsAndTheCommandRefusesAFolder() throws {
    let out = try Output()
    var project = Project()
    project.marks = [Annotation(first:10,last:49,tag:"walk",left:nil,right:nil),Annotation(first:100,last:159,tag:"Walk",left:nil,right:nil)]
    project.matchTag = "walk"
    #expect(try ClipExport.takes(project).map(\.clip.poses.count) == [40,60])
    let file = out("Take.nmotionproject")
    try project.encoded().write(to:file)
    let target = out("clips")
    #expect(ClipExport.command([file.path,"--format","glb","--out",target.path,"--json"]).code == 0)
    let before = try FileManager.default.contentsOfDirectory(atPath:target.path).sorted()
    #expect(before.count == 4)
    let again = ClipExport.command([file.path,"--format","bvh","--out",target.path])
    #expect(again.code == 1 && again.error?.contains("already exists") == true)
    #expect(try FileManager.default.contentsOfDirectory(atPath:target.path).sorted() == before)
    for bad in [[],[file.path],[file.path,"--format","fbx","--out",out("x").path],[file.path,"--format","glb"]] {
        #expect(ClipExport.command(bad).code == 64)
    }
}
