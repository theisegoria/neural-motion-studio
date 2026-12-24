import Foundation
import Testing
import simd
import CMotion
@testable import StudioKit

private typealias H = MotionHoldout

@Test func holdoutGeneratorMatchesReleaseSourcesAcrossBuilds() throws {
    // Fingerprint the source poses before features, normalization or fitting.
    // Use the two original Release runs, in train/development/test/cadence order.
    let expected = [
        "3787f297aa7c08be044c71bea2c80d17e592bab4e4d45c9a923e6e67b930200e",
        "7f91c8b5f29fb8da154eba9bd4c489bf3c6c11fef1cae94837e789541ac184ec"
    ]
    for (i,target) in [false,true].enumerated() {
        let train = try H.generated([1001,1002,1003,1004],target:target)
        var hashes = train.ids.map(\.posesSHA256)
        for seed: UInt32 in [1005,1006,2001,2002,3001,3002] {
            let step = seed == 3001 ? 18 : (seed == 3002 ? 30:24)
            hashes += try H.generated([seed],target:target,step:step).ids.map(\.posesSHA256)
        }
        #expect(RetargetBinding.hash(Data(hashes.joined(separator:"\n").utf8)) == expected[i])
    }
}

@Test func holdoutSplitRejectsEditedRelativesAndDuplicates() throws {
    let source = try H.generated([1001,1002],target:false)
    var split = H.Split(source)
    let reused = try H.generated([1001],target:false,step:30)
    #expect(throws:StudioError.self) { try split.admit(reused,against:source) }
    let duplicate = try H.generated([1002],target:false)
    let renamed = try H.Take(duplicate.db,labels:["other"],origins:["different-container"])
    #expect(throws:StudioError.self) { try split.admit(renamed,against:source) }
    #expect(throws:StudioError.self) { try split.admit(H.generated([3001],target:true),against:source) }
    let take = try H.generated([2001],target:false)
    try split.admit(take,against:source)
    #expect(throws:StudioError.self) { try split.admit(take,against:source) }
    #expect(throws:StudioError.self) { _ = try H.generated([2001,2001],target:false) }

    var p = Project()
    let original = try H.Take.read(p,tag:"train")
    var derived = H.Split(original)
    p["mirror"] = 1
    p["trimStart"] = 30
    let edit = try H.Take.read(p,tag:"new")
    #expect(throws:StudioError.self) { try derived.admit(edit,against:original) }
    #expect(throws:StudioError.self) { _ = try Engine.run(["holdout"]) }
    #expect(throws:StudioError.self) { _ = try Engine.run(["holdout","--synthetic","extra"]) }
    #expect(throws:StudioError.self) { _ = try Engine.run(["holdout","--tag-study","extra"]) }
}

@Test func holdoutChecksEverySelectedIntervalAgainstEarlierSources() throws {
    let pack = try H.generated([1001,1002],target:false)
    var project = Project()
    project.marks = [Annotation(first:0,last:383,tag:"walk",left:nil,right:nil)]
    let rows = try pack.db.selectingTag("walk",in:project)
    let selected = try H.Take(rows,labels:["a","b"],origins:["collection"])
    let train = try H.generated([1002],target:false)
    var split = H.Split(train)
    // Only the second interval duplicates a training sequence.
    #expect(throws:StudioError.self) { try split.admit(selected,against:train) }
    let independent = try H.generated([2001],target:false)
    var clean = H.Split(independent)
    let mixed = try H.Take(rows,labels:["a","b"],origins:["one","two"])
    #expect(throws:StudioError.self) { try clean.admit(mixed,against:independent) }
    try clean.admit(selected,against:independent)
    #expect(throws:StudioError.self) { try clean.admit(train,against:independent) }
}

@Test func holdoutForecastUsesFitScaleAndWrapsFacing() throws {
    let train = try H.generated([1001],target:false).db
    var path = train.mean
    path[15] = 3; path[16] = 4
    path[21] = sin(.pi/180); path[22] = -cos(.pi/180)
    let state = path.indices.map { (path[$0]-train.mean[$0])*train.invSD[$0] }
    var request = path
    request[15] = 0; request[16] = 0
    request[21] = -path[21]
    var error = H.Forecast(horizon:0)
    #expect(error.score.samples == 0 && error.score.rmsPositionMeters == nil)
    try error.record(state:state,request:request,train:train)
    #expect(abs(try #require(error.score.rmsPositionMeters) - 5) < 0.00001)
    #expect(abs(try #require(error.score.meanFacingDegrees) - 2) < 0.0001)
    request[21] = 0; request[22] = 0
    try error.record(state:state,request:request,train:train)
    #expect(error.score.samples == 2 && error.score.undefinedFacings == 1)
    #expect(abs(try #require(error.score.meanFacingDegrees) - 2) < 0.0001)
}

