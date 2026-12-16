import CMotion
import Foundation
import Testing
import simd
@testable import StudioKit

@Test func stanceGuideAveragesIntervalsWithoutBridgingCuts() {
    let features = [Float(0),2,10,12,14,16].map { Array(repeating:$0,count:27) }
    let one = [Float](repeating:1,count:6), zero = [Float](repeating:0,count:6)
    let ends = [1,1,5,5,5,5]
    let guide = StanceGuide(features:features,contacts:[one,zero],ends:ends)
    #expect(guide.spans == [2,0])
    // Each phase sample averages one value from each span, irrespective of length.
    for age in 0...4 {
        var x = [Float](repeating:-1,count:27)
        #expect(guide.apply(to:&x,contacts:1,age:age,ticks:5))
        #expect(x.prefix(15).allSatisfy { $0 == Float(5+age) })
        #expect(x.suffix(12).allSatisfy { $0 == -1 })
    }
    let source = features[0]
    var query = source
    for mask in [UInt32(0),2,3,4] {
        #expect(!guide.apply(to:&query,contacts:mask,age:1,ticks:2))
    }
    for (age,duration) in [(-1,5),(0,0),(0,1),(2,2),(1,3601)] {
        #expect(!guide.apply(to:&query,contacts:1,age:age,ticks:duration))
    }
    #expect(query == source)
    #expect(!StanceGuide(features:features,contacts:[one,one],ends:ends).available)
    #expect(!StanceGuide(features:features,contacts:[[1,0,1,0,0,1],zero],ends:ends).available)
}

@Test func stanceGuideMatchesBothNMOTReadersAndKeepsSteering() throws {
    let db = try MotionHoldout.generated([1001,1002],target:false).db
    let model = try MotionModel(db,conditioned:true)
    let bytes = try db.guideFile()
    #expect(bytes.count == 2088)
    #expect(db.stanceGuide.spans == [8,8])
    let other = try MotionHoldout.generated([2001,2002],target:false).db.guideFile()
    for controller in [db.pack(model:nil),db.pack(model:model)] {
        try controller.withUnsafeBytes { data in
            var m = nmotion(), guide = nmotion_stance_guide()
            try #require(nmotion_open(&m,data.baseAddress,data.count) == 1)
            func open(_ encoded: Data) -> Int32 {
                encoded.withUnsafeBytes { nmotion_stance_open(&guide,&m,$0.baseAddress,$0.count) }
            }
            try #require(open(bytes) == 1)
            #expect(open(other) == 0)
            #expect(open(bytes.dropLast()) == 0)
            #expect(open(bytes+Data([0])) == 0)
            for i in [0,4,8,12,16,20,24,32,40,1428,2080] {
                var changed = bytes
                changed[i] ^= 1
                #expect(open(changed) == 0)
            }
            // Even a valid checksum must not admit a non-finite sample.
            var invalid = bytes.dropLast(8)
            invalid.replaceSubrange(40..<44,with:[0,0,128,127])
            let hash = StanceGuide.fingerprint(invalid)
            invalid.integer(Int(hash & 0xffffffff))
            invalid.integer(Int(hash >> 32))
            #expect(open(invalid) == 0)
            // Failed opens leave the current profile valid.
            let source = db.features[42]
            for side in [UInt32(1),2] {
                for ticks in [2,17,23,29,60,3600] {
                    for age in [0,1,ticks/2,ticks-1] {
                        var swift = source, portable = source
                        #expect(db.stanceGuide.apply(to:&swift,contacts:side,age:age,ticks:ticks))
                        #expect(nmotion_stance_query(&guide,&portable,side,UInt32(age),UInt32(ticks)) == 1)
                        #expect(zip(swift,portable).allSatisfy { abs($0-$1) < 1e-6 })
                        #expect(portable.suffix(12) == source.suffix(12))
                    }
                }
            }
            var query = source
            #expect(nmotion_stance_query(&guide,&query,0,0,0) == 2)
            #expect(nmotion_stance_query(&guide,&query,3,0,0) == 2)
            #expect(nmotion_stance_query(&guide,&query,2,0,1) == 2)
            #expect(nmotion_stance_query(&guide,&query,4,0,1) == 0)
            #expect(nmotion_stance_query(&guide,&query,1,23,23) == 0)
            #expect(nmotion_stance_query(&guide,&query,1,0,3601) == 0)
            #expect(query == source)
        }
    }
    var masks = db.contacts
    masks[0][0] = 0
    let edited = Database(db.clip,threshold:0,mask:masks).pack(model:nil)
    try edited.withUnsafeBytes { data in
        var m = nmotion(), guide = nmotion_stance_guide()
        try #require(nmotion_open(&m,data.baseAddress,data.count) == 1)
        #expect(bytes.withUnsafeBytes { nmotion_stance_open(&guide,&m,$0.baseAddress,$0.count) } == 0)
    }
}

