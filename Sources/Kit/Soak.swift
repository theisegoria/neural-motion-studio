import Foundation
import simd
internal import CMotion

/// Long procedural runs: minutes of generated walking through preparation, the derived
/// store and both runtime controllers. Nothing here reads a recording.
enum Soak {
    /// One continuous walk of at least `seconds`, joined from successive seeded strides.
    static func walk(seconds: Int, target: Bool, seed: UInt32 = 7001) throws -> Clip {
        guard (1...1200).contains(seconds) else { throw StudioError("A soak take lasts 1–1200 seconds.") }
        var poses = [Pose](), template: Clip?
        var origin = V3.zero, piece = seed
        while poses.count < seconds*60 {
            let (stride,_) = try referenceStride(spine:target ? 3:5,legs:target ? 1.2:1,arms:target ? 0.8:1,
                                                 fingers:!target,seed:piece)
            for var pose in stride.poses {
                pose.t[0] += origin
                poses.append(pose)
            }
            origin.z = poses[poses.count-1].t[0].z
            template = stride
            piece &+= 1
        }
        guard let template else { throw StudioError("Empty soak take.") }
        return try Clip(names:template.names,parents:template.parents,poses:Array(poses.prefix(seconds*60)))
    }

    /// The walk as an imported glTF take, with optional cleanup and a longer-legged target.
    static func project(seconds: Int, clean: Bool, retarget: Bool) throws -> Project {
        let clip = try walk(seconds:seconds,target:false)
        var rest = Pose(t:clip.poses[0].t,q:Array(repeating:identityQ,count:clip.names.count))
        rest.t[0] = .zero
        var p = Project()
        p.name = "Soak"
        p.input = try GLTF.encode(names:clip.names,parents:clip.parents,rest:rest,poses:clip.poses)
        p.inputName = "soak-\(seconds)s.glb"
        p.cleanFeet = clean
        if retarget {
            let (target,_) = try referenceStride(spine:3,legs:1.2,arms:0.8,fingers:false)
            try p.setTarget(RetargetRig(target).encoded(),filename:"Soak.json")
        }
        return p
    }

    /// Non-finite values and the largest departure of a rotation from unit length in
    /// packed poses: XYZ then XYZW for each joint.
    static func health(_ values: [Float]) -> (nonFinite: Int, unitError: Float) {
        var bad = 0, unit: Float = 0
        for value in values where !value.isFinite { bad += 1 }
        for j in stride(from:0,to:values.count-6,by:7) {
            let length = simd_length(SIMD4<Float>(values[j+3],values[j+4],values[j+5],values[j+6]))
            if length.isFinite { unit = max(unit,abs(length-1)) }
        }
        return (bad,unit)
    }

    struct StoreTiming {
        let frames, joints, bytes, mismatched, nonFinite: Int
        let importMS, freshMS, writeMS, restoredMS: Double
        let unitError: Float
        let cleanup: FootCleanupReport?
        let retarget: RetargetReport?
    }

    /// Fresh against restored preparation of one project. Each time is the fastest of
    /// `repeats` runs, which other work on the machine disturbs least.
    /// `importMS` is the part both paths share: decoding the take and labelling contacts.
    static func store(_ project: Project, in directory: URL, repeats: Int = 3) throws -> StoreTiming {
        let clock = ContinuousClock()
        func milliseconds(_ body: () throws -> Void) rethrows -> Double {
            let runs = try (0..<max(1,repeats)).map { _ in try clock.measure(body) }.sorted()
            let d = runs[0].components
            return Double(d.seconds)*1000+Double(d.attoseconds)/1e15
        }
        var base = project
        base.cleanFeet = false
        base.removeTarget()
        let importMS = try milliseconds { _ = try Database.prepare(base) }
        var fresh: Database.Prepared?
        let freshMS = try milliseconds { fresh = try Database.prepare(project) }
        guard let fresh else { throw StudioError("Soak preparation produced nothing.") }
        var index: DerivedStore.Index?
        let writeMS = try milliseconds { index = try DerivedStore.write(project,prepared:fresh,to:directory) }
        var restored: Database.Prepared?
        let restoredMS = try milliseconds { restored = try Database.prepare(project,derived:directory) }
        guard let restored, restored.store == .restored, let index else {
            throw StudioError("The soak store did not restore.")
        }
        var mismatched = 0, nonFinite = 0, unit: Float = 0
        for (a,b) in zip(fresh.clip.poses,restored.clip.poses) {
            let values = a.vector
            for (x,y) in zip(values,b.vector) where x != y { mismatched += 1 }
            let check = health(values)
            nonFinite += check.nonFinite
            unit = max(unit,check.unitError)
        }
        if fresh.clip.poses.count != restored.clip.poses.count { mismatched += 1 }
        return StoreTiming(frames:fresh.clip.poses.count,joints:fresh.clip.names.count,
                           bytes:index.files.reduce(0) { $0+$1.bytes },mismatched:mismatched,nonFinite:nonFinite,
                           importMS:importMS,freshMS:freshMS,writeMS:writeMS,restoredMS:restoredMS,
                           unitError:unit,cleanup:fresh.cleanup,retarget:fresh.report)
    }