@Test func holdoutDriftUsesHorizontalHostMotionAndOmitsTheCut() throws {
    let take = try H.generated([1001,1002],target:false).db
    let clip = take.clip, a = Pose.from(take.vector(0)).world(clip.parents)
    var b = Pose.from(take.vector(1)).world(clip.parents)
    var drift = H.Drift()
    drift.record(take,frame:192,old:a,new:b,turn:identityQ,advance:V3(100,0,0))
    #expect(drift.score.pairs == 0 && drift.score.horizontalMPS == nil)
    let turn = gaitRotation(angle:0.4,axis:V3(0,1,0)), advance = V3(0.3,0,0.4)
    let foot = clip.feet[0]
    b.t[foot] = turn.inverse.act(a.t[foot]-advance+V3(0.01,0.9,0))
    drift.record(take,frame:1,old:a,new:b,turn:turn,advance:advance)
    #expect(drift.score.pairs == 1)
    #expect(abs(try #require(drift.score.horizontalMPS) - 0.6) < 0.0001)
    #expect(try #require(drift.score.referenceHorizontalMPS) < 0.0001)
}

@Test func holdoutLandingPlanUsesActualGaitGeometry() {
    var cue = nmotion_landing()
    for yaw in [Float(0),0.013,-0.009] {
        let dx: Float = 0.013, dz: Float = 0.022
        #expect(nmotion_plan_landing(&cue,0.05,24,0,dx,dz,yaw) == 1)
        var integral = V3.zero
        for tick in 0..<23 {
            integral += Q(angle:yaw*Float(tick),axis:V3(0,1,0)).act(V3(dx,0,dz))
        }
        #expect(abs(cue.advance_x-integral.x/2)<1e-6)
        #expect(abs(cue.advance_z-integral.z/2)<1e-6)
        #expect(cue.weight == 1 && cue.y == 0.05)
    }
    var weight: Float = 1
    for gap in 1...7 {
        #expect(nmotion_plan_landing(&cue,0,18,UInt32(gap),0,0.02,0)==1)
        #expect(cue.weight < weight)
        weight = cue.weight
    }
    #expect(weight==0)
    #expect(nmotion_plan_landing(&cue,0,0,0,0,0,0)==0)
    #expect(nmotion_plan_landing(&cue,.nan,20,0,0,0,0)==0)
    #expect(nmotion_plan_landing(&cue,0,20,0,0,0,.infinity)==0)
}

@Test func holdoutSegmentFeaturesStayInsideEachTake() throws {
    let pack = try H.generated([1001,1002,1003,1004],target:false)
    for (i,id) in pack.ids.enumerated() {
        let solo = try H.generated([UInt32(1001+i)],target:false)
        let start = i*192, end = start + 192
        #expect(id.posesSHA256 == solo.ids.first?.posesSHA256)
        #expect(Array(pack.db.features[start..<end]) == solo.db.features)
    }
}

private let full = ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"

@Test(.enabled(if:full))
func holdoutTagStudyReusesOnlyTheTestSegmentsAcrossFits() throws {
    for conditioned in [false,true] {
        let runs = try H.taggedStudy(conditioned:conditioned)
        try #require(runs.count == 2)
        #expect(runs.map(\.audit.fitFrames) == [768,384])
        #expect(runs[0].audit.databaseSHA256 != runs[1].audit.databaseSHA256)
        #expect(runs[0].takes.map(\.take.posesSHA256) == runs[1].takes.map(\.take.posesSHA256))
        #expect(runs[0].takes.map(\.take.contactsSHA256) == runs[1].takes.map(\.take.contactsSHA256))
        for run in runs {
            #expect(run.takes.compactMap(\.take.sourceFirst) == [0,112,0,160])
            #expect(run.takes.compactMap(\.take.sourceLast) == [71,183,71,231])
            for result in run.takes {
                let prediction = result.predictions
                #expect(prediction.cNearestRowDisagreements == 0)
                #expect(prediction.cMaxLearnedComponentDifference < 1e-5)
                for stream in [prediction.streamingDatabase,prediction.streamingLearned] {
                    #expect(stream.steering.map(\.ticks) == [20,40,60])
                    #expect(stream.steering.map(\.samples) == [52,32,12])
                    #expect(stream.contact.pairs > 0)
                    #expect(try #require(stream.contact.horizontalMPS).isFinite)
                }
            }
        }
    }
}

