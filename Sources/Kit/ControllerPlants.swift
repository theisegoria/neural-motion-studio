import Foundation
import simd
internal import CMotion

extension Project {
    /// Post-process the matched pose. This must not change a training example or an NMOT export.
    public var lockControllerFeet: Bool {
        get { values["lockControllerFeet"] == 1 }
        set { values["lockControllerFeet"] = newValue ? 1 : nil }
    }
}

extension Database {
    static func contactStarts(_ contacts: [[Float]],_ clip: Clip) -> [[Int]] {
        contacts.map { side in
            var start = -1
            return side.indices.map { frame in
                if frame == clip.starts[frame] || side[frame] == 0 { start = -1 }
                if start < 0, side[frame] > 0 { start = frame }
                return start
            }
        }
    }

    func validatePlantChains() throws {
        var used = Set<Int>()
        for foot in clip.feet {
            var id = foot
            for _ in 0..<3 {
                guard id > 0, used.insert(id).inserted else {
                    throw StudioError("Choose separate hip, knee and ankle chains for controller plants.")
                }
                id = clip.parents[id]
            }
        }
    }

    /// Seek directly to the first plant and, during release, the final held pose.
    /// No mutable frame history, so scrubbing and sequential preview agree. Reconstruct
    /// the constant-control root motion by summing a geometric progression of rotations.
    func plantPose(_ input: Pose,frame f: Int,project p: Project,model: MotionModel?) throws -> (pose: Pose,limited: Int) {
        try validatePlantChains()
        let turn = Float(p["turn"])*Float.pi/(180*60), step = Float(p["speed"])/60
        var vector = input.vector
        var limited = 0
        try parentWords.withUnsafeBytes { bytes in
            var rig = nmotion()
            rig.parents = bytes.bindMemory(to:UInt8.self).baseAddress
            rig.joints = UInt32(clip.names.count)
            for (side,joint) in clip.feet.enumerated() {
                var last = f
                while last >= clip.starts[f], f-last < 8, contactStarts[side][last] < 0 { last -= 1 }
                guard last >= clip.starts[f], f-last < 8 else { continue }
                let first = contactStarts[side][last]
                guard first >= 0, last > first else { continue }
                var state = nmotion_plant()
                func apply(_ pose: inout [Float],_ held: Bool,_ ticks: Int) throws {
                    let angle = turn*Float(ticks)
                    let half = turn/2
                    let radius = step * (abs(half) < 1e-10 ? Float(ticks):sin(angle/2)/sin(half))
                    let direction = turn*Float(ticks-1)/2
                    let status = nmotion_plant_step(&rig,&state,&pose,Int32(joint),held ? 1:0,
                                                   radius*sin(direction),radius*cos(direction),angle,UInt32(ticks))
                    guard status != 0 else { throw StudioError("Check the controller leg chains and bone lengths.") }
                    if status == 2, last == f { limited += 1 }
                }
                var atStart = sample(frame:first,project:p,model:model).pose.vector
                try apply(&atStart,true,1)
                if last == f {
                    try apply(&vector,true,last-first)
                } else {
                    var atRelease = sample(frame:last,project:p,model:model).pose.vector
                    try apply(&atRelease,true,last-first)
                    try apply(&vector,false,f-last)
                }
            }
        }
        return (Pose.from(vector),limited)
    }
}

private struct PlantMetrics {
    var slip = 0.0, lockedSlip = 0.0, step = 0.0, lockedStep = 0.0
    var maxOffset = 0.0, limited = 0, pairs = 0
    var previous: (Pose,Pose)?