    struct Run {
        let controller: String
        let ticks, completed, nonFinite, limited: Int
        let unitError, boneError, rootDrift, jointStep: Float
        /// Planted ankle speed over the run, its first window and its last window.
        let slip, firstSlip, lastSlip: Double
        let poses: Data
        let stopped: String?
    }

    /// Steer one controller for `ticks` at 60 Hz with a host gait clock and landing plan.
    /// The yaw request changes every two seconds and repeats after 16 s. Drift compares the
    /// first and the last 64 s, four whole repeats each, so both windows see the same
    /// requests. Slip is measured in the actor's frame, so distance travelled does not
    /// enter the rounding.
    static func play(_ fit: MotionHoldout.Fit, learned: Bool, ticks: Int) throws -> Run {
        let db = fit.train.db
        try db.validatePlantChains()
        let parents = db.clip.parents, feet = db.clip.feet
        let fixed = learned ? db.fixedOffsets:[]
        let count = 7*parents.count
        let bind = db.clip.poses[0].t.map { simd_length($0) }
        let schedule: [Float] = [28,-37,0,45,-45,10,0,-20]
        let advance = V3(0,0,1.2/60), budget = db.supportBudget
        let period = 120*schedule.count
        let window = ticks/4 >= period ? min(4,ticks/4/period)*period : max(1,ticks/4)
        var raw = Pose.from(db.vector(0)).world(parents)
        var previous = raw, locked = raw
        let floor = feet.indices.map { i in
            let heights = db.landings[i].filter { $0.y == 1 }.map(\.x)
            return heights.isEmpty ? raw.t[feet[i]].y : heights.reduce(0,+)/Float(heights.count)
        }
        var turn = identityQ
        var completed = 0, nonFinite = 0, limited = 0
        var unit: Float = 0, bone: Float = 0, step: Float = 0
        var heights = [Float](), slips = [Float]()
        heights.reserveCapacity(ticks); slips.reserveCapacity(ticks)
        var history = Data(), stopped: String?
        history.reserveCapacity(ticks*count*4)
        let bytes = learned ? fit.learned:fit.database
        try bytes.withUnsafeBytes { data in
            var rig = nmotion(), actor = nmotion_controller(), support = nmotion_support()
            guard nmotion_open(&rig,data.baseAddress,data.count) == 1 else { throw StudioError("Invalid NMOT.") }
            for f in 0..<ticks {
                if f.isMultiple(of:64) { try Task.checkCancellation() }
                let yaw = schedule[f/120%schedule.count] * .pi / (180*60)
                var x = MotionHoldout.body(feet,raw,previous,turn,f == 0 ? .zero:advance)
                for horizon in [20,40,60] {
                    let half = yaw*Float(horizon)/2, distance = advance.z*Float(horizon)
                    x += [distance*sin(half),distance*cos(half)]
                }
                for horizon in [20,40,60] { x += [sin(yaw*Float(horizon)),cos(yaw*Float(horizon))] }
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
                        1<<side,advance.x,advance.z,yaw,budget,ptr.baseAddress,fixed,fixed.count,&drawing,count)
                }
                guard status > 0 else { stopped = "The controller rejected tick \(f)."; break }
                let pose = withUnsafeBytes(of:&actor.pose) { Array($0.bindMemory(to:Float.self).prefix(count)) }
                let checks = [health(pose),health(drawing)]
                let bad = checks[0].nonFinite+checks[1].nonFinite
                nonFinite += bad
                unit = max(unit,checks[0].unitError,checks[1].unitError)
                history.floats(drawing)
                guard bad == 0 else { stopped = "Non-finite pose at tick \(f)."; break }
                let local = Pose.from(drawing)
                for j in parents.indices.dropFirst() { bone = max(bone,abs(simd_length(local.t[j])-bind[j])) }
                let next = Pose.from(pose).world(parents), corrected = local.world(parents)
                turn = Q(angle:yaw,axis:V3(0,1,0))
                if age > 0 {
                    let foot = feet[side]
                    slips.append(simd_distance(locked.t[foot],advance+turn.act(corrected.t[foot]))*60)
                }
                if f > 0 {
                    for j in parents.indices {
                        step = max(step,simd_distance(locked.t[j],advance+turn.act(corrected.t[j])))
                    }
                }
                heights.append(corrected.t[0].y)
                if status == 2 { limited += 1 }
                previous = raw; raw = next; locked = corrected
                completed += 1
            }
        }
        func mean(_ values: ArraySlice<Float>) -> Double {
            values.isEmpty ? 0 : values.reduce(0.0) { $0+Double($1) }/Double(values.count)
        }
        let span = min(window,heights.count), stance = min(window*23/24,slips.count)
        return Run(controller:learned ? "learned":"database",ticks:ticks,completed:completed,nonFinite:nonFinite,
                   limited:limited,unitError:unit,boneError:bone,
                   rootDrift:Float(abs(mean(heights.suffix(span))-mean(heights.prefix(span)))),jointStep:step,
                   slip:mean(slips[...]),firstSlip:mean(slips.prefix(stance)),lastSlip:mean(slips.suffix(stance)),
                   poses:history,stopped:stopped)
    }
}