@Test(.enabled(if:full))
func holdoutMutatingATestTakeCannotChangeTheFit() throws {
    let train = try H.generated([1001,1002,1003,1004],target:false)
    let ordinary = try H.generated([2001],target:false)
    var changed = ordinary.db.clip.poses
    for f in changed.indices {
        changed[f].t[0].y += 0.17
        changed[f].q[2] = Q(angle:0.3,axis:V3(1,0,0))
    }
    let annotations = [Annotation(first:0,last:191,tag:"changed",left:false,right:true)]
    let yOnly = try Database(ordinary.db.clip.replacingPoses(changed),threshold:0.055,annotations:annotations)
    // Straight-only training has identically zero lateral features. Perturb
    // forward travel so the test changes the distance between search rows.
    for f in changed.indices { changed[f].t[0].z += 0.012*Float(f) }
    let moved = try Database(ordinary.db.clip.replacingPoses(changed),threshold:0.055,annotations:annotations)
    let altered = try H.Take(moved,labels:["modified"],origins:["2001"])
    let a = try H.run(train,rig:"test",partitions:["test"]) { _ in ordinary }
    let b = try H.run(train,rig:"test",partitions:["test"]) { _ in altered }
    #expect(a.audit == b.audit)
    #expect(a.audit.trainingRows > 0 && a.audit.augmentedRows > 0)
    #expect(a.takes[0].take.posesSHA256 != b.takes[0].take.posesSHA256)
    #expect(a.takes[0].take.contactsSHA256 != b.takes[0].take.contactsSHA256)
    let original = a.takes[0].predictions
    #expect(original.learned.meanJointMeters != b.takes[0].predictions.learned.meanJointMeters)
    #expect(original.streamingDatabase.poseSHA256 != b.takes[0].predictions.streamingDatabase.poseSHA256)
    // Changing body, height and contact labels alone must not steer a closed-loop actor.
    let fit = try H.Fit(train)
    for learned in [false,true] {
        let baseline = learned ? original.streamingLearned:original.streamingDatabase
        let replay = try H.track(fit,yOnly,learned:learned)
        #expect(replay.poseSHA256 == baseline.poseSHA256)
        #expect(replay.error.meanJointMeters > baseline.error.meanJointMeters)
    }
    // The audit is connected to the normal shipping training path.
    let plain = try MotionModel(train.db)
    #expect(train.db.pack(model:plain) == fit.learned)
    #expect(train.db.pack(model:nil) == fit.database)
    #expect(try H.Fit(H.generated([1001,1002,1003,1005],target:false)).audit != fit.audit)
}

@Test(.enabled(if:full))
func holdoutGeneratedRunsAndRealController() throws {
    for target in [false,true] {
        let run = try H.generatedRun(target:target)
        #expect(run.audit.fitFrames==768)
        #expect(run.takes.map(\.partition) == ["development","development","test","test","cadence","cadence"])
        #expect(run.takes.map(\.take.frames) == [192,192,192,192,144,240])
        #expect(run.inSample.nearest.maxJointMeters < 0.00001)
        for row in run.takes {
            let q = row.predictions
            #expect(q.learned.samples == row.take.frames)
            #expect(q.streamingLearned.error.samples == row.take.frames)
            #expect(q.streamingDatabase.error.samples == row.take.frames)
            #expect(q.nearest.meanJointMeters > 0)
            #expect(q.learned.meanJointMeters > 0)
            #expect(q.cNearestRowDisagreements == 0)
            #expect(q.cMaxLearnedComponentDifference < 1e-5)
            #expect(q.rollout60?.samples == (row.take.frames-60+9)/10)
            print("Holdout",run.rig,row.take.id,q.nearest.meanJointMeters,q.learned.meanJointMeters,
                  q.streamingDatabase.error.meanJointMeters,q.streamingLearned.error.meanJointMeters)
        }
        #expect(run.playback.count==4)
        for row in run.playback {
            #expect(row.stopped == nil)
            #expect(row.completedTicks == 360 && row.contactPairs == 345)
            if row.landing == "hostPlan" {
                let raw = try #require(run.playback.first { $0.controller == row.controller && $0.landing == "capture" })
                #expect(raw.rawAnkleMPS == row.rawAnkleMPS)
                #expect(raw.rawToeMPS == row.rawToeMPS)
                #expect(row.limitedTicks == 0)
                #expect(try #require(row.lockedAnkleMPS) < 0.005)
                #expect(try #require(row.lockedToeMPS) < 0.005)
                #expect(row.maxPlantHeightErrorM < 0.0001)
                #expect(row.maxJointCorrectionM > 0)
            }
        }
    }
}

