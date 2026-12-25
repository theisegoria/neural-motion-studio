import Foundation
import Testing
import simd
import CMotion
@testable import StudioKit

private func plantRig(_ legs: Float,clean: Bool) throws -> Project {
    var project = Project()
    project.cleanFeet = clean
    if legs == 1 { return project }
    let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples/LongLegs.json")
    var target = try JSONDecoder().decode(RetargetRig.self,from:Data(contentsOf:path))
    for i in target.joints.indices {
        let name = target.joints[i].name
        if name.hasSuffix("Shin") || name.hasSuffix("Foot") { target.joints[i].offset *= legs / 1.2 }
    }
    try project.setTarget(JSONEncoder().encode(target),filename:"Fixture.json")
    return project
}

@Test func turningPlantsPreserveContactLabelsAndSupportHeights() throws {
    let detector = try Database(project:Project())
    for legs: Float in [1,1.2,0.8] {
        let p = try plantRig(legs,clean:legs == 1)
        let db = try Database(project:p)
        let result = try #require(db.cleanup ?? db.retarget?.plants)
        #expect(db.contacts == detector.contacts)
        #expect(result.contactPairs == 140 && result.intervals == 13)
        #expect(result.maximumRootDropMeters <= 0.030001)
        #expect(result.unreachableFrames.isEmpty)
        #expect(result.maximumPlantResidualMeters < 1e-5)
        let measured = try #require(result.afterSpatialMetersPerSecond)
        #expect(measured < 0.005)
        var sum: Float = 0, count = 0, peak: Float = 0
        let worlds = db.clip.poses.map { $0.world(db.clip.parents) }
        for f in 1..<worlds.count {
            for (i,a) in db.clip.feet.enumerated() where db.contacts[i][f] == 1 && db.contacts[i][f-1] == 1 {
                let delta = simd_distance(worlds[f-1].t[a],worlds[f].t[a])
                peak = max(peak,delta)
                sum += delta; count += 1
            }
        }
        #expect(count == result.contactPairs)
        #expect(abs(measured-Double(sum*60/Float(count))) < 1e-8)
        #expect(peak < 1e-5)
        print("Source support",legs,"spatial m/s",measured,"peak frame m",peak,
              "ankle height adjustment m",result.maximumSupportAdjustmentMeters)
    }
}

private struct SupportMeasurement {
    var pairs = 0, limited = 0
    var slip: Float = 0, tip: Float = 0, boneError: Float = 0, floorError: Float = 0
    var origin = V3.zero, world = identityQ
    var previous: [V3] = []

    // Construct every joint in a fixed world coordinate system. This check
    // does not use the local-frame differences in the evaluation report.
    mutating func measure(_ db: Database, _ frame: Int, _ pose: Pose, _ motion: V3, _ yaw: Float) {
        origin += world.act(motion)
        world = (world*Q(angle:yaw,axis:V3(0,1,0))).normalized
        let points = pose.world(db.clip.parents).t.map { world.act($0)+origin }
        let source = db.clip.poses[0].t
        for (j,parent) in db.clip.parents.enumerated() where parent >= 0 {
            boneError = max(boneError, abs(simd_distance(points[parent],points[j])-simd_length(source[j])))
        }
        for (i,ankle) in db.clip.feet.enumerated() where db.contacts[i][frame] == 1 {
            let height = db.landings[i][frame].x
            floorError = max(floorError,abs(points[ankle].y-height))
            if frame > 0 && db.contacts[i][frame-1] == 1 {
                slip += simd_distance(points[ankle],previous[ankle])
                tip += simd_distance(points[ankle+1],previous[ankle+1])
                pairs += 1
            }
        }
        previous = points
    }
}

