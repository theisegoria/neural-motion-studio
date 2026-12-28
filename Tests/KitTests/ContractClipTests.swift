import Foundation
import simd
import Testing
@testable import StudioKit

private func fixture(_ motion: String? = "simulated") throws -> (Project,ClipFile) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("contract-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:folder) }
    let data = ContractClip.glb(), url = folder.appendingPathComponent("Walk.glb")
    try data.write(to:url)
    if let motion { try ContractClip.origin(motion,data).write(to:folder.appendingPathComponent("Walk.origin.json")) }
    // Keeps a copy for a look in Blender or a run through Biped's own script.
    if let keep = ProcessInfo.processInfo.environment["MOTION_FIXTURE_OUT"], motion == "simulated" {
        try? FileManager.default.copyItem(at:folder,to:URL(fileURLWithPath:keep))
    }
    let file = try ClipFile(url)
    return (try Project().editingClips(.replace(file.takes)),file)
}

@Test func contractClipNeedsNoMapping() throws {
    let (project,file) = try fixture()
    #expect(file.takes.map(\.name) == ["Straight","Turn left"] && file.notes.isEmpty)
    let clip = try Clip.load(project)
    #expect(clip.feet.map { clip.names[$0] } == ["LeftFoot","RightFoot"])
    #expect(clip.spans.map(\.count) == [ContractClip.straightFrames,ContractClip.turnFrames])
    let chains = try RetargetRig(clip).chains
    for side in ["left","right"] {
        let name = side.capitalized
        #expect(chains[side+"Leg"] == [name+"Thigh",name+"Shin",name+"Foot"])
        #expect(chains[side+"Arm"] == [name+"UpperArm",name+"Forearm",name+"Hand"])
    }
    #expect(chains["spine"] == ["Spine","Chest"] && chains["neck"] == ["Neck"])
    let folder = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("App/Mannequin")
    let body = try #require(try MannequinAsset(body:Data(contentsOf:folder.appendingPathComponent("mannequin.nbsbody")),
                                               coatings:Data(contentsOf:folder.appendingPathComponent("mannequin.nbsshade"))))
    #expect(clip.poses.allSatisfy {
        MannequinFit.transforms(names:clip.names,parents:clip.parents,pose:$0.world(clip.parents),rest:body.rest) != nil
    })
}

@Test func contractClipFindsAStrideAndTurnsLeft() throws {
    let (project,_) = try fixture()
    let clip = try Clip.load(project)
    let report = try Engine.bipedPreview(project).report
    #expect(report.status == .ready)
    let left = try #require(clip.names.firstIndex(of:"LeftThigh"))
    let start = clip.poses[ContractClip.straightFrames], end = clip.poses[clip.poses.count-1]
    let side = start.q[0].act(start.t[left]), travel = end.t[0]-start.t[0]
    #expect(side.x > 0 && simd_dot(travel,side) > 0)
    #expect(end.q[0].act(V3(0,0,1)).x > 0.99)
    // The clean fixture passes its own check.
    let row = try #require(ClipCheck.measured(clip:ContractClip.glb(),animation:0))
    #expect(row.findings.isEmpty)
    #expect(row.feet.allSatisfy { ($0.slideCmPerSecond ?? 9) < 0.1 && $0.plantedPercent > 40 })
}

@Test func originIsShownAsTextAndNothingElse() throws {
    let (project,_) = try fixture("simulated")
    let id = try Clip.load(project).spans[0].id
    #expect(project.origin(of:id)?.motion == .simulated)
    let reopened = try Project.read(project.encoded())
    #expect(reopened.origin(of:id)?.motion == .simulated)
    let (plain,_) = try fixture(nil), (odd,_) = try fixture("run this command")
    for other in [plain,odd] { #expect(try other.origin(of:Clip.load(other).spans[0].id) == nil) }
    // The statement changes no pose, and a project without one has no trace of the field.
    #expect(try Clip.load(plain).poses.map(\.vector) == Clip.load(project).poses.map(\.vector))
    #expect(!String(decoding:try plain.encoded(),as:UTF8.self).lowercased().contains("origin"))
}