@Test func stanceGuideResumesAnExistingPlantInTheCurrentFrame() {
    let delta = V3(0.012,0,0.021)
    for yaw in [Float(0),0.017,-0.015] {
        var positions = [V3.zero]
        for i in 0..<23 {
            let q = Q(angle:Float(i)*yaw,axis:V3(0,1,0))
            positions.append(positions[i]+q.act(delta))
        }
        var cue = nmotion_landing()
        for age in [0,3,12,22,23] {
            #expect(nmotion_plan_stance(&cue,0.05,24,UInt32(age),0,delta.x,delta.z,yaw) == 1)
            let yawNow = Q(angle:Float(age)*yaw,axis:V3(0,1,0))
            let anchor = positions[age]+yawNow.act(V3(cue.advance_x,0,cue.advance_z))
            #expect(simd_distance(anchor,positions[23]/2) < 1e-6)
            #expect(cue.weight == 1 && cue.y == 0.05)
        }
        #expect(nmotion_plan_stance(&cue,0,24,3,1,0,0,yaw) == 0)
        #expect(nmotion_plan_stance(&cue,0,24,24,0,0,0,yaw) == 0)
        #expect(nmotion_plan_stance(&cue,0,24,1,0,.nan,0,yaw) == 0)
    }
}

@Test func stanceGuideIsOptionalAndExportIsIndependentOfPlayback() throws {
    var p = Project()
    let original = try p.encoded()
    let db = try Database(project:p)
    let expected = try db.guideFile()
    #expect(!p.guideStance)
    p.guideStance = true
    #expect(try Project.read(p.encoded()).guideStance)
    let changed = try Database(project:p)
    #expect(changed.pack(model:nil) == db.pack(model:nil))
    #expect(try changed.guideFile() == expected)
    var noGuide = p
    noGuide.guideStance = false
    #expect(try noGuide.encoded() == original)
    #expect(db.features.indices.contains { db.query(frame:$0,project:p) != db.query(frame:$0,project:noGuide) })
    for frame in db.features.indices {
        #expect(db.query(frame:frame,project:p).suffix(12) == db.query(frame:frame,project:noGuide).suffix(12))
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let source = folder.appendingPathComponent("Original.nmotionproject")
    let ui = folder.appendingPathComponent("Editor.nmguide")
    let cli = folder.appendingPathComponent("CLI.nmguide")
    try original.write(to:source)
    try Engine.exportChoice(p,name:"StanceGuide",to:ui,source:source)
    _ = try Engine.run(["stance-guide",source.path,"--out",cli.path])
    #expect(try Data(contentsOf:ui) == expected)
    #expect(try Data(contentsOf:cli) == expected)
    #expect(throws:Error.self) { try Engine.run(["stance-guide",source.path,"--out",source.path]) }
    #expect(throws:StudioError.self) { try Engine.exportChoice(p,name:"StanceGuide",to:source,source:source) }
    #expect(try Data(contentsOf:source) == original)
    p.values["guideStance"] = 2
    #expect(throws:StudioError.self) { try Project.read(p.encoded()) }
    let empty = Database(db.clip,threshold:0,mask:db.contacts.map { $0.map { _ in 0 } })
    #expect(throws:StudioError.self) { try empty.guideFile() }
}

@Test(.enabled(if:ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"))
func stanceGuideComparisonKeepsTheUnguidedControls() throws {
    var p = Project()
    p.conditionedFit = true
    let db = try Database(project:p)
    let model = try MotionModel(db,conditioned:true)
    func metrics(_ p: Project) throws -> [String:Double] {
        let bytes = try db.compare(p,model)
        return try JSONDecoder().decode([String:Double].self,from:Data(bytes.utf8))
    }
    let before = try metrics(p)
    #expect(before["guideStance"] == nil)
    p.guideStance = true
    let after = try metrics(p)
    #expect(after["guideStance"] == 1 && after["guideEligibleFrames"] == 153)
    #expect(after["contactPairs"] == before["contactPairs"])
    for key in ["database","learned"] {
        let control = try #require(before[key+"PlantSlipMetersPerSecond"])
        #expect(after[key+"UnguidedSlipMetersPerSecond"] == control)
    }
    let stage = try Engine.stage(p,page:2,mode:0,time:0.23)
    #expect(stage.metrics.contains { $0.0 == "Stance intervals" && $0.1 == "13" })
}

@Test(.enabled(if:ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"))
func stanceGuideScoringDoesNotSteerTheActor() throws {
    let train = try MotionHoldout.generated([1001,1002],target:false)
    let fit = try MotionHoldout.Fit(train,conditioned:true)
    let data = try train.db.guideFile()
    let test = try MotionHoldout.turning(6201,target:false,step:23).db
    let clock = MotionHoldout.StanceClock(.scheduled,ticks:23,first:0)
    var altered = test.clip.poses
    for i in altered.indices {
        altered[i].t[0].y += 0.27
        altered[i].q[2] = Q(angle:-0.1,axis:V3(1,0,0))
    }
    let cut = try test.clip.replacingPoses(altered)
    let unmarked = Database(cut,threshold:0,mask:test.contacts.map { $0.map { _ in 0 } })
    for learned in [false,true] {
        let a = try MotionHoldout.track(fit,test,learned:learned,clock:clock,guide:data)
        let b = try MotionHoldout.track(fit,unmarked,learned:learned,clock:clock,guide:data)
        #expect(a.poseSHA256 == b.poseSHA256)
        #expect(a.error.meanJointMeters != b.error.meanJointMeters)
        #expect(a.contact.pairs > 0 && b.contact.pairs == 0)
        #expect(a.support?.maxJointCorrectionM == b.support?.maxJointCorrectionM)
        #expect(b.support?.contact?.horizontalMPS == nil)
    }
}

@Test(.enabled(if:ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"))
func stanceGuideSummaryKeepsAllPairedObservations() throws {
    let study = try StanceSummary(conditioned:true)
    #expect(study.comparisons.count == 18)
    let json = try Engine.run(["holdout","--stance-study","--conditioned"])
    #expect(study.json == Data(json.utf8))
    let group = try #require(study.comparisons.first { $0.selection == .turns && $0.timing == .scheduled && $0.learned })
    #expect(group.guided.frames == 288 && group.guided.pairs == 274 && group.guided.forecasts == 48)
    #expect(group.guided.rawAnkleCMPerS < group.baseline.rawAnkleCMPerS)
    #expect(group.guided.rawPoseMM < group.baseline.rawPoseMM)
    #expect(group.guided.correctionMM < group.baseline.correctionMM)
    let rows = try Engine.run(["holdout","--stance-study","--csv"]).split(separator:"\n")
    #expect(rows.count == 55)
    #expect(rows.filter { $0.hasPrefix("database,") }.count == 18)
    #expect(rows.filter { $0.contains(",restart24,") }.count == 18)
    #expect(rows.allSatisfy { $0.split(separator:",").count == 18 })
    #expect(throws:StudioError.self) { try Engine.run(["holdout","--stance-study","--csv","--conditioned"]) }
}

@Test(.enabled(if:ProcessInfo.processInfo.environment["MOTION_HOLDOUT_FULL"] == "1"))
func stanceGuideStudyKeepsCutsClocksAndSupportCosts() throws {
    let report = try MotionHoldout.stanceStudy(conditioned:true)
    #expect(report.runs.map(\.selection) == [.mixed,.turns,.otherRig])
    #expect(report.runs.map { $0.pairs.count } == [24,24,12])
    for run in report.runs {
        #expect(run.guideBytes == 2088)
        for pair in run.pairs {
            let base = pair.baseline, guided = pair.guided
            #expect(base.contact.pairs == guided.contact.pairs)
            #expect(base.contact.referenceHorizontalMPS == guided.contact.referenceHorizontalMPS)
            for row in [base,guided] {
                let lock = try #require(row.support)
                #expect(lock.completedTicks == pair.take.frames && lock.stopped == nil)
                #expect(lock.error?.samples == pair.take.frames)
                #expect(lock.contact?.pairs == row.contact.pairs)
                #expect(lock.maxJointCorrectionM.isFinite && lock.lockedMaxJointStepM.isFinite)
                if pair.clock.timing == .scheduled {
                    #expect(try #require(lock.contact?.horizontalMPS) < 0.0001)
                }
            }
        }
        let pairs = run.pairs.filter { $0.controller == "learned" && $0.clock.timing == .scheduled }
        #expect(pairs.reduce(0.0) { $0+$1.guided.error.meanJointMeters } < pairs.reduce(0.0) { $0+$1.baseline.error.meanJointMeters })
        let speeds = try pairs.map { pair in
            (try #require(pair.baseline.contact.horizontalMPS),try #require(pair.guided.contact.horizontalMPS))
        }
        #expect(speeds.reduce(0.0) { $0+$1.1 } < speeds.reduce(0.0) { $0+$1.0 })
        let scheduled = pairs.map(\.baseline.poseSHA256)
        let wrong = run.pairs.filter { $0.controller == "learned" && $0.clock.timing == .restart24 }
        #expect(wrong.map(\.baseline.poseSHA256) == scheduled)
        #expect(wrong.map(\.guided.poseSHA256) != pairs.map(\.guided.poseSHA256))
    }
}
