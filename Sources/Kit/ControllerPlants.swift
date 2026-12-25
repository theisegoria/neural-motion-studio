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

    /// Runtime budget in metres, independent of the 3 cm source edit limit.
    var supportBudget: Float {
        let t = clip.poses[0].t
        let lengths = clip.feet.map { simd_length(t[$0]) + simd_length(t[clip.parents[$0]]) }
        return (lengths.min() ?? 0)*0.2
    }

    func phase(_ f: Int) -> UInt32 {
        (contacts[0][f] > 0 ? 1:0) | (contacts[1][f] > 0 ? 2:0)
    }

    /// Fit one support height per stance. A six-tick ramp in the preceding
    /// swing gives the controller time to meet the floor before touchdown.
    static func landings(_ contacts: [[Float]],_ clip: Clip,_ world: [Pose]) -> [[SIMD3<Float>]] {
        clip.feet.enumerated().map { side,ankle in
            var track = [SIMD3<Float>](repeating:.zero,count:world.count), i = 0
            while i < track.count {
                guard contacts[side][i] != 0 else { i += 1; continue }
                let start = i, end = clip.ends[start]
                var sum: Double = 0
                while i <= end, contacts[side][i] != 0 {
                    sum += Double(world[i].t[ankle].y)
                    i += 1
                }
                let y = Float(sum/Double(i-start))
                let steps = Float(i-1-start)
                for f in start..<i { track[f] = SIMD3(y,1,steps) }
                for gap in 1...6 {
                    let f = start-gap
                    guard f >= clip.starts[start], contacts[side][f] == 0 else { break }
                    let t = Float(7-gap)/7
                    track[f] = SIMD3(y,t*t*(3-2*t),steps)
                }
            }
            return track
        }
    }

    func cues(_ f: Int,_ step: Float,_ turn: Float) -> [nmotion_landing] {
        landings.map { side in
            let v = side[f], half = turn/2
            let radius = 0.5*step*(abs(half)<1e-10 ? v.z:sin(v.z*half)/sin(half))
            let direction = half*(v.z-1)
            return nmotion_landing(y:v.x,weight:v.y,advance_x:radius*sin(direction),advance_z:radius*cos(direction))
        }
    }

    /// A stance is reconstructed from its raw touchdown and integrated host travel.
    /// Bounded warm-up covers the six-tick hip envelope and eight-tick foot release.
    func plantPose(_ input: Pose,frame f: Int,project p: Project,model: MotionModel?,
                   poseAt: (Int) -> Pose) throws -> (pose: Pose,limited: Int,drop: Float) {
        try validatePlantChains()
        let turn = Float(p["turn"])*Float.pi/(180*60), step = Float(p["speed"])/60
        let start = max(clip.starts[f],f-22)
        var state = nmotion_support()
        var vector = [Float]()
        let budget = supportBudget
        try parentWords.withUnsafeBytes { bytes in
            var rig = nmotion()
            rig.parents = bytes.bindMemory(to:UInt8.self).baseAddress
            rig.joints = UInt32(clip.names.count)
            func projected(_ pose: Pose) throws -> [Float] {
                var result = pose.vector
                if model != nil && !fixedOffsets.isEmpty {
                    guard nmotion_support_bind(&rig,&result,fixedOffsets,fixedOffsets.count) == 1 else {
                        throw StudioError("Learned pose is incompatible with the fixed skeleton.")
                    }
                }
                return result
            }
            if start > clip.starts[f] {
                for (side,ankle) in clip.feet.enumerated() {
                    let first = contactStarts[side][start-1]
                    guard first >= 0 else { continue }
                    try Task.checkCancellation()
                    let raw = try projected(poseAt(first))
                    let ticks = start-1-first
                    let angle = turn*Float(ticks)
                    let half = turn/2
                    let radius = step * (abs(half) < 1e-10 ? Float(ticks):sin(angle/2)/sin(half))
                    let direction = turn*Float(ticks-1)/2
                    var cue = cues(first,step,turn)[side]
                    guard nmotion_support_seed(&rig,&state,Int32(side),raw,Int32(ankle),
                                               radius*sin(direction),radius*cos(direction),angle,&cue) != 0 else {
                        throw StudioError("Invalid foot plant onset.")
                    }
                }
            }
            for index in start...f {
                try Task.checkCancellation()
                vector = try projected(index == f ? input:poseAt(index))
                guard nmotion_support_step(&rig,&state,&vector,Int32(clip.feet[0]),Int32(clip.feet[1]),
                                           phase(index),0,step,turn,budget,cues(index,step,turn)) != 0 else {
                    throw StudioError("Check the controller leg chains and bone lengths.")
                }
            }
        }
        return (Pose.from(vector),state.limited.nonzeroBitCount,state.drop)
    }
}

private struct PlantMetrics {
    var slip = 0.0, lockedSlip = 0.0, step = 0.0, lockedStep = 0.0
    var maxOffset = 0.0, limited = 0, pairs = 0
    var spatialSlip = 0.0, verticalSlip = 0.0, peakDrop = 0.0, peakSlip = 0.0
    var maxBend = 0.0, lockedMaxBend = 0.0
    var peakSupportDrop: Float = 0, peakHeightError: Float = 0
    var previous: (Pose,Pose)?

