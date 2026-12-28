import Foundation
import simd
import Testing
@testable import StudioKit

/// Blender writes the whole local translation in a position channel and repeats the bone in OFFSET.
private func blender(rootOffset: String = "0 0 0") -> Data {
    let header = """
    HIERARCHY
    ROOT Hips { OFFSET \(rootOffset) CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
    JOINT LeftThigh { OFFSET 10 0 0 CHANNELS 3 Zrotation Xrotation Yrotation
      JOINT LeftShin { OFFSET 0 -45 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
        JOINT LeftFoot { OFFSET 0 -42 0 CHANNELS 0 } } }
    JOINT RightThigh { OFFSET -10 0 0 CHANNELS 3 Zrotation Xrotation Yrotation
      JOINT RightShin { OFFSET 0 -45 0 CHANNELS 0
        JOINT RightFoot { OFFSET 0 -42 0 CHANNELS 0 } } }
    }
    MOTION
    Frames: 30
    Frame Time: 0.016666667
    """
    let rows = (0..<30).map { f in "0 90 \(f) 0 0 0 0 \(f) 0 0 -45 0 0 \(f) 0 0 \(-f) 0" }
    return Data(([header] + rows).joined(separator: "\n").utf8)
}

private func imported(_ bytes: Data) throws -> Project {
    try Project().editingClips(.replace([ClipInput(name: "Walk.bvh", bytes: bytes)]))
}

private func thigh(_ clip: Clip, _ frame: Int) -> Float {
    let world = clip.poses[frame].world(clip.parents).t
    return simd_distance(world[clip.names.firstIndex(of: "LeftThigh")!], world[clip.names.firstIndex(of: "LeftShin")!])
}

@Test func bvhPositionChannelBelowTheRootReplacesTheOffset() throws {
    var project = try imported(blender())
    #expect(project.bvhOffsets == .replace)
    let clip = try Clip.load(project)
    for frame in clip.poses.indices { #expect(abs(thigh(clip, frame) - 0.45) < 1e-5) }
    // The old reading, which a saved project keeps, doubles the bone.
    project.bvhOffsets = nil
    let old = try Clip.load(project)
    for frame in old.poses.indices { #expect(abs(thigh(old, frame) - 0.90) < 1e-5) }
}

@Test func bvhRootReadingIsAChoiceThatLeavesTheBonesAlone() throws {
    var project = try imported(blender(rootOffset: "0 7 0"))
    let conflicts = try project.bvhOffsetConflicts()
    #expect(conflicts.root && conflicts.below)
    let channel = try Clip.load(project)
    #expect(abs(channel.poses[3].t[0].y - 0.90) < 1e-5)
    project.bvhOffsets = .addRoot
    let added = try Clip.load(project)
    #expect(abs(added.poses[3].t[0].y - 0.97) < 1e-5)
    #expect(abs(thigh(added, 3) - 0.45) < 1e-5)
    #expect(try !imported(blender()).bvhOffsetConflicts().root)
}

@Test func savedProjectsKeepTheirBVHReadingAndBytes() throws {
    var saved = try imported(blender(rootOffset: "0 7 0"))
    saved.bvhOffsets = nil
    let bytes = try saved.encoded()
    #expect(!String(decoding: bytes, as: UTF8.self).contains("bvhOffsets"))
    let opened = try Project.read(bytes)
    #expect(try opened.encoded() == bytes)
    let clip = try Clip.load(opened)
    #expect(abs(clip.poses[0].t[0].y - 0.97) < 1e-5)
    #expect(abs(thigh(clip, 0) - 0.90) < 1e-5)
    // Adding a take never changes the reading of the takes already there.
    let more = try opened.editingClips(.append([ClipInput(name: "More.bvh", bytes: blender())]))
    #expect(more.bvhOffsets == nil)
    // Run settings hold no source clips, so they hold no reading of them either.
    var current = saved
    current.bvhOffsets = .replace
    #expect(try Project.read(current.trainingSnapshot()).bvhOffsets == nil)
}

@Test func bvhImportCommandSaysWhichRootReadingWasUsed() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bvh-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("Walk.bvh")
    try blender(rootOffset: "0 7 0").write(to: file)
    func run(_ name: String, _ extra: [String] = []) throws -> (String, Project) {
        let out = folder.appendingPathComponent(name + ".nmotionproject")
        let report = try Engine.run(["import", file.path] + extra + ["--out", out.path])
        return (report, try Project.read(HistoryTimeline(data: Data(contentsOf: out), tool: "tests").current))
    }
    let first = try run("A"), second = try run("B", ["--bvh-root", "add"])
    #expect(first.0.contains("The channel was used alone"))
    #expect(first.1.bvhOffsets == .replace)
    #expect(second.0.contains("The two were added"))
    #expect(second.1.bvhOffsets == .addRoot)
    #expect(throws: StudioError.self) { try run("C", ["--bvh-root", "both"]) }
}
