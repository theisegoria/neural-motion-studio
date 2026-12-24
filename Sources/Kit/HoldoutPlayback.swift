import Foundation
import simd
internal import CMotion

extension MotionHoldout {
    /// The C runtime takes playback settings from its host. The binary stores the fit.
    struct PlaybackSettings: Encodable {
        let interval: UInt32
        let halfLife: Float
        let weights: [Float]

        init(_ project: Project = Project()) {
            interval = UInt32(max(1, min(30, project["interval"])))
            halfLife = Float(project["blend"])
            weights = Engine.weights(project)
        }
    }

    struct Tracking: Encodable {
        let error: Score
        let poseSHA256: String
        let steering: [Steering]
        let contact: Contact
        let maxJointStepMeters: Double
        let meanRootHeightErrorMeters: Double
        var support: SupportScore?
    }

    struct Steering: Encodable {
        let ticks, samples, undefinedFacings: Int
        let rmsPositionMeters, meanFacingDegrees: Double?
    }

    /// Both runtime paths express their predicted path in the fit's standardised
    /// feature space. Compare only complete horizons on the observed clock.
    struct Forecast {
        let horizon: Int
        var count = 0, undefined = 0
        var square = 0.0, angle = 0.0

        mutating func record(state: [Float], request: [Float], train: Database) throws {
            let x = 15 + 2*horizon, h = x+6
            func feature(_ j: Int) -> Double {
                Double(state[j])/Double(train.invSD[j]) + Double(train.mean[j])
            }
            let dx = feature(x)-Double(request[x]), dz = feature(x+1)-Double(request[x+1])
            let a = feature(h), b = feature(h+1)
            let c = Double(request[h]), d = Double(request[h+1])
            guard dx.isFinite, dz.isFinite, a.isFinite, b.isFinite, c.isFinite, d.isFinite else {
                throw StudioError("The controller returned a nonfinite steering feature.")
            }
            square += dx*dx + dz*dz
            count += 1
            if a*a+b*b <= 1e-12 || c*c+d*d <= 1e-12 { undefined += 1 }
            else { angle += abs(atan2(a*d-b*c,a*c+b*d)) }
        }

        var ticks: Int { (horizon+1)*20 }
        var score: Steering {
            .init(ticks:ticks,samples:count,undefinedFacings:undefined,
                  rmsPositionMeters:count == 0 ? nil:sqrt(square/Double(count)),
                  meanFacingDegrees:count == undefined ? nil:angle*180/(.pi*Double(count-undefined)))
        }
    }

    struct Contact: Encodable {
        let pairs: Int
        let horizontalMPS, referenceHorizontalMPS: Double?
    }

    /// Contact annotations select scoring windows only. The host supplies the
    /// horizontal root transform, while the actor supplies the blended pose.
    struct Drift {
        var pairs = 0
        var distance = 0.0, reference = 0.0

        mutating func record(_ observed: Database, frame: Int, old: Pose, new: Pose,
                             turn: Q, advance: V3) {
            let clip = observed.clip
            guard frame > clip.starts[frame] else { return }
            for (side,j) in clip.feet.enumerated() where
                observed.contacts[side][frame-1] == 1 && observed.contacts[side][frame] == 1 {
                let motion = advance + turn.act(new.t[j]) - old.t[j]
                let target = clip.poses[frame].world(clip.parents).t[j] -
                    clip.poses[frame-1].world(clip.parents).t[j]
                distance += hypot(Double(motion.x),Double(motion.z))
                reference += hypot(Double(target.x),Double(target.z))
                pairs += 1
            }
        }

        var score: Contact {
            .init(pairs:pairs,horizontalMPS:pairs == 0 ? nil:60*distance/Double(pairs),
                  referenceHorizontalMPS:pairs == 0 ? nil:60*reference/Double(pairs))
        }
    }

    /// Causal body features in the previous actor's facing frame. At
    /// startup the caller passes the fit pose twice and a zero transform.
    static func body(_ feet: [Int],_ raw: Pose,_ previous: Pose,
                             _ turn: Q,_ advance: V3) -> [Float] {
        var x = [Float]()
        func add(_ p: V3) { x.append(contentsOf:[p.x,p.y,p.z]) }
        for foot in feet { add(raw.t[foot]-raw.t[0]) }
        for j in feet + [0] {
            add((raw.t[j]-turn.inverse.act(previous.t[j]-advance))*60)
        }
        return x
    }

