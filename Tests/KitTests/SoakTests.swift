import Foundation
import Testing
import simd
@testable import StudioKit

private let full = ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"

@Test func soakWalkIsOneContinuousTake() throws {
    let clip = try Soak.walk(seconds:8,target:false)
    #expect(clip.poses.count == 480 && clip.segments == [480])
    // Root travel never reverses and never jumps where two generated strides join.
    for (a,b) in zip(clip.poses,clip.poses.dropFirst()) {
        let step = b.t[0].z-a.t[0].z
        #expect(step >= 0 && step < 0.05)
    }
    #expect(try Soak.walk(seconds:8,target:false).poses.map(\.vector) == clip.poses.map(\.vector))
    #expect(try Soak.walk(seconds:8,target:true).names.count == 17)
    #expect(throws:StudioError.self) { try Soak.walk(seconds:0,target:false) }

    // The health check counts what a drifting or broken run would produce.
    let sound = clip.poses[100].vector
    #expect(Soak.health(sound).nonFinite == 0 && Soak.health(sound).unitError < 1e-6)
    var broken = sound
    broken[2] = .nan; broken[7*3+4] = .infinity
    #expect(Soak.health(broken).nonFinite == 2)
    var stretched = sound
    for k in 3...6 { stretched[7*5+k] *= 1.01 }
    #expect(abs(Soak.health(stretched).unitError-0.01) < 1e-4)
}

@Test func soakStepsRunOnAShortTake() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soak-test-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    let timing = try Soak.store(Soak.project(seconds:6,clean:true,retarget:true),in:dir,repeats:1)
    #expect(timing.frames == 360 && timing.joints == 17 && timing.mismatched == 0 && timing.nonFinite == 0)
    #expect(timing.unitError < 1e-5 && timing.bytes > 360*(20+17)*16)
    #expect(timing.cleanup?.afterMetersPerSecond != nil && timing.retarget?.plants?.afterMetersPerSecond != nil)
    #expect(timing.importMS > 0 && timing.freshMS > 0 && timing.writeMS > 0 && timing.restoredMS > 0)

    let fit = try MotionHoldout.Fit(MotionHoldout.generated([1001,1002,1003,1004],target:false))
    for learned in [false,true] {
        let run = try Soak.play(fit,learned:learned,ticks:480)
        #expect(run.completed == 480 && run.stopped == nil && run.nonFinite == 0)
        #expect(run.unitError < 1e-5 && run.boneError < 1e-5 && run.slip < 0.005)
        #expect(run.poses.count == 480*20*7*4)
        // The run is deterministic.
        #expect(try Soak.play(fit,learned:learned,ticks:480).poses == run.poses)
    }
}

@Test(.enabled(if:full)) func soakGateHoldsItsBoundsOnAShortRun() throws {
    // 64 s is the shortest run whose drift windows cover whole repeats of the steering.
    let rows = try StudioBench.soak(seconds:64,repeats:1)
    let values = Dictionary(uniqueKeysWithValues:rows.map { ($0.name,$0) })
    #expect(values.count == rows.count && rows.count == 81)
    #expect(rows.allSatisfy { $0.value.isFinite && $0.name.hasPrefix("motion.soak.") && !$0.unit.isEmpty })
    for controller in ["database","learned"] {
        for name in ["completedTicks","nonFiniteValues","quaternionNormError","boneLengthErrorMeters",
                     "rootHeightDriftMeters","plantSlipMetersPerSecond","plantSlipDriftMetersPerSecond"] {
            #expect(values["motion.soak.\(controller).\(name)"]?.threshold != nil,"\(controller) \(name)")
        }
        #expect(values["motion.soak.\(controller).completedTicks"]?.value == 3840)
        #expect(values["motion.soak.\(controller).poseBytes"]?.hash?.count == 64)
    }
    for stage in ["clean","retarget","cleanRetarget"] {
        #expect(values["motion.soak.prepare.\(stage).frames"]?.value == 3840)
        #expect(values["motion.soak.prepare.\(stage).restoredMismatchedValues"]?.value == 0)
        for length in [12,32,64] {
            for name in ["importMilliseconds","freshMilliseconds","restoredMilliseconds","writeMilliseconds","bytes"] {
                #expect((values["motion.soak.store.\(stage).\(length)s.\(name)"]?.value ?? 0) > 0,"\(stage) \(length) \(name)")
            }
        }
    }
    #expect(values["motion.soak.prepare.clean.retargetDriftMetersPerSecond"] == nil)
    #expect(values["motion.soak.prepare.cleanRetarget.retargetDriftMetersPerSecond"] != nil)
    // Every bound holds, in the direction the record states.
    let bounded = rows.filter { $0.threshold != nil }
    #expect(bounded.count == 30)
    for row in bounded {
        #expect(row.better == "higher" ? row.value >= row.threshold! : row.value <= row.threshold!,"\(row.name) \(row.value)")
    }
}

@Test func soakNeedsItsFlagAndTheLongGate() throws {
    #expect(StudioBench.soakUsage == "bench --gate long --soak [--out history.jsonl]")
    #expect(throws:StudioError.self) { try StudioBench.command(["--soak"]) }
    #expect(throws:StudioError.self) { try StudioBench.command(["--gate","cpu","--soak"]) }
    #expect(throws:StudioError.self) { try StudioBench.command(["--gate","long","--soak","--soak"]) }
    #expect(throws:StudioError.self) { try StudioBench.command(["report","history.jsonl","--soak","--out","board"]) }
    // Other arguments reach the shared implementation unchanged.
    #expect(throws:StudioError.self) { try StudioBench.command(["--gate","guess"]) }
}

@Test(.enabled(if:full)) func soakGateRecordsTenMinutes() throws {
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("soak-"+UUID().uuidString+".jsonl")
    defer { try? FileManager.default.removeItem(at:out) }
    #expect(try StudioBench.command(["--gate","long","--soak","--out",out.path]).hasPrefix("81 records"))
    let records = try StudioBench.read(Data(contentsOf:out))
    #expect(records.count == 81 && records.allSatisfy { $0.gate == "long" && $0.seed == StudioBench.soakSeed })
    for record in records {
        #expect(StudioBench.status(record,history:[]) != "regression","\(record.metric) \(record.value)")
    }
    let ticks = records.first { $0.metric == "motion.soak.learned.completedTicks" }
    #expect(ticks?.value == 36_000)
}

@Test func nestedLongBenchmarksKeepIndependentMeasurements() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let outer = folder.appendingPathComponent("soak.jsonl")
    let inner = folder.appendingPathComponent("holdout.jsonl")
    _ = try StudioBench.run(["--gate", "long", "--out", outer.path]) { outerGate in
        #expect(outerGate == "long")
        _ = try StudioBench.run(["--gate", "long", "--out", inner.path]) { innerGate in
            #expect(innerGate == "long")
            return ([BenchMetric("motion.holdout.example", 2, "m")], 1001)
        }
        return ([BenchMetric("motion.soak.example", 1, "m")], StudioBench.soakSeed)
    }
    let soak = try StudioBench.read(Data(contentsOf: outer))
    let holdout = try StudioBench.read(Data(contentsOf: inner))
    #expect(soak.map(\.seed) == [7001] && soak.map(\.metric) == ["motion.soak.example"])
    #expect(holdout.map(\.seed) == [1001] && holdout.map(\.metric) == ["motion.holdout.example"])
}
