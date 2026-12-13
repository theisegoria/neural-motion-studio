import Foundation
import Testing
import simd
@testable import StudioKit

/// Independent sagittal gait with equal 50 cm bones. Each half-stride has one fixed
/// ankle and one swinging ankle. The injected drift alternates direction at each step.
private func gait(step: Int, stride: Float, drift: Bool) throws -> (Clip, [[Float]]) {
    let names = ["Root","LeftHip","LeftKnee","LeftFoot","RightHip","RightKnee","RightFoot"]
    let parents = [-1,0,1,2,0,4,5]
    let x = V3(1,0,0), bone = V3(0,-0.5,0)
    var poses = [Pose](), mask: [[Float]] = [[],[]]
    var seed: UInt32 = 3127
    for k in 0..<10 {
        seed = seed &* 1664525 &+ 1013904223
        let amount = Float(1+seed%5) * 0.01
        for f in 0..<step {
            let phase = Float(f)/Float(step-1)
            let z = (Float(k)+phase)*stride
            let offset: Float = drift ? (phase-0.5)*amount*(k%2 == 0 ? 1:-1) : 0
            let root = V3(0,0.85,z+offset)
            var q = Array(repeating:identityQ,count:names.count)
            for side in 0...1 {
                let planted = k%2 == side
                mask[side].append(planted ? 1 : 0)
                let advance = planted ? 0 : (phase*phase*(3-2*phase)-0.5)*2
                let height: Float = planted ? 0 : 0.12*sin(.pi*phase)
                let dz = (Float(k)+0.5+advance)*stride-z
                let angle = atan2(-dz,0.85-height)
                let bend = acos(hypot(dz,0.85-height))
                let hip = 1+3*side
                q[hip] = Q(angle:angle-bend,axis:x)
                q[hip+1] = Q(angle:2*bend,axis:x)
                q[hip+2] = Q(angle:-angle-bend,axis:x)
            }
            poses.append(Pose(t:[root,-x*0.1,bone,bone,x*0.1,bone,bone],q:q))
        }
    }
    return (try Clip(names:names,parents:parents,poses:poses),mask)
}

private func clean(_ clip: Clip,_ mask: [[Float]]) throws -> (clip: Clip, report: FootCleanupReport) {
    try FootCleanup.apply(clip,world:clip.poses.map { $0.world(clip.parents) },mask:mask)
}

private func kneeStep(_ clip: Clip) -> Float {
    var peak: Float = 0
    for i in 1..<clip.poses.count {
        for knee in [2,5] {
            let d = abs(simd_dot(clip.poses[i-1].q[knee].vector,clip.poses[i].q[knee].vector))
            peak = max(peak,2*acos(min(1,d))*180 / .pi)
        }
    }
    return peak
}

@Test func seededFootskateWalkAndRun() throws {
    for (step,stride) in [(30,Float(0.25)),(18,Float(0.37))] {
        let (reference,mask) = try gait(step:step,stride:stride,drift:false)
        let (sliding,_) = try gait(step:step,stride:stride,drift:true)
        let solved = try clean(sliding,mask)
        let again = try clean(sliding,mask)
        let original = try clean(reference,mask)
        let before = try #require(solved.report.beforeMetersPerSecond)
        let after = try #require(solved.report.afterMetersPerSecond)
        #expect(solved.report.contactPairs == (step-1)*10)
        #expect(solved.report.intervals == 10)
        #expect(solved.report.unreachableFrames.isEmpty)
        #expect(after < 0.005 && after < before*0.1)
        #expect(solved.clip.poses.map(\.vector) == again.clip.poses.map(\.vector))
        var changed: Float = 0, lengthError: Float = 0, referenceError: Float = 0
        for i in reference.poses.indices {
            let expected = reference.poses[i].world(reference.parents)
            let actual = solved.clip.poses[i].world(reference.parents)
            let unchanged = original.clip.poses[i].world(reference.parents)
            for (j,parent) in reference.parents.enumerated() {
                if parent >= 0 {
                    let length = simd_distance(actual.t[j],actual.t[parent])
                    lengthError = max(lengthError,abs(length-simd_length(reference.poses[i].t[j])))
                }
                if (6..<(step-6)).contains(i%step) {
                    referenceError = max(referenceError,simd_distance(actual.t[j],expected.t[j]))
                }
                changed = max(changed,simd_distance(expected.t[j],unchanged.t[j]))
            }
        }
        let extraBend = kneeStep(solved.clip)-kneeStep(reference)
        print("Gait \(step) frames/step, speed \(before) → \(after) m/s, no-slide delta \(changed) m, length error \(lengthError) m, interior error \(referenceError) m, extra knee step \(extraBend)°")
        #expect(referenceError <= 0.02)
        #expect(lengthError <= 1e-5)
        #expect(changed <= 0.001)
        #expect(extraBend <= 2)
    }
}