    mutating func add(_ db: Database,_ f: Int,_ raw: Pose,_ corrected: Pose,_ limits: Int,
                      _ yaw: Float,_ travel: Float) {
        let now = raw.world(db.clip.parents), fixed = corrected.world(db.clip.parents)
        limited += limits
        for i in now.t.indices {
            maxOffset = max(maxOffset,Double(simd_distance(now.t[i],fixed.t[i])))
        }
        if f > db.clip.starts[f], let (a,b) = previous {
            for i in now.t.indices {
                step = max(step,Double(simd_distance(a.t[i],now.t[i])))
                lockedStep = max(lockedStep,Double(simd_distance(b.t[i],fixed.t[i])))
            }
            let turn = Q(angle:yaw,axis:V3(0,1,0))
            let displacement = V3(0,0,travel)
            for (side,j) in db.clip.feet.enumerated() where db.contacts[side][f-1] > 0 && db.contacts[side][f] > 0 {
                let delta = turn.act(now.t[j])+displacement-a.t[j]
                let locked = turn.act(fixed.t[j])+displacement-b.t[j]
                slip += 60*Double(hypot(delta.x,delta.z))
                lockedSlip += 60*Double(hypot(locked.x,locked.z))
                pairs += 1
            }
        }
        previous = (now,fixed)
    }

    func report(_ key: String,into result: inout [String:Double],runtime: Bool) {
        if pairs > 0 {
            if runtime { result[key+"PlantSlipMetersPerSecond"] = slip/Double(pairs) }
            result[key+"LockedSlipMetersPerSecond"] = lockedSlip/Double(pairs)
        }
        result[key+"MaxStepMeters"] = step
        result[key+"LockedMaxStepMeters"] = lockedStep
        result[key+"MaxCorrectionMeters"] = maxOffset
        result[key+"LimitedFootFrames"] = Double(limited)
    }
}

extension Database {
    /// Measure on the native random-access sampler and the real streaming C controller.
    /// Both use an externally supplied gait schedule, never a mask derived from their output.
    func comparePlants(_ project: Project,_ model: MotionModel?,key: String,count: Int,
                       into result: inout [String:Double]) throws {
        try validatePlantChains()
        let yaw = Float(project["turn"])*Float.pi/(180*60)
        let travel = Float(project["speed"])/60
        var native = PlantMetrics(), runtime = PlantMetrics()
        try pack(model:model).withUnsafeBytes { bytes in
            var rig = nmotion(), actor = nmotion_controller()
            guard nmotion_open(&rig,bytes.baseAddress,bytes.count) != 0 else { throw StudioError("Invalid runtime model.") }
            var feet = [nmotion_plant(),nmotion_plant()]
            for f in 0..<count {
                try Task.checkCancellation()
                let raw = sample(frame:f,project:project,model:model).pose
                let locked = try plantPose(raw,frame:f,project:project,model:model)
                native.add(self,f,raw,locked.pose,locked.limited,yaw,travel)
                if f == clip.starts[f] {
                    nmotion_reset(&actor)
                    feet = [nmotion_plant(),nmotion_plant()]
                }
                let x = query(frame:f,project:project)
                let request = x.indices.map { x[$0]/invSD[$0]+mean[$0] }
                guard nmotion_tick(&rig,&actor,request,Float(project["trajectory"]),
                                   UInt32(project["interval"]),Float(project["blend"])) == 1 else {
                    throw StudioError("Runtime controller failed.")
                }
                var values = withUnsafeBytes(of:&actor.pose) {
                    Array($0.bindMemory(to:Float.self).prefix(7*clip.names.count))
                }
                let original = Pose.from(values)
                var limited = 0
                for (side,j) in clip.feet.enumerated() {
                    let status = nmotion_plant_step(&rig,&feet[side],&values,Int32(j),
                                                   contacts[side][f] > 0 ? 1:0,0,travel,yaw,1)
                    guard status != 0 else { throw StudioError("Check the controller leg chains and bone lengths.") }
                    if status == 2 { limited += 1 }
                }
                runtime.add(self,f,original,Pose.from(values),limited,yaw,travel)
            }
        }
        native.report(key,into:&result,runtime:false)
        let runtimeKey = model == nil ? "runtimeDatabase":"runtimeLearned"
        runtime.report(runtimeKey,into:&result,runtime:true)
    }
}