@Test func pairedSupportWorldSpaceAcrossRigs() throws {
    for (ratio,turn,speed) in [(Float(1),28.0,1.2),(1.2,-37.0,1.25),(0.8,15.0,0.95)] {
        var p = try plantRig(ratio,clean:ratio != 1)
        p["turn"] = turn; p["speed"] = speed
        let db = try Database(project:p)
        let net = try MotionModel(db)
        let yaw = Float(turn)*Float.pi/(180*60), dz = Float(speed)/60
        for model in [nil,net] {
            try db.pack(model:model).withUnsafeBytes { bytes in
                var rig = nmotion(), actor = nmotion_controller(), baseline = nmotion_controller()
                var support = nmotion_support(), check = SupportMeasurement()
                try #require(nmotion_open(&rig,bytes.baseAddress,bytes.count)==1)
                let count = 7*db.clip.names.count
                var pose = [Float](repeating:0,count:count)
                let bind = model == nil ? []:db.fixedOffsets
                for f in db.features.indices {
                    let x = db.query(frame:f,project:p)
                    let request = x.indices.map { x[$0]/db.invSD[$0]+db.mean[$0] }
                    let status = nmotion_tick_supported(&rig,&actor,&support,request,0.9,10,2.5,
                        Int32(db.clip.feet[0]),Int32(db.clip.feet[1]),db.phase(f),0,dz,yaw,db.supportBudget,
                        db.cues(f,dz,yaw),bind,bind.count,&pose,count)
                    try #require(status > 0)
                    if status == 2 { check.limited += 1 }
                    try #require(nmotion_tick(&rig,&baseline,request,0.9,10,2.5)==1)
                    let identical = withUnsafeBytes(of:&actor.pose) { a in
                        withUnsafeBytes(of:&baseline.pose) { b in memcmp(a.baseAddress!,b.baseAddress!,4*count) == 0 }
                    }
                    #expect(identical)
                    #expect(support.drop <= db.supportBudget)
                    check.measure(db,f,Pose.from(pose),V3(0,0,dz),yaw)
                }
                let slip = check.slip*60/Float(check.pairs), toe = check.tip*60/Float(check.pairs)
                print("World support",ratio,"learned",model != nil,"ankle m/s",slip,"toe m/s",toe,
                      "floor m",check.floorError,"bone m",check.boneError,"limited",check.limited)
                #expect(check.pairs == 140 && check.limited == 0)
                #expect(slip < 0.005 && toe < 0.005)
                #expect(check.floorError < 0.0001)
                #expect(check.boneError < 1e-5)
            }
        }
    }
}

@Test func doubleSupportRespectsHeightBudgetAndUnreachableTargets() throws {
    let db = try Database(project:Project())
    try db.pack(model:nil).withUnsafeBytes { bytes in
        var rig = nmotion(), state = nmotion_support()
        try #require(nmotion_open(&rig,bytes.baseAddress,bytes.count)==1)
        var rest = db.clip.poses[0]
        rest.t[0] = V3(0,0.85,0)
        rest.q = Array(repeating:identityQ,count:rest.q.count)
        let reference = rest.world(db.clip.parents)
        var vector = rest.vector
        try #require(nmotion_support_step(&rig,&state,&vector,7,11,3,0,0,0,0.03,nil)==1)
        var origin = V3.zero
        var facing = identityQ
        for tick in 1...12 {
            var next = rest; next.t[0].y += 0.009
            vector = next.vector
            let yaw = Float(tick)*0.001
            let dx = Float(tick)*0.0005, dz = Float(tick)*0.0008
            let ok = nmotion_support_step(&rig,&state,&vector,7,11,3,dx,dz,yaw,0.03,nil)
            try #require(ok == 1)
            origin += facing.act(V3(dx,0,dz))
            facing = (facing*Q(angle:yaw,axis:V3(0,1,0))).normalized
            let fixed = Pose.from(vector).world(db.clip.parents)
            for j in [7,8,11,12] {
                #expect(simd_distance(origin+facing.act(fixed.t[j]),reference.t[j]) < 1e-5)
            }
            #expect(state.drop > 0 && state.drop <= 0.03)
        }
        vector = rest.vector
        #expect(nmotion_support_step(&rig,&state,&vector,7,11,3,0,4,0,0.03,nil)==2)
        #expect(state.limited == 3)
        #expect(vector.allSatisfy { $0.isFinite })
        for _ in 0..<8 {
            vector = rest.vector
            try #require(nmotion_support_step(&rig,&state,&vector,7,11,0,0,0,0,0.03,nil)==1)
        }
        #expect(vector == rest.vector)
        #expect(nmotion_support_step(&rig,&state,&vector,7,7,3,0,0,0,0.03,nil)==0)
        #expect(nmotion_support_step(&rig,&state,&vector,7,11,3,0,0,0,-1,nil)==0)
        #expect(nmotion_support_bind(&rig,&vector,db.fixedOffsets,3)==0)
    }
}

@Test func seekReconstructsLongPlantWithoutReplayingAnEntireClip() throws {
    var p = Project()
    p["turn"] = -60
    p["speed"] = 0.4
    p.marks = [Annotation(first:0,last:49,tag:"",left:true,right:false),
               Annotation(first:50,last:65,tag:"",left:false,right:false)]
    let db = try Database(project:p), turn = -Float.pi/180, stride = Float(p["speed"])/60
    try db.pack(model:nil).withUnsafeBytes { bytes in
        var rig = nmotion(), state = nmotion_support()
        try #require(nmotion_open(&rig,bytes.baseAddress,bytes.count) == 1)
        for f in 0..<66 {
            let raw = db.sample(frame:f,project:p,model:nil).pose
            var drawing = raw.vector
            let result = nmotion_support_step(&rig,&state,&drawing,7,11,db.phase(f),0,stride,turn,db.supportBudget,db.cues(f,stride,turn))
            try #require(result == 1)
            if f >= 30 {
                let sought = try db.lockedSample(frame:f,project:p,model:nil).pose.world(db.clip.parents)
                let streamed = Pose.from(drawing).world(db.clip.parents)
                for i in sought.t.indices {
                    #expect(simd_distance(sought.t[i],streamed.t[i]) < 0.0005)
                }
            }
        }
    }
}