/// Independent synthesis on both rigs. These targets never pass through
/// the retargeter, cleanup or matched controllers before comparison.
@Test(.enabled(if:full))
func holdoutCleanupAndIndependentTransferAtNewCadences() throws {
    for (seed,n) in [(UInt32(2001),24),(2002,24),(3001,18),(3002,30)] {
        let source = try H.generated([seed],target:false,step:n).db
        let target = try H.generated([seed],target:true,step:n).db
        let contacts = source.contacts, clean = source.clip
        let (transfer,report) = try Retarget.apply(clean,to:RetargetRig(target.clip),project:Project(),mask:contacts)
        let plants = try #require(report.plants)
        #expect(plants.contactPairs == 8*(n-1))
        #expect(try #require(plants.afterMetersPerSecond)<0.005)
        var positions = [Float](), hands = [Float]()
        func tallest(_ heights: [Float]) -> [Int] {
            // Identify swing tops directly from ankle height, collapsing
            // the two nearly equal central samples of an even-length step.
            var peaks = [Int](), best: Int?
            for (i,h) in heights.enumerated() {
                if h > 0.05 {
                    if best == nil || heights[best!] < h { best = i }
                } else if let top = best { peaks.append(top); best = nil }
            }
            if let top = best { peaks.append(top) }
            return peaks
        }
        let a = transfer.poses.map { $0.world(transfer.parents) }
        let b = target.clip.poses.map { $0.world(target.clip.parents) }
        for (side,foot) in transfer.feet.enumerated() {
            let predicted = tallest(a.map { $0.t[foot].y })
            let expected = tallest(b.map { $0.t[foot].y })
            try #require(predicted.count==4 && expected.count==4)
            let ratio = Float(expected[3]-expected[0])/Float(predicted[3]-predicted[0])
            #expect(abs(ratio-1)<=0.01)
            for i in a.indices where contacts[side][i] == 1 {
                positions.append(simd_distance(a[i].t[foot],b[i].t[foot]))
            }
        }
        for j in transfer.names.indices where transfer.names[j].hasSuffix("Hand") {
            for i in a.indices {
                hands.append(simd_distance(a[i].t[j]-a[i].t[0],b[i].t[j]-b[i].t[0]))
            }
        }
        hands.sort()
        try #require(hands.count == 2*clean.poses.count)
        #expect(try #require(positions.max()) <= 0.02)
        #expect(try #require(hands.last) <= 0.04)

        var state = 3127 + seed, disturbed = clean.poses
        for step in 0..<8 {
            state = 1_664_525 &* state &+ 1_013_904_223
            let drift = Float(state%5+1)*0.01*(step%2 == 0 ? 1:-1)
            for f in 0..<n { disturbed[n*step+f].t[0].z += drift*(Float(f)/Float(n-1)-0.5) }
        }
        func solve(_ clip: Clip) throws -> (clip: Clip, report: FootCleanupReport) {
            try FootCleanup.apply(clip,world:clip.poses.map { $0.world(clip.parents) },mask:contacts)
        }
        let damaged = try clean.replacingPoses(disturbed)
        let solved = try solve(damaged), original = try solve(clean)
        #expect(solved.report.unreachableFrames.isEmpty && solved.report.contactPairs == 8*(n-1))
        #expect(solved.report.maximumRootDropMeters <= 0.030001)
        let drift = try #require(solved.report.afterMetersPerSecond)
        let before = try #require(solved.report.beforeMetersPerSecond)
        #expect(drift < 0.005 && drift < before*0.1)
        let repeatClean = try solve(damaged)
        #expect(solved.clip.poses.map(\.vector) == repeatClean.clip.poses.map(\.vector))
        var length: Float = 0, changed: Float = 0, inside: Float = 0
        for i in clean.poses.indices {
            let reference = clean.poses[i].world(clean.parents)
            let fixed = solved.clip.poses[i].world(clean.parents)
            let still = original.clip.poses[i].world(clean.parents)
            for (j,p) in clean.parents.enumerated() {
                if p >= 0 {
                    length = max(length,abs(simd_distance(fixed.t[p],fixed.t[j])-simd_length(clean.poses[i].t[j])))
                }
                changed = max(changed,simd_distance(reference.t[j],still.t[j]))
                if (6..<(n-6)).contains(i%n) { inside = max(inside,simd_distance(reference.t[j],fixed.t[j])) }
            }
        }
        func maxKnee(_ clip: Clip) -> Float {
            var peak: Float = 0
            for i in 1..<clip.poses.count {
                for j in clip.feet.map({clip.parents[$0]}) {
                    let angle = clip.poses[i].q[j]*clip.poses[i-1].q[j].inverse
                    peak = max(peak,2*atan2(simd_length(angle.imag),abs(angle.real))*180 / .pi)
                }
            }
            return peak
        }
        let extra = maxKnee(solved.clip)-maxKnee(clean)
        #expect(length <= 1e-5 && inside <= 0.02 && changed <= 0.001 && extra <= 2)
        print("Holdout cleanup",seed,n,"m/s",before,drift,"bone m",length,"interior m",inside,
              "clean m",changed,"extra knee degrees",extra,"transfer foot m",positions.max()!,
              "hand p95 m",hands[(hands.count*95-1)/100])
    }
}