    mutating func add(_ db: Database,_ f: Int,_ raw: Pose,_ corrected: Pose,_ limits: Int,
                      _ yaw: Float,_ travel: Float,_ drop: Float) {
        let now = raw.world(db.clip.parents), fixed = corrected.world(db.clip.parents)
        limited += limits
        peakDrop = max(peakDrop,Double(now.t[0].y-fixed.t[0].y))
        peakSupportDrop = max(peakSupportDrop,drop)
        for (side,foot) in db.clip.feet.enumerated() where db.contacts[side][f] > 0 {
            peakHeightError = max(peakHeightError,abs(fixed.t[foot].y-db.landings[side][f].x))
        }
        for i in now.t.indices {
            maxOffset = max(maxOffset,Double(simd_distance(now.t[i],fixed.t[i])))
        }
        if f > db.clip.starts[f], let (a,b) = previous {
            for i in now.t.indices {
                step = max(step,Double(simd_distance(a.t[i],now.t[i])))
                lockedStep = max(lockedStep,Double(simd_distance(b.t[i],fixed.t[i])))
            }
            for j in db.clip.feet {
                let k = db.clip.parents[j]
                func bend(_ pose: Pose) -> Float {
                    let hip = db.clip.parents[k]
                    let upper = simd_normalize(pose.t[k]-pose.t[hip])
                    let lower = simd_normalize(pose.t[j]-pose.t[k])
                    return acos(max(-1,min(1,simd_dot(upper,lower))))
                }
                maxBend = max(maxBend,Double(abs(bend(now)-bend(a))*180 / .pi))
                lockedMaxBend = max(lockedMaxBend,Double(abs(bend(fixed)-bend(b))*180 / .pi))
            }
            let turn = Q(angle:yaw,axis:V3(0,1,0))
            let displacement = V3(0,0,travel)
            for (side,j) in db.clip.feet.enumerated() where db.contacts[side][f-1] > 0 && db.contacts[side][f] > 0 {
                let delta = turn.act(now.t[j])+displacement-a.t[j]
                let locked = turn.act(fixed.t[j])+displacement-b.t[j]
                slip += 60*Double(hypot(delta.x,delta.z))
                lockedSlip += 60*Double(hypot(locked.x,locked.z))
                let speed = 60*Double(simd_length(locked))
                spatialSlip += speed
                verticalSlip += 60*Double(abs(locked.y))
                peakSlip = max(peakSlip,speed)
                pairs += 1
            }
        }
        previous = (now,fixed)
    }

    func report(_ key: String,into result: inout [String:Double],runtime: Bool) {
        if pairs > 0 {
            if runtime { result[key+"PlantSlipMetersPerSecond"] = slip/Double(pairs) }
            result[key+"LockedSlipMetersPerSecond"] = lockedSlip/Double(pairs)
            result[key+"LockedSpatialSlipMetersPerSecond"] = spatialSlip/Double(pairs)
            result[key+"LockedVerticalSlipMetersPerSecond"] = verticalSlip/Double(pairs)
            result[key+"LockedPeakSlipMetersPerSecond"] = peakSlip
        }
        result[key+"LockedRootDropMeters"] = peakDrop
        result[key+"SupportDescentMeters"] = Double(peakSupportDrop)
        result[key+"SupportHeightErrorMeters"] = Double(peakHeightError)
        result[key+"MaxKneeChangeDegrees"] = maxBend
        result[key+"LockedMaxKneeChangeDegrees"] = lockedMaxBend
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
            var support = nmotion_support()
            let bind = model == nil ? []:fixedOffsets
            let budget = supportBudget
            for f in 0..<count {
                try Task.checkCancellation()
                let locked = try lockedSample(frame:f,project:project,model:model)
                native.add(self,f,locked.raw.pose,locked.pose,locked.limited,yaw,travel,locked.drop)
                if f == clip.starts[f] {
                    nmotion_reset(&actor)
                    support = nmotion_support()
                }
                let x = query(frame:f,project:project)
                let request = x.indices.map { x[$0]/invSD[$0]+mean[$0] }
                var drawing = [Float](repeating:0,count:clip.names.count*7)
                let capacity = drawing.count
                guard nmotion_tick_supported(&rig,&actor,&support,request,Float(project["trajectory"]),
                                             UInt32(project["interval"]),Float(project["blend"]),
                                             Int32(clip.feet[0]),Int32(clip.feet[1]),phase(f),
                                             0,travel,yaw,budget,cues(f,travel,yaw),bind,bind.count,&drawing,capacity) != 0 else {
                    throw StudioError("Runtime controller failed.")
                }
                let values = withUnsafeBytes(of:&actor.pose) {
                    Array($0.bindMemory(to:Float.self).prefix(7*clip.names.count))
                }
                runtime.add(self,f,Pose.from(values),Pose.from(drawing),support.limited.nonzeroBitCount,yaw,travel,support.drop)
            }
        }
        native.report(key,into:&result,runtime:false)
        let runtimeKey = model == nil ? "runtimeDatabase":"runtimeLearned"
        runtime.report(runtimeKey,into:&result,runtime:true)
    }
}
