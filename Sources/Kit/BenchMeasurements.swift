import Foundation
import simd

extension StudioBench {
    /// Gates measured by this tool. `cpu` is a quick run on built-in fixtures.
    /// `long` is the synthetic holdout and confirmation study with both fits.
    static let gates = ["cpu","long"]

    /// The soak is a separate series of the `long` gate, chosen by an explicit flag.
    public static let soakUsage = "bench --gate long --soak [--out history.jsonl]"
    static let soakSeconds = 600, soakSeed = 7001

    private final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: Int?
        var value: Int? {
            get { lock.withLock { seconds } }
            set { lock.withLock { seconds = newValue } }
        }
    }
    private static let soakRequest = Request()

    /// The command line entry. `--soak` is taken here. Everything else is the shared implementation.
    public static func command(_ arguments: [String]) throws -> String {
        var args = arguments
        guard let flag = args.firstIndex(of:"--soak") else { return try run(args) }
        args.remove(at:flag)
        guard args.first != "report", !args.contains("--soak"), let gate = args.firstIndex(of:"--gate"),
              args.indices.contains(gate+1), args[gate+1] == "long" else { throw StudioError(soakUsage) }
        soakRequest.value = soakSeconds
        defer { soakRequest.value = nil }
        return try run(args)
    }

    static func measure(_ gate: String) throws -> ([BenchMetric],Int) {
        switch gate {
        case "cpu": return (try quick(),441)
        case "long":
            if let seconds = soakRequest.value { return (try soak(seconds:seconds),soakSeed) }
            return (try study(),1001)
        default: throw StudioError("Available benchmark gates for this build: \(gates.joined(separator:", ")).")
        }
    }

    private static func unit(_ name: String) -> String {
        name.hasSuffix("Bytes") ? "bytes" : name.hasSuffix("Degrees") ? "deg" :
            name.hasSuffix("MicrosecondsPerFrame") ? "µs/frame" : name.hasSuffix("PerSecond") ? "m/s" : "m"
    }

    private static func quick() throws -> [BenchMetric] {
        var rows = [BenchMetric]()
        let p = Project()
        let db = try Database(project:p)
        func scores(_ project: Project,_ model: MotionModel) throws -> [String:Double] {
            try JSONDecoder().decode([String:Double].self,from:Data(db.compare(project,model).utf8))
        }
        let stats = try scores(p,MotionModel(db))
        for name in stats.keys.sorted() {
            if name == "comparisonFrames" || name == "heldOutFrames" || name == "contactPairs" { continue }
            rows.append(BenchMetric("motion."+name,stats[name]!,unit(name)))
        }

        // The optional conditioned fit on the same database. Database rows would repeat.
        var chosen = p
        chosen.conditionedFit = true
        let conditioned = try scores(chosen,MotionModel(db,conditioned:true))
        for name in conditioned.keys.sorted() where name.hasPrefix("learned") || name.hasPrefix("heldOutPose") {
            rows.append(BenchMetric("motion.conditioned."+name,conditioned[name]!,unit(name)))
        }

        // Source cleanup on the turning sample. The plan bounds planted drift at 0.5 cm/s.
        var cleaned = p
        cleaned.cleanFeet = true
        if let report = try Database(project:cleaned).cleanup {
            if let before = report.beforeMetersPerSecond, let after = report.afterMetersPerSecond {
                rows.append(BenchMetric("motion.cleanup.beforeMetersPerSecond",before,"m/s"))
                rows.append(BenchMetric("motion.cleanup.afterMetersPerSecond",after,"m/s",threshold:0.005))
            }
            rows.append(BenchMetric("motion.cleanup.rootDropMeters",report.maximumRootDropMeters,"m"))
            rows.append(BenchMetric("motion.cleanup.supportAdjustmentMeters",report.maximumSupportAdjustmentMeters,"m"))
            rows.append(BenchMetric("motion.cleanup.unreachableFrames",Double(report.unreachableFrames.count),"frames"))
        }

        // Each target is synthesized independently at the same phase and seed, then compared
        // with the transfer. Bounds: planted 2 cm, drift 0.5 cm/s, root-relative hands 4 cm.
        let (source,mask) = try referenceStride(spine:5,legs:1,arms:1,fingers:true)
        for (label,spine,legs,arms) in [("spine5Legs120Arms120",5,Float(1.2),Float(1.2)),("spine3Legs120Arms80",3,1.2,0.8),
                                        ("spine5Legs100Arms80",5,1,0.8)] {
            let (expected,_) = try referenceStride(spine:spine,legs:legs,arms:arms,fingers:false)
            let (output,report) = try Retarget.apply(source,to:RetargetRig(expected),project:Project(),mask:mask)
            var hands = [Float](), planted: Float = 0
            for i in output.poses.indices {
                let a = output.poses[i].world(output.parents), b = expected.poses[i].world(expected.parents)
                for (side,j) in expected.feet.enumerated() where mask[side][i] > 0 {
                    planted = max(planted,simd_distance(a.t[j],b.t[j]))
                }
                for j in expected.names.indices where expected.names[j].hasSuffix("Hand") {
                    hands.append(simd_distance(a.t[j]-a.t[0],b.t[j]-b.t[0]))
                }
            }
            hands.sort()
            let id = "motion.retarget."+label
            rows.append(BenchMetric(id+".plantedMaxMeters",Double(planted),"m",threshold:0.02))
            if let drift = report.plants?.afterMetersPerSecond {
                rows.append(BenchMetric(id+".driftMetersPerSecond",drift,"m/s",threshold:0.005))
            }
            rows.append(BenchMetric(id+".handP95Meters",Double(hands[hands.count*95/100]),"m"))
            rows.append(BenchMetric(id+".handMaxMeters",Double(hands[hands.count-1]),"m",threshold:0.04))
        }

        // Tagged recovery from each procedural start, through the portable reader.
        var getups = p
        getups.demoGetups = true
        let packed = try Database(project:getups).pack(model:nil)
        for (kind,name) in RecoveryRun.kinds.enumerated().dropFirst() {
            let run = try RecoveryRun.execute(packed,start:.pose(kind))
            rows.append(BenchMetric("motion.recovery.\(name).secondsUntilNormal",run.report.secondsUntilNormal,"s"))
        }
        return rows
    }

    /// Mean joint distances by rig, study, partition and fit. Fit seeds 1001–1004.
    private static func study() throws -> [BenchMetric] {
        var rows = [BenchMetric]()
        for target in [false,true] {
            for confirmation in [false,true] {
                let runs = try [false,true].map {
                    try MotionHoldout.generatedRun(target:target,conditioned:$0,confirmation:confirmation)
                }
                let prefix = "motion.holdout.\(target ? "spine3":"spine5").\(confirmation ? "confirmation":"synthetic")."
                var partitions = [String]()
                for take in runs[0].takes where !partitions.contains(take.partition) { partitions.append(take.partition) }
                for partition in partitions {
                    func mean(_ run: MotionHoldout.Run,_ value: (MotionHoldout.Prediction) -> Double?) -> Double? {
                        let values = run.takes.filter { $0.partition == partition }.compactMap { value($0.predictions) }
                        return values.isEmpty ? nil : values.reduce(0,+)/Double(values.count)
                    }
                    func add(_ name: String,_ value: Double?) {
                        if let value { rows.append(BenchMetric(prefix+partition+"."+name,value,"m")) }
                    }
                    add("nearestMeters",mean(runs[0]) { $0.nearest.meanJointMeters })
                    add("streamingDatabaseMeters",mean(runs[0]) { $0.streamingDatabase.error.meanJointMeters })
                    for (run,fit) in zip(runs,["original","conditioned"]) {
                        add(fit+".learnedMeters",mean(run) { $0.learned.meanJointMeters })
                        add(fit+".rollout60Meters",mean(run) { $0.rollout60?.meanJointMeters })
                        add(fit+".streamingLearnedMeters",mean(run) { $0.streamingLearned.error.meanJointMeters })
                    }
                }
                for (run,fit) in zip(runs,["original","conditioned"]) {
                    let complete = run.playback.filter { $0.completedTicks == 360 }.count
                    rows.append(BenchMetric(prefix+fit+".playbackCompleted",Double(complete),"runs",better:"higher",threshold:4))
                }
            }
        }
        return rows
    }
}
