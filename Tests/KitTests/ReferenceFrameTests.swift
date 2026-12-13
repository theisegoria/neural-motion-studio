import Foundation
import Testing
import simd
@testable import StudioKit

/// Seeded unit rotations for every non-root joint. Angles reach about 120 degrees.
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

/// The same motion on a rig whose joint frames are rotated in the reference pose.
private func reexpressed(_ clip: Clip, _ local: [Q?]) throws -> Clip {
    let frames = try #require(ReferenceFrames(parents:clip.parents,local:local))
    let poses = clip.poses.map { pose in
        var t = pose.t
        for j in t.indices.dropFirst() { t[j] = frames.world[clip.parents[j]].inverse.act(pose.t[j]) }
        return Pose(t:t,q:frames.native(pose.q))
    }
    return try clip.replacingPoses(poses)
}

private func rig(_ clip: Clip, rotations local: [Q?]) throws -> RetargetRig {
    var rig = try RetargetRig(clip)
    rig.version = 2
    for j in rig.joints.indices { rig.joints[j].rotation = local[j]?.vector }
    return rig
}

private func largestDistance(_ a: Clip, _ b: Clip, joints: [Int]? = nil) -> Float {
    var worst: Float = 0
    for i in a.poses.indices {
        let p = a.poses[i].world(a.parents).t, q = b.poses[i].world(b.parents).t
        for j in joints ?? Array(p.indices) { worst = max(worst,simd_distance(p[j],q[j])) }
    }
    return worst
}

private func angle(_ a: Q, _ b: Q) -> Float {
    let d = a.inverse*b
    return 2*atan2(simd_length(d.imag),abs(d.real))
}

@Test func referenceFramesMatchAHandCalculatedBoneAlongXLeg() throws {
    // The thigh frame is turned so that local +X points down. A 30 degree knee
    // bend about world X is then a rotation about the joint's local +Y.
    let down = Q(angle:-.pi/2,axis:V3(0,0,1))
    let frames = try #require(ReferenceFrames(parents:[-1,0,1],local:[nil,down,nil]))
    let offsets = frames.aligned(offsets:[.zero,V3(0.1,0,0),V3(0.5,0,0)])
    #expect(simd_distance(offsets[1],V3(0.1,0,0)) < 1e-6)
    #expect(simd_distance(offsets[2],V3(0,-0.5,0)) < 1e-6)
    let bend = Q(angle:.pi/6,axis:V3(1,0,0))
    let native = frames.native([identityQ,identityQ,bend])
    #expect(abs(simd_dot(native[1].vector,down.vector)) > 1-1e-6)
    #expect(abs(simd_dot(native[2].vector,Q(angle:.pi/6,axis:V3(0,1,0)).vector)) > 1-1e-6)
    let back = frames.aligned(native)
    #expect(abs(simd_dot(back[2].vector,bend.vector)) > 1-1e-6)
    #expect(ReferenceFrames(parents:[-1,0,1],local:[nil,nil,nil]) == nil)
}

