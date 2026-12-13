import Testing
import Foundation
import simd
@testable import StudioKit

/// Independent forward synthesis. The feet move along fixed world-space stance intervals.
private func referenceStride(spine: Int, legs: Float, arms: Float, fingers: Bool) throws -> (Clip,[[Float]]) {
    var names = ["Root"], parents = [-1], offsets = [V3.zero]
    func add(_ name: String,_ parent: Int,_ offset: V3) {
        names.append(name); parents.append(parent); offsets.append(offset)
    }
    let x = V3(1,0,0), y = V3(0,1,0)
    for (side,sign) in [("Left",Float(-1)),("Right",Float(1))] {
        let i = names.count
        add(side+"Hip",0,x*sign*0.09)
        add(side+"Knee",i,-y*(0.5*legs))
        add(side+"Foot",i+1,-y*(0.5*legs))
    }
    for j in 0..<spine { add("Spine\(j)",j == 0 ? 0 : names.count-1,y*(0.48/Float(spine))) }
    let chest = names.count-1
    for (side,sign) in [("Left",Float(-1)),("Right",Float(1))] {
        let i = names.count
        add(side+"Shoulder",chest,x*sign*0.19)
        add(side+"Elbow",i,-y*(0.31*arms))
        add(side+"Hand",i+1,-y*(0.27*arms))
    }
    if fingers {
        add("LeftIndex1",chest+3,-y*0.04)
        add("LeftIndex2",names.count-1,-y*0.035)
    } else {
        add("Pack",chest,V3(0,0,-0.14))
    }
    var poses = [Pose](), mask: [[Float]] = [[],[]]
    var seed: UInt32 = 181
    var z: Float = 0
    for step in 0..<8 {
        seed = 1664525 &* seed &+ 1013904223
        let stride = (0.25 + Float(seed%30)/300)*legs
        for f in 0..<24 {
            let u = Float(f)/23
            let phase = Float.pi*(Float(step)+u)
            var t = offsets, q = Array(repeating:identityQ,count:names.count)
            t[0] = V3(0,0.85*legs,z+u*stride)
            for j in 0..<spine { q[7+j] = Q(angle:0.21*sin(phase)/Float(spine),axis:y) }
            for side in 0...1 {
                let plant = side == step%2
                mask[side].append(plant ? 1 : 0)
                let ankle = plant ? 0.5 : -0.5+2*u*u*(3-2*u)
                let dz = (ankle-u)*stride
                let dy = (0.85-(plant ? 0 : 0.1*sin(.pi*u)))*legs
                let angle = atan2(-dz,dy), knee = acos(hypot(dz,dy)/legs)
                let hip = 1+3*side
                q[hip] = Q(angle:angle-knee,axis:x)
                q[hip+1] = Q(angle:2*knee,axis:x)
                q[hip+2] = Q(angle:-angle-knee,axis:x)
                let shoulder = chest+1+3*side
                q[shoulder] = Q(angle:(side == 0 ? 0.3:-0.3)*cos(phase),axis:x)
                q[shoulder+1] = Q(angle:-0.7,axis:x)
            }
            poses.append(Pose(t:t,q:q))
        }
        z += stride
    }
    return (try Clip(names:names,parents:parents,poses:poses),mask)
}

@Test func retargetArcLengthInterpolation() {
    let axis = V3(0,1,0)
    let from = [Float(10),20,30].map { Q(angle:$0 * .pi/180,axis:axis) }
    var to = Array(repeating:identityQ,count:5)
    let transfer = ChainTransfer([0,1,2],[0,1,2,3,4],Array(repeating:axis,count:3),Array(repeating:axis,count:5))
    transfer.apply(from,to:&to)
    var accumulated = identityQ
    for (q,expected) in zip(to,[Float(6),14,26,42,60]) {
        accumulated = accumulated*q
        let angle = 2*atan2(accumulated.imag.y,accumulated.real)*180/Float.pi
        #expect(abs(angle-expected) < 0.0001)
    }
}