@Test func holdoutCLIUsesShippedModelsAndRejectsReusedRecordings() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:folder) }
    func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
    func recording(_ number: Int) throws -> String {
        var text = """
        HIERARCHY
        ROOT Root { OFFSET 0 0 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
        JOINT LeftHip { OFFSET -9 0 0 CHANNELS 3 Zrotation Xrotation Yrotation
        JOINT LeftKnee { OFFSET 0 -50 0 CHANNELS 3 Zrotation Xrotation Yrotation
        JOINT LeftFoot { OFFSET 0 -50 0 CHANNELS 3 Zrotation Xrotation Yrotation
        End Site { OFFSET 0 0 10 } } } }
        JOINT RightHip { OFFSET 9 0 0 CHANNELS 3 Zrotation Xrotation Yrotation
        JOINT RightKnee { OFFSET 0 -50 0 CHANNELS 3 Zrotation Xrotation Yrotation
        JOINT RightFoot { OFFSET 0 -50 0 CHANNELS 3 Zrotation Xrotation Yrotation
        End Site { OFFSET 0 0 10 } } } }
        }
        MOTION
        Frames: 84
        Frame Time: 0.0166666667
        """
        for tick in 0..<84 {
            let k = Float(24+(tick+number*3)%12)
            let leg = " 0 \(-k/2) 0 0 \(k) 0 0 \(-k/2) 0"
            text += "\n0 90 \(Float(tick)*(1+Float(number)*0.25)) 0 0 0"+leg+leg
        }
        let file = path("stride-\(number).bvh")
        try text.write(toFile:file,atomically:true,encoding:.utf8)
        return file
    }
    let fit = path("train.nmotionproject"), test = path("test.nmotionproject")
    let data = try recording(2)
    _ = try Engine.run(["import",recording(0),recording(1),"--out",fit])
    _ = try Engine.run(["import",data,"--out",test])
    let report = try Engine.run(["holdout",fit,test])
    #expect(!report.contains(folder.path))
    let root = try #require(JSONSerialization.jsonObject(with:Data(report.utf8)) as? [String:Any])
    #expect(root["format"] as? String == "nmotion.holdout")
    let runs = try #require(root["runs"] as? [[String:Any]])
    let audit = try #require(runs.first?["audit"] as? [String:Any])
    #expect(audit["fitFrames"] as? Int == 168)
    for (command,tag) in [("features","databaseSHA256"),("train","learnedSHA256")] {
        let url = folder.appendingPathComponent(command+".nmotion")
        _ = try Engine.run([command,fit,"--out",url.path])
        let digest = try RetargetBinding.hash(Data(contentsOf:url))
        #expect(audit[tag] as? String == digest)
    }
    let paths = [path("features.nmotion"), path("train.nmotion"), fit, test]
    let exact = try MotionHoldout.exported(paths)
    #expect(exact.databaseSHA256 == audit["databaseSHA256"] as? String)
    #expect(exact.learnedSHA256 == audit["learnedSHA256"] as? String)
    #expect(exact.takes.first?.learned.samples == 84)
    #expect(exact.takes.first?.database.samples == 84)
    let tracked = try #require(exact.takes.first)
    #expect(tracked.streamingDatabase.error.samples == 84)
    #expect(tracked.streamingLearned.error.samples == 84)
    #expect(tracked.streamingDatabase.contact.pairs == tracked.streamingLearned.contact.pairs)
    #expect(tracked.streamingLearned.maxJointStepMeters.isFinite)
    #expect(tracked.streamingLearned.meanRootHeightErrorMeters >= 0)
    #expect(tracked.databasePlaybackSeconds > 0 && tracked.learnedPlaybackSeconds > 0)
    var custom = try Project.read(Data(contentsOf: URL(fileURLWithPath: fit)))
    custom["interval"] = 4
    custom["blend"] = 0.3
    custom["footVelocity"] = 0
    custom["facing"] = 3.5
    let adjusted = path("playback.nmotionproject")
    try custom.encoded().write(to: URL(fileURLWithPath: adjusted))
    let alternate = try H.exported([paths[0], paths[1], adjusted, test])
    #expect(alternate.playback.interval == 4 && alternate.playback.halfLife == 0.3)
    #expect(alternate.playback.weights == Engine.weights(custom))
    #expect(alternate.playback.weights[6] == 0 && alternate.playback.weights[26] == 3.5)
    #expect(alternate.takes.first?.streamingDatabase.poseSHA256 != tracked.streamingDatabase.poseSHA256)
    #expect(alternate.takes.first?.streamingLearned.poseSHA256 != tracked.streamingLearned.poseSHA256)
    #expect(throws: StudioError.self) { try MotionHoldout.exported([paths[0], paths[0], fit, test]) }
    #expect(throws: StudioError.self) { try MotionHoldout.exported(paths + [test]) }
    let tampered = path("truncated.nmotion")
    try Data(contentsOf: URL(fileURLWithPath: paths[1])).dropLast().write(to: URL(fileURLWithPath: tampered))
    #expect(throws: StudioError.self) { try MotionHoldout.exported([paths[0], tampered, fit, test]) }
    let rows = try #require(runs.first?["playback"] as? [[String:Any]])
    let incomplete = rows.filter { $0["stopped"] != nil }
    #expect(root["playbackComplete"] as? Bool == incomplete.isEmpty)
    for row in incomplete {
        #expect(row["lockedAnkleMPS"] == nil && row["rawAnkleMPS"] == nil)
    }
    let reused = path("again.nmotionproject")
    _ = try Engine.run(["import",path("stride-1.bvh"),"--out",reused])
    #expect(throws:StudioError.self) { _ = try Engine.run(["holdout",fit,reused]) }

    var tagged = try Project.read(Data(contentsOf:URL(fileURLWithPath:test)))
    tagged.marks = [Annotation(first:3,last:28,tag:"Stride",left:true,right:false),
                    Annotation(first:40,last:73,tag:"stride",left:false,right:true)]
    tagged.matchTag = "stride"
    let selected = path("selected.nmotionproject")
    try tagged.encoded().write(to:URL(fileURLWithPath:selected))
    let value = try Engine.run(["holdout",fit,selected])
    let report2 = try #require(JSONSerialization.jsonObject(with:Data(value.utf8)) as? [String:Any])
    let run = try #require((report2["runs"] as? [[String:Any]])?.first)
    let frozen = try #require(run["audit"] as? [String:Any])
    #expect(frozen["learnedSHA256"] as? String == audit["learnedSHA256"] as? String)
    let takes = try #require(run["takes"] as? [[String:Any]])
    try #require(takes.count == 2)
    for (i,interval) in [(3,28),(40,73)].enumerated() {
        let frames = interval.1 - interval.0 + 1
        let identity = try #require(takes[i]["take"] as? [String:Any])
        #expect(identity["sourceFirst"] as? Int == interval.0)
        #expect(identity["sourceLast"] as? Int == interval.1)
        let prediction = try #require(takes[i]["predictions"] as? [String:Any])
        for method in ["streamingDatabase","streamingLearned"] {
            let stream = try #require(prediction[method] as? [String:Any])
            let steering = try #require(stream["steering"] as? [[String:Any]])
            #expect(steering.compactMap { $0["samples"] as? Int } == [frames-20,0,0])
            #expect(steering[1]["rmsPositionMeters"] == nil)
            let contact = try #require(stream["contact"] as? [String:Any])
            #expect(contact["pairs"] as? Int == frames-1)
        }
    }
    #expect(throws:StudioError.self) { _ = try Engine.run(["holdout",fit,test,selected]) }
}
