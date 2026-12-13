import Darwin
import Foundation
import simd

/// Keep the Release fixture's paired Float32 sine and cosine in both build
/// configurations. An optimizer-dependent last bit feeds back into training.
private func gaitRotation(angle: Float, axis: V3) -> Q {
    var s: Float = 0, c: Float = 0
    Darwin.__sincosf(angle*0.5,&s,&c)
    return Q(real:c,imag:axis*s)
}

/// Independent forward synthesis. The feet move along fixed world-space stance intervals.
func referenceStride(spine: Int, legs: Float, arms: Float, fingers: Bool,
                     seed initial: UInt32 = 181, framesPerStep: Int = 24) throws -> (Clip,[[Float]]) {
    guard (1...16).contains(spine), (2...600).contains(framesPerStep), legs > 0, arms > 0 else {
        throw StudioError("Invalid synthetic gait dimensions.")
    }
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
    var seed = initial
    var z: Float = 0
    for step in 0..<8 {
        seed = 1664525 &* seed &+ 1013904223
        let stride = (0.25 + Float(seed%30)/300)*legs
        for f in 0..<framesPerStep {
            let u = Float(f)/Float(framesPerStep-1)
            let phase = Float.pi*(Float(step)+u)
            var t = offsets, q = Array(repeating:identityQ,count:names.count)
            t[0] = V3(0,0.85*legs,z+u*stride)
            for j in 0..<spine { q[7+j] = gaitRotation(angle:0.21*sin(phase)/Float(spine),axis:y) }
            for side in 0...1 {
                let plant = side == step%2
                mask[side].append(plant ? 1 : 0)
                let ankle = plant ? 0.5 : -0.5+2*u*u*(3-2*u)
                let dz = (ankle-u)*stride
                let dy = (0.85-(plant ? 0 : 0.1*sin(.pi*u)))*legs
                let angle = atan2(-dz,dy), knee = acos(hypot(dz,dy)/legs)
                let hip = 1+3*side
                q[hip] = gaitRotation(angle:angle-knee,axis:x)
                q[hip+1] = gaitRotation(angle:2*knee,axis:x)
                q[hip+2] = gaitRotation(angle:-angle-knee,axis:x)
                let shoulder = chest+1+3*side
                q[shoulder] = gaitRotation(angle:(side == 0 ? 0.3:-0.3)*cos(phase),axis:x)
                q[shoulder+1] = gaitRotation(angle:-0.7,axis:x)
            }
            poses.append(Pose(t:t,q:q))
        }
        z += stride
    }
    return (try Clip(names:names,parents:parents,poses:poses),mask)
}

extension MotionHoldout {
    static func generated(_ seeds: [UInt32], target: Bool, step: Int = 24) throws -> Take {
        var poses = [Pose](), cuts = [Int](), contacts: [[Float]] = [[],[]]
        var template: Clip?
        for seed in seeds {
            let (motion, flags) = try referenceStride(spine:target ? 3:5,legs:target ? 1.2:1,
                arms:target ? 0.8:1,fingers:!target,seed:seed,framesPerStep:step)
            template = motion
            poses.append(contentsOf:motion.poses)
            cuts.append(poses.count)
            for side in 0...1 { contacts[side] += flags[side] }
        }
        guard let template else { throw StudioError("Empty synthetic partition.") }
        let clip = try Clip(names:template.names,parents:template.parents,poses:poses,segments:cuts)
        return try Take(Database(clip,threshold:0.055,mask:contacts),
                        labels:seeds.map { "seed-\($0)-step-\(step)" },origins:seeds.map(String.init))
    }

    /// A new straight walk with independent phase and step lengths is bent
    /// into an unseen path. The analytic labels are not collision truth.
    static func turning(_ seed: UInt32,target: Bool,step: Int) throws -> Take {
        let source = try generated([seed],target:target,step:step)
        let clip = source.db.clip
        var poses = clip.poses, position = poses[0].t[0]
        let sign: Float = seed.isMultiple(of:2) ? 1:-1
        for i in poses.indices {
            let t = Float(i)/60
            let yaw = sign * 0.78 * sin(1.6*t)
            let facing = gaitRotation(angle:yaw,axis:V3(0,1,0))
            if i > 0 { position += facing.act(clip.poses[i].t[0]-clip.poses[i-1].t[0]) }
            poses[i].t[0] = position
            poses[i].q[0] = facing
        }
        let curved = try clip.replacingPoses(poses)
        return try Take(Database(curved,threshold:0.055,mask:source.db.contacts),
                        labels:["turn-\(seed)-step-\(step)"],origins:[String(seed)])
    }

    static func generatedRun(target: Bool,conditioned: Bool = false,confirmation: Bool = false) throws -> Run {
        let train = try generated([1001,1002,1003,1004],target:target)
        let rig = target ? "spine3-legs1.2-arms0.8":"spine5-legs1-arms1"
        if confirmation {
            let seeds: [UInt32] = [5101,5102,5103,5104,5105,5106,5201,5202]
            let steps = [24,24,17,21,27,31,23,29]
            let partitions = ["confirmation","confirmation","cadence","cadence","cadence","cadence","turn","turn"]
            return try run(train,rig:rig,partitions:partitions,conditioned:conditioned) { i in
                if partitions[i] == "turn" { return try turning(seeds[i],target:target,step:steps[i]) }
                return try generated([seeds[i]],target:target,step:steps[i])
            }
        }
        let seeds: [UInt32] = [1005,1006,2001,2002,3001,3002]
        let steps = [24,24,24,24,18,30]
        return try run(train,rig:rig,partitions:["development","development","test","test","cadence","cadence"],
                       conditioned:conditioned) { i in
            try generated([seeds[i]],target:target,step:steps[i])
        }
    }
}