@Test func retargetIndependentProportions() throws {
    let (input,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    var bypass = Project()
    bypass.preservePlants = false
    let identity = try Retarget.apply(input,to:RetargetRig(input),project:bypass,mask:mask)
    #expect(identity.0.poses.map(\.vector) == input.poses.map(\.vector))
    for (spine,legs,arms) in [(5,Float(1.2),Float(1.2)),(3,1.2,0.8),(5,1,0.8)] {
        let (expected,_) = try referenceStride(spine:spine,legs:legs,arms:arms,fingers:false)
        let (output,stats) = try Retarget.apply(input,to:RetargetRig(expected),project:Project(),mask:mask)
        #expect(output.segments == expected.segments)
        #expect(output.poses.count == input.poses.count)
        #expect(stats.atRest == ["Pack"])
        #expect(stats.dropped == ["LeftIndex1","LeftIndex2"])
        #expect(abs(stats.legScale-legs) < 1e-5)
        let plants = try #require(stats.plants)
        let drift = try #require(plants.afterMetersPerSecond)
        #expect(plants.intervals == 8 && plants.contactPairs == 184)
        var hands = [Float](), footMax: Float = 0
        for i in output.poses.indices {
            let a = output.poses[i].world(output.parents)
            let b = expected.poses[i].world(expected.parents)
            for (side,j) in expected.feet.enumerated() where mask[side][i] > 0 {
                footMax = max(footMax,simd_distance(a.t[j],b.t[j]))
            }
            for j in expected.names.indices where expected.names[j].hasSuffix("Hand") {
                hands.append(simd_distance(a.t[j]-a.t[0],b.t[j]-b.t[0]))
            }
        }
        hands.sort()
        let p95 = hands[hands.count*95/100]
        print("Reference stride spine \(spine), legs \(legs), arms \(arms), max foot \(footMax) m, drift \(drift) m/s, wrist p95 \(p95) m")
        #expect(footMax <= 0.02)
        #expect(drift < 0.005)
        #expect(hands.last! <= 0.04)
        let flipped = try output.mirrored(MirrorPair.discover(output.names))
        #expect(flipped.poses.count == output.poses.count)
        let db = Database(output,threshold:0.055,mask:mask)
        #expect(try db.match(frame:64,project:Project(),model:nil).0.vector.allSatisfy { $0.isFinite })
    }
}

@Test func retargetPinAndValidate() throws {
    let (source,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    let (destination,_) = try referenceStride(spine:3,legs:1.2,arms:1.2,fingers:false)
    var project = Project()
    project["retargetHands"] = 1
    project.marks = [Annotation(first:6,last:19,tag:"hand.left",left:nil,right:nil)]
    var rig = try RetargetRig(destination)
    let (_,stats) = try Retarget.apply(source,to:rig,project:project,mask:mask)
    #expect(stats.constrainedHands == 14)
    #expect(stats.unreachableHands == 0)
    #expect((stats.handP95Meters ?? 1) < 1e-5)
    rig.joints[4].parent = 4
    #expect(throws:StudioError.self) { try rig.resolved() }
    rig = try RetargetRig(destination)
    rig.chains["leftLeg"] = rig.chains["rightLeg"]
    #expect(throws:StudioError.self) { try rig.resolved() }
}

@Test func retargetCLIAndRestoration() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    let source = dir.appendingPathComponent("Source.nmotionproject")
    let target = dir.appendingPathComponent("Target.json")
    let result = dir.appendingPathComponent("Result.nmotionproject")
    let original = try Project().encoded()
    try original.write(to:source)
    _ = try Engine.run(["rig",source.path,"--out",target.path])
    _ = try Engine.run(["retarget",source.path,target.path,"--out",result.path,"--no-plants"])
    var p = try Project.read(Data(contentsOf:result))
    #expect(p.targetName == "Target.json")
    #expect(try Engine.stage(p,page:0,mode:0,time:0).retarget?.mappedChains.count == 6)
    #expect(try Engine.run(["match",result.path,"--frame","10"]).contains("pose"))
    let binding = try #require(p.retarget)
    p.retarget = RetargetBinding(filename:binding.filename,bytes:binding.bytes,sha256:"invalid")
    #expect(throws:StudioError.self) { try Project.read(p.encoded()) }
    p.removeTarget()
    #expect(try p.encoded() == original)
}

@Test func retargetRejectsIncompatibleAxesAndAnimatedOffsets() throws {
    let (source,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    var target = try RetargetRig(source)
    target.joints[2].offset *= -1
    #expect(throws:StudioError.self) { try Retarget.apply(source,to:target,project:Project(),mask:mask) }
    target.joints[2].offset *= -1
    var frames = source.poses
    frames[8].t[3].x += 0.02
    let moving = try source.replacingPoses(frames)
    #expect(throws:StudioError.self) { try Retarget.apply(moving,to:target,project:Project(),mask:mask) }
    target.sourceChains = ["spine":["Missing"]]
    #expect(throws:StudioError.self) { try Retarget.apply(source,to:target,project:Project(),mask:mask) }
}

@Test func unreachableHandStaysBounded() throws {
    let (source,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    let (target,_) = try referenceStride(spine:3,legs:1.2,arms:0.6,fingers:false)
    var p = Project()
    p["retargetHands"] = 1
    p.marks = [Annotation(first:0,last:23,tag:"hand.right",left:nil,right:nil),
               Annotation(first:4,last:9,tag:"hand.right",left:nil,right:nil)]
    let (clip,report) = try Retarget.apply(source,to:RetargetRig(target),project:p,mask:mask)
    #expect(report.constrainedHands == 24)
    #expect(report.unreachableHands == 24)
    let j = try #require(clip.names.firstIndex(of:"RightHand"))
    for i in 0...23 {
        let world = clip.poses[i].world(clip.parents)
        #expect(abs(simd_distance(world.t[j-2],world.t[j])-0.58*0.6) < 1e-5)
    }
}