@Test func cleanupClampsRootAndSeparatesSegments() throws {
    let (source,_) = try gait(step:20,stride:0.2,drift:false)
    var still = source.poses[0]
    still.q = Array(repeating:identityQ,count:still.q.count)
    var far = still
    far.t[0].z += 20
    let cut = try Clip(names:source.names,parents:source.parents,poses:[still,still,far,far],segments:[2,4])
    let mask: [[Float]] = [[1,1,1,1],[1,1,1,1]]
    let untouched = try clean(cut,mask)
    #expect(untouched.clip.poses.map(\.vector) == cut.poses.map(\.vector))
    #expect(untouched.report.intervals == 4)
    #expect(untouched.report.contactPairs == 4)
    far.t[0].z = 1
    let stretch = try Clip(names:source.names,parents:source.parents,poses:[still,far])
    let capped = try clean(stretch,[[1,1],[0,0]])
    #expect(abs(capped.report.maximumRootDropMeters - 0.03) < 1e-6)
    #expect(capped.report.unreachableFrames == [0,1])
    #expect(capped.clip.poses.allSatisfy { $0.vector.allSatisfy(\.isFinite) })
    let empty = try clean(stretch,[[0,0],[0,0]])
    #expect(empty.report.contactPairs == 0)
    #expect(empty.report.afterMetersPerSecond == nil)
    #expect(empty.clip.poses.map(\.vector) == stretch.poses.map(\.vector))
}

@Test func cleanupProjectAndCLI() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let original = directory.appendingPathComponent("raw.nmotionproject")
    let saved = directory.appendingPathComponent("clean.nmotionproject")
    var p = Project()
    p.marks = [Annotation(first:0,last:4,tag:"L",left:true,right:false)]
    let bytes = try p.encoded()
    try bytes.write(to:original)
    let result = try Engine.run(["clean",original.path,"--out",saved.path])
    let report = try JSONDecoder().decode(FootCleanupReport.self,from:Data(result.utf8))
    #expect(try Data(contentsOf:original) == bytes)
    var next = try Project.read(Data(contentsOf:saved))
    #expect(next.cleanFeet)
    let before = try Database(project:p)
    let after = try Database(project:next)
    #expect(before.contacts == after.contacts)
    #expect(before.pack(model:nil) != after.pack(model:nil))
    #expect(after.cleanup?.contactPairs == report.contactPairs)
    #expect(try Engine.stage(next,page:1,mode:0,time:0).cleanup?.contactPairs == report.contactPairs)
    next.cleanFeet = false
    #expect(try next.encoded() == bytes)
    #expect(try Database(project:next).pack(model:nil) == before.pack(model:nil))
    #expect(throws: StudioError.self) { try Engine.run(["clean",original.path,"--out",original.path]) }
    p["leftFoot"] = 1
    p.cleanFeet = true
    #expect(throws: StudioError.self) { try Database(project:p) }
}

@Test func importedCleanupPreservesInputsAndAnkleHeading() throws {
    func bvh(_ origin: Int) -> Data {
        let header = """
        HIERARCHY
        ROOT Hips { OFFSET 0 100 0 CHANNELS 2 Zposition Yrotation
        JOINT LeftThigh { OFFSET -10 0 0 CHANNELS 0
          JOINT LeftKnee { OFFSET 0 -50 0 CHANNELS 0
            JOINT LeftFoot { OFFSET 0 -50 0 CHANNELS 0 }
          }
        }
        JOINT RightThigh { OFFSET 10 0 0 CHANNELS 0
          JOINT RightKnee { OFFSET 0 -50 0 CHANNELS 0
            JOINT RightFoot { OFFSET 0 -50 0 CHANNELS 0 }
          }
        }
        }
        MOTION
        Frames: 20
        Frame Time: 0.016666667
        """
        let rows = (0..<20).map { "\(Double(origin)+Double($0)*0.2) 25" }
        return Data(([header]+rows).joined(separator:"\n").utf8)
    }
    var project = Project()
    project.inputName = "first.bvh"
    project.input = bvh(0)
    project.additionalClips = [ClipInput(name:"last.bvh",bytes:bvh(500))]
    project.marks = [Annotation(first:0,last:39,tag:"lift",left:false,right:nil)]
    let original = try project.encoded()
    let unprocessed = try Database(project:project)
    project.cleanFeet = true
    let copy = try Project.read(project.encoded())
    let processed = try Database(project:copy)
    let report = try #require(processed.cleanup)
    #expect(report.intervals == 2)
    #expect(report.contactPairs == 38)
    #expect(report.maximumRootDropMeters > 0 && report.maximumRootDropMeters < 0.03)
    #expect(report.unreachableFrames.isEmpty)
    #expect((report.afterMetersPerSecond ?? 1) < 0.005)
    #expect(processed.clip.segments == [20,40])
    for i in processed.clip.poses.indices {
        let ankle = processed.clip.feet[1]
        let res = processed.clip.poses[i].world(processed.clip.parents)
        let ref = unprocessed.clip.poses[i].world(processed.clip.parents)
        #expect(abs(simd_dot(res.q[ankle].vector,ref.q[ankle].vector)) > 0.99999)
    }
    var restored = copy
    restored.cleanFeet = false
    #expect(try restored.encoded() == original)
    #expect(try Database(project:restored).pack(model:nil) == unprocessed.pack(model:nil))
}