extension StudioBench {
    /// Thresholds of the soak gate. A breach is flagged without history.
    enum SoakLimit {
        static let unitError = 1e-4
        static let boneMeters = 1e-4
        static let rootDriftMeters = 0.005
        static let slipMetersPerSecond = 0.005
        static let slipDriftMetersPerSecond = 0.0005
        static let plantedDriftMetersPerSecond = 0.005
    }

    /// `seconds` of generated walking through cleanup, retargeting and the derived store,
    /// then the same time of steered playback on each controller.
    static func soak(seconds: Int, repeats: Int = 7) throws -> [BenchMetric] {
        var rows = [BenchMetric]()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("soak-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:scratch) }
        // Preparation and the store at a fifth, a half and all of the duration. Health
        // checks use the longest take. Each time is the fastest of seven runs.
        for (label,clean,retarget) in [("clean",true,false),("retarget",false,true),("cleanRetarget",true,true)] {
            for part in [5,2,1] {
                try Task.checkCancellation()
                let length = max(2,seconds/part)
                let directory = scratch.appendingPathComponent("\(label)-\(length)")
                let timing = try Soak.store(Soak.project(seconds:length,clean:clean,retarget:retarget),in:directory,repeats:repeats)
                try? FileManager.default.removeItem(at:directory)
                let store = "motion.soak.store.\(label).\(length)s"
                rows.append(BenchMetric(store+".importMilliseconds",timing.importMS,"ms"))
                rows.append(BenchMetric(store+".freshMilliseconds",timing.freshMS,"ms"))
                rows.append(BenchMetric(store+".restoredMilliseconds",timing.restoredMS,"ms"))
                rows.append(BenchMetric(store+".writeMilliseconds",timing.writeMS,"ms"))
                rows.append(BenchMetric(store+".bytes",Double(timing.bytes),"bytes"))
                guard part == 1 else { continue }
                let id = "motion.soak.prepare."+label
                rows.append(BenchMetric(id+".frames",Double(timing.frames),"frames",better:"higher",threshold:Double(seconds*60)))
                rows.append(BenchMetric(id+".nonFiniteValues",Double(timing.nonFinite),"values",threshold:0))
                rows.append(BenchMetric(id+".quaternionNormError",Double(timing.unitError),"1",threshold:SoakLimit.unitError))
                rows.append(BenchMetric(id+".restoredMismatchedValues",Double(timing.mismatched),"values",threshold:0))
                if let after = timing.cleanup?.afterMetersPerSecond {
                    rows.append(BenchMetric(id+".cleanupDriftMetersPerSecond",after,"m/s",threshold:SoakLimit.plantedDriftMetersPerSecond))
                }
                if let after = timing.retarget?.plants?.afterMetersPerSecond {
                    rows.append(BenchMetric(id+".retargetDriftMetersPerSecond",after,"m/s",threshold:SoakLimit.plantedDriftMetersPerSecond))
                }
            }
        }
        let fit = try MotionHoldout.Fit(MotionHoldout.generated([1001,1002,1003,1004],target:false))
        for learned in [false,true] {
            try Task.checkCancellation()
            let run = try Soak.play(fit,learned:learned,ticks:seconds*60)
            let id = "motion.soak."+run.controller
            rows.append(BenchMetric(id+".completedTicks",Double(run.completed),"ticks",better:"higher",threshold:Double(run.ticks)))
            rows.append(BenchMetric(id+".nonFiniteValues",Double(run.nonFinite),"values",threshold:0))
            rows.append(BenchMetric(id+".quaternionNormError",Double(run.unitError),"1",threshold:SoakLimit.unitError))
            rows.append(BenchMetric(id+".boneLengthErrorMeters",Double(run.boneError),"m",threshold:SoakLimit.boneMeters))
            rows.append(BenchMetric(id+".rootHeightDriftMeters",Double(run.rootDrift),"m",threshold:SoakLimit.rootDriftMeters))
            rows.append(BenchMetric(id+".plantSlipMetersPerSecond",run.slip,"m/s",threshold:SoakLimit.slipMetersPerSecond))
            rows.append(BenchMetric(id+".plantSlipDriftMetersPerSecond",abs(run.lastSlip-run.firstSlip),"m/s",
                                    threshold:SoakLimit.slipDriftMetersPerSecond))
            rows.append(BenchMetric(id+".maxJointStepMeters",Double(run.jointStep),"m"))
            rows.append(BenchMetric(id+".limitedTicks",Double(run.limited),"ticks"))
            rows.append(.bytes(id+".poseBytes",run.poses))
        }
        return rows
    }
}