@Test func lockedSeekSharesOnlyIdenticalSearchBoundaries() throws {
    var p = Project()
    p.lockControllerFeet = true
    p.matchTag = "stride"
    // Cut at row 87, off the ten-frame search clock. The second interval
    // keeps both feet planted long enough to require two touchdown seeds.
    p.marks = [Annotation(first:3,last:89,tag:"stride",left:true,right:false),
               Annotation(first:115,last:199,tag:"stride",left:true,right:true)]
    let db = try Database(project:p)
    try #require(db.clip.segments == [87,172])
    let original = db.pack(model:nil)
    for interval in [10,1,30] {
        p["interval"] = Double(interval)
        p["turn"] = interval == 1 ? 75 : -46
        p["footVelocity"] = interval == 30 ? 0 : 1.5
        p.guideStance = interval != 1
        let weights = Engine.weights(p)
        for f in [147,86,87,88,0,171,49] {
            var uncached = [Int]()
            func raw(_ tick: Int) -> Database.Sample {
                let start = db.clip.starts[tick]
                let boundary = tick - (tick-start) % interval
                uncached.append(boundary)
                uncached.append(max(start,boundary-interval))
                return db.sample(frame:tick,project:p,model:nil)
            }
            let input = raw(f)
            let reference = try db.plantPose(input.pose,frame:f,project:p,model:nil) { raw($0).pose }
            var searches = [Int]()
            let result = try db.lockedSample(frame:f,project:p,model:nil) { boundary in
                searches.append(boundary)
                return db.index.search(db.standardized,db.query(frame:boundary,project:p),weights)
            }
            #expect(searches.sorted() == Set(uncached).sorted())
            #expect(searches.allSatisfy { $0 >= db.clip.starts[f] && $0 <= f })
            if f == 147 && interval == 10 {
                #expect(uncached.count == 50)
                #expect(searches.sorted() == [87,107,117,127,137,147])
                print("Locked seek query slots",uncached.count,"distinct searches",searches.count)
            }
            #expect(result.raw.source == input.source && result.raw.features == input.features)
            #expect(result.raw.pose.vector == input.pose.vector)
            #expect(result.pose.vector == reference.pose.vector)
            #expect(result.limited == reference.limited && result.drop == reference.drop)
            let (matched,id) = try db.match(frame:f,project:p,model:nil)
            #expect(id == input.source && matched.vector == reference.pose.vector)
        }
    }
    #expect(db.pack(model:nil) == original)
}

/// Time the prepared database only. Exact equality and the query count above
/// are the regression gates, independent of other work on the host.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOTION_SEEK_TIMING"] == "1"))
func measuredLockedSeeks() throws {
    let take = try Clip.demo()
    let clip = try Clip(names:take.names,parents:take.parents,
                        poses:Array(repeating:take.poses,count:8).flatMap { $0 },
                        segments:(1...8).map { $0*take.poses.count })
    let db = Database(clip,threshold:0.055)
    var p = Project()
    p.lockControllerFeet = true
    let clock = ContinuousClock()
    var plain = [Double](), shared = [Double]()
    for i in 0..<33 {
        let f = (i*113 + 89) % clip.poses.count
        var expected = [Float](), actual = [Float]()
        for useShared in [i.isMultiple(of:2),!i.isMultiple(of:2)] {
            let start = clock.now
            if useShared {
                actual = try db.match(frame:f,project:p,model:nil).0.vector
                if i > 0 { shared.append((clock.now-start) / .milliseconds(1)) }
            } else {
                let raw = db.sample(frame:f,project:p,model:nil)
                expected = try db.plantPose(raw.pose,frame:f,project:p,model:nil) {
                    db.sample(frame:$0,project:p,model:nil).pose
                }.pose.vector
                if i > 0 { plain.append((clock.now-start) / .milliseconds(1)) }
            }
        }
        #expect(actual == expected)
    }
    func median(_ samples: [Double]) -> Double { (samples.sorted()[15]+samples.sorted()[16])/2 }
    print("Locked seek milliseconds",clip.poses.count,"frames",shared.count,"seeks unshared median",median(plain),"shared median",median(shared))
}

@Test func cancelledLockedSeekStopsBeforeReplayingSupportHistory() async throws {
    let p = Project()
    let db = try Database(project:p)
    let stopped = await Task.detached {
        var searches = 0
        do {
            _ = try db.lockedSample(frame:89,project:p,model:nil) { _ in
                searches += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return 0
            }
            return false
        } catch is CancellationError {
            return searches <= 2
        } catch {
            return false
        }
    }.value
    #expect(stopped)
}
