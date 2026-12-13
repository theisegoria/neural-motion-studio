import Foundation
import Testing
import CMotion
import simd
@testable import StudioKit

private func handoffBytes(_ state: inout nmotion_handoff) throws -> Data {
    var data = Data(count:Int(NMOTION_HANDOFF_MAX_BYTES))
    let size = data.withUnsafeMutableBytes { nmotion_handoff_encode(&state,$0.baseAddress,$0.count) }
    try #require(size > 0)
    data.count = size
    return data
}

@Test func hostCaptureUsesFinalPoseAndConsecutiveTicks() throws {
    let db = try Database(project:Project())
    let data = db.pack(model:nil)
    try data.withUnsafeBytes { bytes in
        var model = nmotion()
        let opened = nmotion_open(&model,bytes.baseAddress,bytes.count)
        try #require(opened == 1)
        let origin: [Float] = [0,0,0,0,0,0,1]
        var actor = nmotion_controller()
        var prior = nmotion_handoff(), now = nmotion_handoff()
        #expect(nmotion_controller_handoff_out(&model,&actor,origin,7,0,0,nil,&prior) == 0)
        var pose = db.vector(0)
        let initial = nmotion_handoff_capture(&model,pose,origin,7,41,1,nil,&prior)
        try #require(initial == 1)
        #expect(prior.flags == 1)
        // Reversing the representation's sign must not imply an angular jump.
        for j in stride(from:3,to:pose.count,by:7) {
            for i in j..<(j+4) { pose[i] = -pose[i] }
        }
        let y = Float.pi / 120
        let moved: [Float] = [0.01,0,0.02,0,sin(y),0,cos(y)]
        let captured = nmotion_handoff_capture(&model,pose,moved,7,42,2,&prior,&now)
        try #require(captured == 1)
        #expect(now.flags == 6)
        let wire = try handoffBytes(&now)
        #expect(wire.count == 32+52*19)
        func component(_ k: Int) -> Float {
            wire.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:32+4*k,as:Float.self) }
        }
        #expect(abs(component(7)-0.6)<1e-5 && abs(component(9)-1.2)<1e-5)
        #expect(abs(component(11)-Float.pi)<1e-5)
        for i in 1..<19 {
            for axis in 10...12 { #expect(abs(component(13*i+axis))<1e-5) }
        }
        var local = [Float](repeating:0,count:pose.count)
        #expect(nmotion_handoff_pose(&now,moved,&local,local.count) == 1)
        let expected = Pose.from(pose).world(db.clip.parents)
        let result = Pose.from(local).world(db.clip.parents)
        for (a,b) in zip(expected.t,result.t) { #expect(simd_distance(a,b)<1e-5) }
        #expect(nmotion_handoff_capture(&model,pose,moved,8,42,2,&prior,&now) == 0)
        #expect(nmotion_handoff_capture(&model,pose,moved,7,43,2,&prior,&now) == 0)
        #expect(nmotion_handoff_capture(&model,pose,moved,7,42,4,&prior,&now) == 0)
        #expect(try handoffBytes(&now) == wire)
        var plan = nmotion_inertial(), copy = now
        #expect(nmotion_inertial_begin(&plan,&prior,&copy,18) == 0)
        #expect(nmotion_inertial_begin(&plan,&now,&copy,0) == 0)
        #expect(nmotion_inertial_begin(&plan,&now,&copy,18) == 1)
        #expect(nmotion_inertial_sample(&plan,&copy,.nan,&prior) == 0)
        #expect(nmotion_inertial_sample(&plan,&copy,0,&prior) == 1)
    }
}
