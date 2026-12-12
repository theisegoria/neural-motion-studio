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
