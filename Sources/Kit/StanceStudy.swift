import Foundation
import simd
internal import CMotion

extension MotionHoldout {
    /// An external gait clock, independent of measured ankle positions and
    /// contact labels. The two deliberately wrong clocks are controls.
    struct StanceClock: Encodable {
        typealias Timing = StanceSummary.Timing
        let timing: Timing
        let ticks, origin: Int

        init(_ timing: Timing, ticks: Int, first: Int) {
            self.timing = timing
            self.ticks = timing == .restart24 ? 24 : ticks
            origin = timing == .restart24 ? 0 : first + (timing == .threeTicksAhead ? 3 : 0)
        }

        func phase(_ frame: Int) -> (mask: UInt32, age: Int) {
            let t = frame+origin
            return (1 << ((t/ticks)%2),t%ticks)
        }
    }

    struct SupportScore: Encodable {
        let completedTicks, limitedTicks: Int
        let error: Score?
        let contact: Contact?
        let maxJointCorrectionM, maxRootDropM, rawMaxJointStepM, lockedMaxJointStepM: Float
        let largestLockedStepFrame: Int
        let stopped: String?
    }

    /// Reconstruct the displayed pose on a separate buffer. Planned contacts
    /// never feed back into the actor or change the measured scoring windows.
    struct SupportTracker {
        let clock: StanceClock
        let floor, bind: [Float]
        let budget: Float
        private var support = nmotion_support()
        private var previous: (raw: Pose, locked: Pose)?
        private var stats = Errors(), drift = Drift()
        private var limited = 0
        private var correction: Float = 0, drop: Float = 0, step: Float = 0, lockedStep: Float = 0
        private var lastTravel: Float = 0, lastYaw: Float = 0
        private var largestStepFrame = 0
        private var stopped: String?

        init(_ db: Database, clock: StanceClock, learned: Bool) {
            self.clock = clock
            bind = learned ? db.fixedOffsets : []
            budget = db.supportBudget
            floor = db.landings.map { track in
                let heights = track.filter { $0.y == 1 }.map(\.x)
                return heights.reduce(0,+)/Float(max(1,heights.count))
            }
        }

        mutating func record(_ rig: inout nmotion, observed: Database, frame f: Int, request: [Float],
                             pose: [Float], raw: Pose, target: Pose, turn: Q, advance: V3) throws {
            guard stopped == nil else { return }
            let clip = observed.clip
            if f == clip.starts[f] {
                support = nmotion_support()
                previous = nil
                lastTravel = 0
                lastYaw = 0
            }
            // Use only the host's requested XZ route and turn. Its first
            // forecast is 20 ticks ahead or clamped to the interval end.
            let horizon = Float(min(20,clip.ends[f]-f))
            if horizon > 0 {
                lastYaw = atan2(request[21],request[22])/horizon
                lastTravel = hypot(request[15],request[16])/horizon
            }
            // A missing final forecast does not request an instantaneous stop.
            let stance = clock.phase(f)
            var cues = [nmotion_landing](repeating:nmotion_landing(),count:2)
            for side in 0...1 {
                let active = stance.mask == 1<<side
                let age = active && previous == nil ? stance.age : 0
                let gap = active ? 0 : clock.ticks-stance.age
                guard nmotion_plan_stance(&cues[side],floor[side],UInt32(clock.ticks),UInt32(age),UInt32(gap),
                                         0,lastTravel,lastYaw) == 1 else {
                    throw StudioError("Invalid host landing plan.")
                }
            }
            var drawing = pose
            if !bind.isEmpty, nmotion_support_bind(&rig,&drawing,bind,bind.count) == 0 {
                stopped = "Incompatible rigid bind"
                return
            }
            let direction = turn.act(V3(0,0,1))
            let status = nmotion_support_step(&rig,&support,&drawing,Int32(clip.feet[0]),Int32(clip.feet[1]),
                stance.mask,advance.x,advance.z,atan2(direction.x,direction.z),budget,cues)
            guard status > 0 else { stopped = "Invalid support solve"; return }
            if status == 2 { limited += 1 }
            let locked = Pose.from(drawing)
            try stats.record(locked,target,parents:clip.parents,frame:f)
            let world = locked.world(clip.parents)
            if let previous {
                drift.record(observed,frame:f,old:previous.locked,new:world,turn:turn,advance:advance)
                for j in clip.parents.indices {
                    step = max(step,simd_distance(previous.raw.t[j],raw.t[j]))
                    let move = simd_distance(previous.locked.t[j],world.t[j])
                    if move > lockedStep { lockedStep = move; largestStepFrame = f }
                }
            }
            for j in clip.parents.indices {
                correction = max(correction,simd_distance(raw.t[j],world.t[j]))
            }
            drop = max(drop,raw.t[0].y-world.t[0].y)
            previous = (raw,world)
        }

        var score: SupportScore {
            .init(completedTicks:stats.count,limitedTicks:limited,error:stopped == nil ? stats.score():nil,
                  contact:stopped == nil ? drift.score:nil,maxJointCorrectionM:correction,maxRootDropM:drop,
                  rawMaxJointStepM:step,lockedMaxJointStepM:lockedStep,
                  largestLockedStepFrame:largestStepFrame,stopped:stopped)
        }
    }

    struct StancePair: Encodable {
        let take: Identity
        let controller: String
        let clock: StanceClock
        let baseline, guided: Tracking
    }

    struct StanceRun: Encodable {
        let selection: StanceSummary.Selection
        let training: [Identity]
        let audit: Audit
        let guideSHA256: String
        let guideBytes: Int
        let intervals: [Int]
        let pairs: [StancePair]
    }

    struct StanceReport: Encodable {
        let format = "nmotion.stance"
        let version = 1
        let runs: [StanceRun]
    }

    static func stanceStudy(conditioned: Bool) throws -> StanceReport {
        let tagged = try taggedTraining()
        let other = try generated([1001,1002,1003,1004],target:true)
        let names: [StanceSummary.Selection] = [.mixed,.turns,.otherRig]
        var runs = [StanceRun]()
        for (index,train) in (tagged+[other]).enumerated() {
            // Freeze both controllers and their guide before loading a test.
            let fit = try Fit(train,conditioned:conditioned)
            let data = try train.db.guideFile()
            var split = Split(train), pairs = [StancePair]()
            for i in 0..<2 {
                let take: Take, ticks: Int
                if index == 2 {
                    // A second skeleton and two unseen cadences, trained on
                    // straight walks alone. Evaluate the entire turn.
                    ticks = i == 0 ? 18:30
                    take = try turning(UInt32(7301+i),target:true,step:ticks)
                } else {
                    (take,ticks) = try taggedTest(i)
                }
                try split.admit(take,against:train)
                for (part,identity) in take.ids.enumerated() {
                    let db = try take.interval(part)
                    for learned in [false,true] {
                        for timing in StanceClock.Timing.allCases {
                            let clock = StanceClock(timing,ticks:ticks,first:identity.sourceFirst ?? 0)
                            let base = try track(fit,db,learned:learned,clock:clock)
                            let guided = try track(fit,db,learned:learned,clock:clock,guide:data)
                            pairs.append(.init(take:identity,controller:learned ? "learned":"database",
                                               clock:clock,baseline:base,guided:guided))
                        }
                    }
                }
            }
            runs.append(.init(selection:names[index],training:train.ids,audit:fit.audit,
                              guideSHA256:RetargetBinding.hash(data),guideBytes:data.count,
                              intervals:train.db.stanceGuide.spans,pairs:pairs))
        }
        return StanceReport(runs:runs)
    }
}