    /// Follow the observed horizontal path as a host request. The recording's
    /// body features and vertical trajectory are never fed into the actor.
    static func track(_ fit: Fit,_ observed: Database,learned: Bool,
                      clock: StanceClock? = nil,guide: Data? = nil) throws -> Tracking {
        try track(learned ? fit.learned : fit.database, train: fit.train.db, observed: observed,
                  learned: learned, limit: 3600, clock: clock, guide: guide)
    }

    /// Streaming validation uses the exact supplied controller. Test poses
    /// supply host travel and score the output, never the next body query.
    static func track(_ bytes: Data, train: Database, observed: Database, learned: Bool, limit: Int,
                      settings: PlaybackSettings = .init(),
                      clock: StanceClock? = nil, guide: Data? = nil) throws -> Tracking {
        let clip = observed.clip, width = 7*clip.names.count
        let initial = Pose.from(train.vector(0)).world(clip.parents)
        let forward = V3(0,0,1)
        func heading(_ frame: Int) -> Q {
            let z = clip.poses[frame].q[0].act(forward)
            return Q(angle:atan2(z.x,z.z),axis:V3(0,1,0))
        }
        var history = Data(), stats = Errors(), drift = Drift()
        var tracker = clock.map { SupportTracker(train,clock:$0,learned:learned) }
        var forecasts = (0..<3).map { Forecast(horizon:$0) }
        var largestStep: Float = 0, heightError = 0.0
        try bytes.withUnsafeBytes { ptr in
            var rig = nmotion(), actor = nmotion_controller()
            guard nmotion_open(&rig,ptr.baseAddress,ptr.count)==1 else { throw StudioError("Invalid NMOT.") }
            var profile = nmotion_stance_guide()
            if let guide {
                guard clock != nil, guide.withUnsafeBytes({ nmotion_stance_open(&profile,&rig,$0.baseAddress,$0.count) }) == 1 else {
                    throw StudioError("The stance guide does not match this controller.")
                }
            }
            var prior = initial, raw = initial
            var advance = V3.zero, turn = identityQ
            for f in clip.poses.indices.prefix(limit) {
                try Task.checkCancellation()
                if f == clip.starts[f] {
                    nmotion_reset(&actor)
                    prior = initial; raw = initial; advance = .zero; turn = identityQ
                }
                var request = body(clip.feet,raw,prior,turn,advance) + observed.features[f][15..<27]
                if let clock, guide != nil {
                    let stance = clock.phase(f)
                    let status = nmotion_stance_query(&profile,&request,stance.mask,UInt32(stance.age),UInt32(clock.ticks))
                    guard status == 1 else { throw StudioError("The test clock has no corresponding support interval.") }
                }
                guard nmotion_tick_weighted(&rig, &actor, request, settings.weights,
                                            settings.interval, settings.halfLife) == 1 else {
                    throw StudioError("Invalid trajectory-following output.")
                }
                let state = learned ? withUnsafeBytes(of:&actor.state) {
                    Array($0.bindMemory(to:Float.self).prefix(27))
                } : train.standardized[Int(actor.row)]
                for k in forecasts.indices where f + forecasts[k].ticks <= clip.ends[f] {
                    try forecasts[k].record(state:state,request:request,train:train)
                }
                let value = withUnsafeBytes(of:&actor.pose) { Array($0.bindMemory(to:Float.self).prefix(width)) }
                if f > clip.starts[f] {
                    let old = heading(f-1).inverse
                    advance = old.act(clip.poses[f].t[0]-clip.poses[f-1].t[0])
                    advance.y = 0
                    turn = old * heading(f)
                }
                prior = raw
                let pose = Pose.from(value)
                raw = pose.world(clip.parents)
                if f > clip.starts[f] {
                    for joint in raw.t.indices {
                        let delta = advance + turn.act(raw.t[joint]) - prior.t[joint]
                        largestStep = max(largestStep, simd_length(delta))
                    }
                }
                heightError += abs(Double(raw.t[0].y - clip.poses[f].t[0].y))
                drift.record(observed,frame:f,old:prior,new:raw,turn:turn,advance:advance)
                history.floats(value)
                let target = Pose.from(observed.vector(f)).world(clip.parents)
                try stats.record(pose,target,parents:clip.parents,frame:f)
                try tracker?.record(&rig,observed:observed,frame:f,request:request,
                                    pose:value,raw:raw,target:target,turn:turn,advance:advance)
            }
        }
        guard let score = stats.score() else { throw StudioError("No tracking samples.") }
        return .init(error:score,poseSHA256:RetargetBinding.hash(history),
                     steering:forecasts.map(\.score),contact:drift.score,
                     maxJointStepMeters:Double(largestStep),meanRootHeightErrorMeters:heightError/Double(score.samples),
                     support:tracker?.score)
    }

