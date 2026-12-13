import Foundation
import Testing
import simd
import CMotion
@testable import StudioKit

@Test func controllerPlantEvaluationUsesUnchangedContacts() throws {
    for long in [false,true] {
        var p = Project()
        if long {
            p.cleanFeet = true
            let url = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Examples/LongLegs.json")
            try p.setTarget(Data(contentsOf:url),filename:"LongLegs.json")
        }
        let db = try Database(project:p)
        let model = try MotionModel(db)
        p.lockControllerFeet = true
        let stats = try JSONDecoder().decode([String:Double].self,from:Data(db.compare(p,model).utf8))
        #expect(stats["contactPairs"] == 140)
        #expect(stats["comparisonFrames"] == 360)
        for path in ["database","learned","runtimeDatabase","runtimeLearned"] {
            let baseline = try #require(stats[path+"PlantSlipMetersPerSecond"])
            let locked = try #require(stats[path+"LockedSlipMetersPerSecond"])
            let before = try #require(stats[path+"MaxStepMeters"])
            let after = try #require(stats[path+"LockedMaxStepMeters"])
            let peak = try #require(stats[path+"MaxCorrectionMeters"])
            print(long ? "LongLegs":"Switchback",path,"slip",baseline,locked,"step",before,after,"peak",peak)
            #expect(baseline > 0)
            #expect(locked < 0.2*baseline)
            #expect(locked < 0.005)
            #expect((stats[path+"LockedSpatialSlipMetersPerSecond"] ?? 1) < 0.005)
            #expect(stats[path+"LimitedFootFrames"] == 0)
            #expect(after < before+0.02)
            #expect(peak.isFinite && peak > 0)
        }
        let checked = try Database(project:p)
        #expect(db.pack(model:nil) == checked.pack(model:nil))
        #expect(db.pack(model:model) == checked.pack(model:model))
    }
}

@Test func plantSeekMatchesPortableStreamingOnSamePoses() throws {
    var project = Project()
    project["turn"] = -47
    project["speed"] = 1.35
    project.lockControllerFeet = true
    project.marks = [Annotation(first:0,last:14,tag:"",left:true,right:false),
                     Annotation(first:15,last:25,tag:"",left:false,right:false)]
    let db = try Database(project:project)
    let model = try MotionModel(db)
    let yaw = Float(project["turn"])*Float.pi/(180*60)
    var largest: Float = 0
    for net in [nil,model] {
        try db.pack(model:net).withUnsafeBytes { bytes in
            var rig = nmotion()
            let opened = nmotion_open(&rig,bytes.baseAddress,bytes.count)
            try #require(opened == 1)
            var feet = [nmotion_plant(),nmotion_plant()]
            var paired = nmotion_support()
            for f in 0..<120 {
                let raw = db.sample(frame:f,project:project,model:net)
                let (pose,match) = try db.match(frame:f,project:project,model:net)
                #expect(match == raw.source)
                // The one-leg API still leaves root, offsets and ankle
                // orientation untouched. The paired solver also places the hips.
                var vector = raw.pose.vector
                for (i,ankle) in db.clip.feet.enumerated() {
                    let status = nmotion_plant_step(&rig,&feet[i],&vector,Int32(ankle),
                                                   db.contacts[i][f] > 0 ? 1:0,0,Float(project["speed"])/60,yaw,1)
                    #expect(status > 0)
                }
                let original = raw.pose.world(db.clip.parents)
                let legacy = Pose.from(vector)
                #expect(legacy.t == raw.pose.t)
                let oldWorld = legacy.world(db.clip.parents)
                for foot in db.clip.feet {
                    #expect(abs(simd_dot(original.q[foot].vector,oldWorld.q[foot].vector)) > 0.99999)
                }
                if f == 0 || f == 24 { #expect(simd_distance(oldWorld.t[7],original.t[7]) < 1e-5) }
                vector = raw.pose.vector
                if net != nil {
                    let bound = nmotion_support_bind(&rig,&vector,db.fixedOffsets,db.fixedOffsets.count)
                    try #require(bound == 1)
                }
                let beforeY = vector[1], step = Float(project["speed"])/60
                let result = nmotion_support_step(&rig,&paired,&vector,7,11,db.phase(f),0,step,yaw,
                                                   db.supportBudget,db.cues(f,step,yaw))
                try #require(result > 0)
                #expect(pose.t.dropFirst() == db.clip.poses[0].t.dropFirst())
                #expect(beforeY-pose.t[0].y <= db.supportBudget + 1e-6)
                let a = pose.world(db.clip.parents), b = Pose.from(vector).world(db.clip.parents)
                for i in a.t.indices {
                    largest = max(largest,simd_distance(a.t[i],b.t[i]))
                    #expect(abs(simd_length(pose.q[i].vector)-1) < 1e-5)
                }
                for foot in db.clip.feet {
                    #expect(abs(simd_dot(b.q[foot].vector,a.q[foot].vector)) > 0.99999)
                }
            }
        }
    }
    print("Portable plant streaming vs seek max joint delta",largest,"m")
    #expect(largest < 0.0005)
}

@Test func controllerPlantEditingAndLimits() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:dir) }
    let source = dir.appendingPathComponent("A.nmotionproject")
    let dest = dir.appendingPathComponent("B.nmotionproject")
    let original = try Project().encoded()
    try original.write(to:source)
    _ = try Engine.run(["lock-feet",source.path,"--out",dest.path])
    var p = try Project.read(Data(contentsOf:dest))
    #expect(p.lockControllerFeet)
    let a = try Engine.run(["match",source.path,"--frame","89","--lock-feet"])
    let b = try Engine.run(["match",dest.path,"--frame","89"])
    func pose(_ string: String) throws -> [Float]? {
        try JSONDecoder().decode([String:[Float]].self,from:Data(string.utf8))["pose"]
    }
    #expect(try pose(a) == pose(b))
    #expect(try Engine.stage(p,page:2,mode:2,time:0.3).panes.count == 2)
    p.lockControllerFeet = false
    #expect(try p.encoded() == original)
    #expect(try Data(contentsOf:source) == original)
    p["leftFoot"] = 1
    p.lockControllerFeet = true
    #expect(throws:StudioError.self) { try Database(project:p).validatePlantChains() }
}

@Test func streamingPlantRejectsInvalidAndReleasesLimitedGoal() throws {
    let db = try Database(project:Project())
    try db.pack(model:nil).withUnsafeBytes { bytes in
        var rig = nmotion(), state = nmotion_plant()
        let opened = nmotion_open(&rig,bytes.baseAddress,bytes.count)
        try #require(opened == 1)
        let original = db.vector(0)
        var data = original
        let ankle = Int32(db.clip.feet[0])
        func apply(_ contact: Int32,_ travel: Float,_ ticks: UInt32) -> Int32 {
            nmotion_plant_step(&rig,&state,&data,ankle,contact,0,travel,0,ticks)
        }
        #expect(nmotion_plant_step(&rig,&state,&data,-1,1,0,0,0,1) == 0)
        #expect(apply(1,.infinity,1) == 0)
        #expect(apply(1,0,0) == 0)
        #expect(apply(1,0,1) == 1)
        #expect(data == original)
        #expect(apply(1,3,1) == 2)
        #expect(data.allSatisfy { $0.isFinite })
        #expect(data != original)
        let held = Pose.from(data), source = Pose.from(original)
        #expect(held.t == source.t)
        for f in 1...8 {
            data = original
            #expect(apply(0,0,1) == 1)
            if f == 8 { #expect(data == original) }
        }
        #expect(state.active == 0 && state.released == 0)
    }
}