@Test func retargetConvertsTargetReferenceAxes() throws {
    let (input,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    var worst: Float = 0, worstTurn: Float = 0
    for (n,(spine,legs,arms)) in [(5,Float(1.2),Float(1.2)),(3,1.2,0.8),(5,1,0.8)].enumerated() {
        let (expected,_) = try referenceStride(spine:spine,legs:legs,arms:arms,fingers:false)
        let local = scrambled(expected.names.count,seed:UInt32(900+n))
        let frames = try #require(ReferenceFrames(parents:expected.parents,local:local))
        let rotated = try rig(reexpressed(expected,local),rotations:local)
        // A version 1 reader must not treat these offsets as shared axes.
        var old = rotated
        old.version = 1
        #expect(throws:StudioError.self) { try old.resolved() }
        for (j,q) in local.enumerated() where q != nil { old.joints[j].rotation = nil }
        #expect(throws:StudioError.self) { try Retarget.apply(input,to:old,project:Project(),mask:mask) }

        let (aligned,stats) = try Retarget.apply(input,to:RetargetRig(expected),project:Project(),mask:mask)
        let (output,converted) = try Retarget.apply(input,to:rotated,project:Project(),mask:mask)
        #expect(converted.atRest == stats.atRest && converted.dropped == stats.dropped)
        #expect(converted.plants?.intervals == 8 && converted.plants?.contactPairs == 184)
        #expect(converted.plants?.unreachableFrames == stats.plants?.unreachableFrames)
        #expect(abs((converted.plants?.afterMetersPerSecond ?? 1)-(stats.plants?.afterMetersPerSecond ?? 0)) < 1e-4)
        worst = max(worst,largestDistance(aligned,output))
        for i in output.poses.indices {
            let a = aligned.poses[i].world(aligned.parents).q, b = output.poses[i].world(output.parents).q
            for j in a.indices {
                worstTurn = max(worstTurn,angle(a[j]*frames.world[j],b[j]))
            }
            // Fixed local offsets stay those of the rotated rig.
            for j in output.names.indices.dropFirst() {
                #expect(output.poses[i].t[j] == rotated.joints[j].offset)
            }
        }
        // The pack has no source joint. It rests at its reference rotation.
        let pack = try #require(output.names.firstIndex(of:"Pack"))
        #expect(abs(simd_dot(output.poses[40].q[pack].vector,local[pack]!.vector)) > 1-1e-6)
    }
    print("Target reference axes: largest joint deviation \(worst) m, largest orientation deviation \(worstTurn*180 / .pi) degrees")
    #expect(worst < 1e-5)
    #expect(worstTurn < 1e-4)
}

@Test func retargetConvertsSourceReferenceAxes() throws {
    let (input,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
    let (expected,_) = try referenceStride(spine:3,legs:1.2,arms:0.8,fingers:false)
    let sourceLocal = scrambled(input.names.count,seed:77)
    let moved = try reexpressed(input,sourceLocal)
    var target = try RetargetRig(expected)
    // Without the declaration the limbs are not comparable.
    #expect(throws:StudioError.self) { try Retarget.apply(moved,to:target,project:Project(),mask:mask) }
    target.version = 2
    target.sourceRotations = Dictionary(uniqueKeysWithValues:sourceLocal.enumerated().compactMap { j,q in
        q.map { (input.names[j],$0.vector) }
    })
    var direct = Project()
    direct.preservePlants = false
    let (aligned,stats) = try Retarget.apply(input,to:RetargetRig(expected),project:direct,mask:mask)
    let (output,converted) = try Retarget.apply(moved,to:target,project:direct,mask:mask)
    let sourceOnly = largestDistance(aligned,output)
    #expect(converted.dropped == stats.dropped && converted.atRest == stats.atRest)

    // Plants and a pinned wrist use the same contacts and tags after conversion.
    var p = Project()
    p["retargetHands"] = 1
    p.marks = [Annotation(first:6,last:19,tag:"hand.left",left:nil,right:nil)]
    let (pinned,pinnedStats) = try Retarget.apply(input,to:RetargetRig(expected),project:p,mask:mask)
    let (constrained,constrainedStats) = try Retarget.apply(moved,to:target,project:p,mask:mask)
    #expect(constrainedStats.constrainedHands == 14 && pinnedStats.constrainedHands == 14)
    #expect(constrainedStats.unreachableHands == pinnedStats.unreachableHands)
    #expect(constrainedStats.plants?.unreachableFrames == pinnedStats.plants?.unreachableFrames)
    let ends = [pinned.feet[0],pinned.feet[1],try #require(pinned.names.firstIndex(of:"LeftHand"))]
    let effectors = largestDistance(pinned,constrained,joints:ends)
    let interior = largestDistance(pinned,constrained)
    print("Source reference axes with plants and a pinned wrist: feet and wrist \(effectors) m, every joint \(interior) m")
    #expect(effectors < 1e-5)
    // A limb at full reach places its middle joint through a square root of the
    // remaining slack, which magnifies rounding. Ends stay exact. Middles stay below 1 mm.
    #expect(interior < 1e-3)

    // Different axes on both rigs at once.
    let targetLocal = scrambled(expected.names.count,seed:78)
    var both = try rig(reexpressed(expected,targetLocal),rotations:targetLocal)
    both.sourceRotations = target.sourceRotations
    let (double,_) = try Retarget.apply(moved,to:both,project:direct,mask:mask)
    let bothSides = largestDistance(aligned,double)
    print("Source reference axes: largest joint deviation \(sourceOnly) m. Both rigs: \(bothSides) m")
    #expect(sourceOnly < 1e-5)
    #expect(bothSides < 1e-5)

    target.sourceRotations = ["Nobody":SIMD4<Float>(0,0,0,1)]
    #expect(throws:StudioError.self) { try Retarget.apply(moved,to:target,project:direct,mask:mask) }
    target.sourceRotations = ["Root":SIMD4<Float>(0,1,0,0)]
    #expect(throws:StudioError.self) { try Retarget.apply(moved,to:target,project:direct,mask:mask) }
}

@Test func referenceRotationsAreValidated() throws {
    let (clip,_) = try referenceStride(spine:3,legs:1,arms:1,fingers:false)
    var target = try RetargetRig(clip)
    #expect(target.frames() == nil)
    target.joints[2].rotation = SIMD4<Float>(0,0,0,1)
    #expect(throws:StudioError.self) { try target.resolved() }
    target.version = 2
    _ = try target.resolved()
    #expect(target.frames() == nil)
    target.joints[2].rotation = SIMD4<Float>(0,0,0,1.2)
    #expect(throws:StudioError.self) { try target.resolved() }
    target.joints[2].rotation = SIMD4<Float>(.nan,0,0,1)
    #expect(throws:StudioError.self) { try target.resolved() }
    target.joints[2].rotation = nil
    target.joints[0].rotation = SIMD4<Float>(0,1,0,0)
    #expect(throws:StudioError.self) { try target.resolved() }
    target.joints[0].rotation = SIMD4<Float>(0,0,0,-1)
    _ = try target.resolved()
    target.version = 3
    #expect(throws:StudioError.self) { try target.resolved() }

    // A version 1 file keeps its bytes and omits the new fields.
    let plain = try JSONEncoder().encode(RetargetRig(clip))
    #expect(!String(decoding:plain,as:UTF8.self).contains("otation"))
    // A half turn about X flips the knee offset. The stated reference pose repairs it.
    var flipped = try RetargetRig(clip)
    let knee = try #require(flipped.names.firstIndex(of:"LeftKnee"))
    flipped.joints[knee].offset *= -1
    flipped.joints[knee+1].offset *= -1
    #expect(throws:StudioError.self) { try Retarget.apply(clip,to:flipped,project:Project(),mask:[[],[]]) }
    flipped.version = 2
    flipped.joints[flipped.joints[knee].parent].rotation = SIMD4<Float>(1,0,0,0)
    var bypass = Project()
    bypass.preservePlants = false
    let (output,_) = try Retarget.apply(clip,to:flipped,project:bypass,mask:[[],[]])
    #expect(largestDistance(clip,output) < 1e-5)
}

@Test func mirroringCommutesWithReferenceAxisConversion() throws {
    let (input,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:false)
    let (expected,_) = try referenceStride(spine:3,legs:1.2,arms:0.8,fingers:false)
    var bypass = Project()
    bypass.preservePlants = false
    let targetLocal = scrambled(expected.names.count,seed:31)
    let rotated = try rig(reexpressed(expected,targetLocal),rotations:targetLocal)
    let sourcePairs = MirrorPair.discover(input.names)
    #expect(sourcePairs.count == 6)
    let (plain,_) = try Retarget.apply(input,to:rotated,project:bypass,mask:mask)
    let (flipped,_) = try Retarget.apply(input.mirrored(sourcePairs),to:rotated,project:bypass,mask:mask)
    var partner = Array(expected.names.indices)
    for pair in MirrorPair.discover(expected.names) { partner[pair.left] = pair.right; partner[pair.right] = pair.left }
    var worst: Float = 0
    for i in plain.poses.indices {
        let a = plain.poses[i].world(plain.parents).t, b = flipped.poses[i].world(flipped.parents).t
        for j in a.indices { worst = max(worst,simd_distance(a[partner[j]]*V3(-1,1,1),b[j])) }
    }
    print("Mirror then convert against convert then reflect: \(worst) m")
    #expect(worst < 1e-5)

    // A source with its own axes can only be mirrored when its frames are symmetric.
    var world = [Q](repeating:identityQ,count:input.names.count)
    let seeds = scrambled(input.names.count,seed:32)
    for pair in sourcePairs {
        world[pair.left] = seeds[pair.left]!
        world[pair.right] = Q(vector:world[pair.left].vector*SIMD4<Float>(1,-1,-1,1))
    }
    func local(_ world: [Q]) -> [Q?] {
        world.indices.map { $0 == 0 ? nil : world[input.parents[$0]].inverse*world[$0] }
    }
    func declared(_ local: [Q?]) throws -> RetargetRig {
        var target = try RetargetRig(expected)
        target.version = 2
        target.sourceRotations = Dictionary(uniqueKeysWithValues:local.enumerated().compactMap { j,q in
            q.map { (input.names[j],$0.vector) }
        })
        return target
    }
    var mirror = bypass
    mirror["mirror"] = 1
    mirror.mirrorPairs = sourcePairs
    let symmetric = local(world)
    // Re-express first, then reflect the stored channels as the importer does.
    let moved = try reexpressed(input,symmetric).mirrored(sourcePairs)
    let (reference,_) = try Retarget.apply(input.mirrored(sourcePairs),to:RetargetRig(expected),project:mirror,mask:mask)
    let (output,_) = try Retarget.apply(moved,to:declared(symmetric),project:mirror,mask:mask)
    #expect(largestDistance(reference,output) < 1e-5)
    world[sourcePairs[0].right] = seeds[sourcePairs[0].right]!
    let skewed = local(world)
    #expect(throws:StudioError.self) {
        try Retarget.apply(reexpressed(input,skewed).mirrored(sourcePairs),to:declared(skewed),project:mirror,mask:mask)
    }
}

@Test func rotatedTargetRunsThroughTheProjectPipeline() throws {
    let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples/LongLegs.json")
    let original = try Data(contentsOf:path)
    var target = try JSONDecoder().decode(RetargetRig.self,from:original)
    let local = scrambled(target.joints.count,seed:5)
    let frames = try #require(ReferenceFrames(parents:target.parents,local:local))
    target.version = 2
    for j in target.joints.indices.dropFirst() {
        target.joints[j].offset = frames.world[target.joints[j].parent].inverse.act(target.joints[j].offset)
        target.joints[j].rotation = local[j]?.vector
    }
    var plain = Project(), rotated = Project()
    try plain.setTarget(original,filename:"LongLegs.json")
    try rotated.setTarget(JSONEncoder().encode(target),filename:"Rotated.json")
    // The embedded version 2 rig survives a save and reopen.
    rotated = try Project.read(rotated.encoded())
    var direct = (plain,rotated)
    direct.0.preservePlants = false; direct.1.preservePlants = false
    let unplanted = try largestDistance(Database(project:direct.0).clip,Database(project:direct.1).clip)
    let a = try Database(project:plain), b = try Database(project:rotated)
    #expect(a.contacts == b.contacts)
    let feet = largestDistance(a.clip,b.clip,joints:a.clip.feet)
    print("Rotated LongLegs: direct transfer \(unplanted) m, planted feet \(feet) m")
    #expect(unplanted < 2e-5 && feet < 2e-5)
    // Knees of fully extended planted legs magnify rounding. See the source test.
    #expect(largestDistance(a.clip,b.clip) < 1e-3)
    var feature: Float = 0
    for (x,y) in zip(a.features,b.features) { for (u,v) in zip(x,y) { feature = max(feature,abs(u-v)) } }
    print("Rotated LongLegs: largest joint deviation \(largestDistance(a.clip,b.clip)) m, largest feature deviation \(feature)")
    #expect(feature < 1e-3)
    #expect(b.retarget?.plants?.unreachableFrames == a.retarget?.plants?.unreachableFrames)
    #expect(try b.match(frame:64,project:rotated,model:nil).0.vector.allSatisfy { $0.isFinite })
    #expect(!b.pack(model:nil).isEmpty)

    // Procedural get-ups reach the same world poses in the rotated joint frames.
    let chains = try target.resolved()
    let joints = [chains["spine"]!.last!,chains["leftArm"]!.last!,chains["rightArm"]!.last!]+a.clip.feet
    var first = RecoverySet(joints:joints,rigID:1), second = RecoverySet(joints:joints,rigID:1)
    var getup: Float = 0
    for kind in 1...4 {
        try first.generate(a.clip,chains:chains,kind:kind)
        try second.generate(b.clip,chains:chains,kind:kind,frames:target.frames())
    }
    for (p,q) in zip(first.poses,second.poses) {
        let u = p.world(a.clip.parents).t, v = q.world(b.clip.parents).t
        for j in u.indices { getup = max(getup,simd_distance(u[j],v[j])) }
        #expect(q.t[5] == b.clip.poses[0].t[5])
    }
    print("Rotated LongLegs get-ups: largest joint deviation \(getup) m over \(second.poses.count) frames")
    #expect(second.poses.count == 384 && getup < 2e-5)
    rotated.demoGetups = true
    #expect(try Database(project:rotated).recovery != nil)
}