    struct Playback: Encodable {
        let controller, landing: String
        let completedTicks, contactPairs, limitedTicks: Int
        let rawAnkleMPS, lockedAnkleMPS, rawToeMPS, lockedToeMPS: Double?
        let maxJointCorrectionM, maxRootDropM, maxFloorPenetrationM, maxPlantHeightErrorM: Float
        let rawMaxKneeStepDegrees, lockedMaxKneeStepDegrees: Float
        let rawMaxJointStepM, lockedMaxJointStepM: Float
        let stopped: String?
    }

    /// Exercise both actor paths without a single held-out feature. Only the
    /// steering request, fixed stance clock and fit rig are available here.
    static func playback(_ fit: Fit) throws -> [Playback] {
        let db = fit.train.db
        try db.validatePlantChains()
        var results = [Playback]()
        for learned in [false,true] {
            let bytes = learned ? fit.learned:fit.database
            for planned in [false,true] {
                let trial = try bytes.withUnsafeBytes { data -> Playback in
                    var rig = nmotion()
                    guard nmotion_open(&rig,data.baseAddress,data.count)==1 else { throw StudioError("Invalid NMOT.") }
                    return try play(&rig,db:db,learned:learned,planned:planned)
                }
                results.append(trial)
            }
        }
        return results
    }

    private static func play(_ rig: inout nmotion, db: Database, learned: Bool, planned: Bool) throws -> Playback {
        let parents = db.clip.parents, feet = db.clip.feet
        let fixed = learned ? db.fixedOffsets:[]
        let count = 7*parents.count
        var actor = nmotion_controller(), baseline = nmotion_controller(), support = nmotion_support()
        var origin = V3.zero, facing = identityQ
        var raw = Pose.from(db.vector(0)).world(parents)
        var previous = raw, locked = raw
        let marker = V3(0,0,0.15), advance = V3(0,0,1.2/60)
        let budget = db.supportBudget
        var turn = identityQ
        var pairs = 0, limited = 0, completed = 0
        var ankle = 0.0, toe = 0.0, lockedAnkle = 0.0, lockedToe = 0.0
        var offset: Float = 0, penetration: Float = 0, heightError: Float = 0, drop: Float = 0
        var step: Float = 0, fixedStep: Float = 0, knee: Float = 0, fixedKnee: Float = 0
        var stopped: String?
        let floor = feet.indices.map { i in
            let heights = db.landings[i].filter { $0.y == 1 }.map(\.x)
            return heights.isEmpty ? raw.t[feet[i]].y : heights.reduce(0,+)/Float(heights.count)
        }
        func bend(_ p: Pose, _ foot: Int) -> Float {
            let k = parents[foot], hip = parents[k]
            let a = simd_normalize(p.t[k]-p.t[hip]), b = simd_normalize(p.t[foot]-p.t[k])
            return acos(min(1,max(-1,simd_dot(a,b)))) * (180 / .pi)
        }
        for f in 0..<360 {
            try Task.checkCancellation()
            let yaw = Float([28,-37,0][f/120]) * .pi / (180*60)
            // Last visible *raw* body and a backward difference. No future
            // reference velocities or poses enter the query.
            var x = body(feet,raw,previous,turn,f == 0 ? .zero:advance)
            for ticks in [20,40,60] {
                let half = yaw * Float(ticks) / 2, distance = advance.z * Float(ticks)
                x += [distance*sin(half),distance*cos(half)]
            }
            for ticks in [20,40,60] { x += [sin(yaw*Float(ticks)),cos(yaw*Float(ticks))] }
            guard nmotion_tick(&rig,&baseline,x,0.9,10,2.5) == 1 else {
                stopped = "Invalid raw controller output"; break
            }
            let side = f/24%2, age = f%24
            let cues: [nmotion_landing] = try feet.indices.map { i in
                var cue = nmotion_landing()
                guard nmotion_plan_landing(&cue,floor[i],24,UInt32(i == side ? 0:24-age),
                                           advance.x,advance.z,yaw) == 1 else {
                    throw StudioError("Invalid host gait plan.")
                }
                return cue
            }
            var drawing = [Float](repeating:0,count:count)
            let status = cues.withUnsafeBufferPointer { ptr in
                nmotion_tick_supported(&rig,&actor,&support,x,0.9,10,2.5,Int32(feet[0]),Int32(feet[1]),
                    1<<side,advance.x,advance.z,yaw,budget,planned ? ptr.baseAddress:nil,fixed,fixed.count,&drawing,count)
            }
            guard status > 0 else { stopped = "Invalid support or incompatible learned skeleton"; break }
            guard withUnsafeBytes(of:&actor.pose,{ a in
                withUnsafeBytes(of:&baseline.pose) { b in memcmp(a.baseAddress!,b.baseAddress!,count*4) == 0 }
            }) else { throw StudioError("Plant processing changed the raw controller.") }
            let next = Pose.from(withUnsafeBytes(of:&actor.pose) {
                Array($0.bindMemory(to:Float.self).prefix(count))
            }).world(parents)
            let corrected = Pose.from(drawing).world(parents)
            let oldOrigin = origin, oldFacing = facing
            turn = Q(angle:yaw,axis:V3(0,1,0))
            origin += facing.act(advance)
            facing = (facing*turn).normalized
            let foot = feet[side]
            func distance(_ a: Pose,_ b: Pose,_ tip: V3) -> Double {
                let before = oldOrigin+oldFacing.act(a.t[foot]+a.q[foot].act(tip))
                let after = origin+facing.act(b.t[foot]+b.q[foot].act(tip))
                return Double(simd_distance(before,after))
            }
            if age > 0 {
                ankle += distance(raw,next,.zero)
                toe += distance(raw,next,marker)
                lockedAnkle += distance(locked,corrected,.zero)
                lockedToe += distance(locked,corrected,marker)
                pairs += 1
            }
            if f > 0 {
                for j in feet {
                    knee = max(knee,abs(bend(raw,j)-bend(next,j)))
                    fixedKnee = max(fixedKnee,abs(bend(locked,j)-bend(corrected,j)))
                }
            }
            for j in parents.indices {
                offset = max(offset,simd_distance(next.t[j],corrected.t[j]))
                if f > 0 {
                    step = max(step,simd_distance(raw.t[j],next.t[j]))
                    fixedStep = max(fixedStep,simd_distance(locked.t[j],corrected.t[j]))
                }
            }
            drop = max(drop,next.t[0].y-corrected.t[0].y)
            let residual = floor[side]-corrected.t[foot].y
            heightError = max(heightError,abs(residual))
            penetration = max(penetration,residual)
            if status == 2 { limited += 1 }
            previous = raw; raw = next; locked = corrected
            completed += 1
        }
        func speed(_ d: Double) -> Double? { pairs == 345 ? 60*d/Double(pairs):nil }
        return Playback(controller:learned ? "learned":"database",landing:planned ? "hostPlan":"capture",
                        completedTicks:completed,contactPairs:pairs,limitedTicks:limited,
                        rawAnkleMPS:speed(ankle),lockedAnkleMPS:speed(lockedAnkle),
                        rawToeMPS:speed(toe),lockedToeMPS:speed(lockedToe),
                        maxJointCorrectionM:offset,maxRootDropM:drop,maxFloorPenetrationM:penetration,
                        maxPlantHeightErrorM:heightError,rawMaxKneeStepDegrees:knee,lockedMaxKneeStepDegrees:fixedKnee,
                        rawMaxJointStepM:step,lockedMaxJointStepM:fixedStep,stopped:stopped)
    }
}
