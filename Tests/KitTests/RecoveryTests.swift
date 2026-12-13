import Foundation
import Testing
import CMotion
@testable import StudioKit

private func readableRecovery(_ data: Data) -> Bool {
    var m = nmotion()
    return data.withUnsafeBytes { nmotion_open(&m,$0.baseAddress,$0.count) == 1 }
}

@Test func recoveriesRemainOptionalAndIsolatedFromSteering() throws {
    var p = Project()
    let ordinary = try Database(project:p)
    let plain = ordinary.pack(model:nil)
    #expect(plain[4] == 1)
    #expect(readableRecovery(plain))
    do {
        _ = try RecoveryRun.execute(plain,start:.row(0))
        Issue.record("An untagged asset unexpectedly recovered.")
    } catch {
        #expect(error.localizedDescription.contains("Tag"))
        #expect(error.localizedDescription.contains("getup"))
    }
    p.marks = [Annotation(first:120,last:159,tag:"GETUP",left:true,right:false)]
    let db = try Database(project:p)
    #expect(db.clip.segments == [120,320])
    #expect(db.features.count == 320)
    #expect(db.clip.poses[120].vector == ordinary.clip.poses[160].vector)
    #expect(try Database(project:p.sourceTimeline).clip.poses.count == 360)
    for blob in [db.pack(model:nil),db.pack(model:try MotionModel(db))] {
        #expect(blob[4] == 3)
        #expect(readableRecovery(blob))
        let run = try RecoveryRun.execute(blob,start:.row(17))
        #expect(run.report.sourceFrame == 137)
        #expect(run.report.matchedSource == "getup")
        #expect(run.report.normalAtTick == 24)
        let last = try RecoveryRun.execute(blob,start:.row(39))
        #expect(last.report.normalAtTick == 2)
        #expect(throws:StudioError.self) { try RecoveryRun.execute(blob,start:.row(40)) }
    }
    let segments = try Clip(names:ordinary.clip.names,parents:ordinary.clip.parents,
                            poses:ordinary.clip.poses,segments:[180,360])
    let old = Database(segments,threshold:0.05).pack(model:nil)
    #expect(old[4] == 2)
    #expect(readableRecovery(old))
    #expect(throws:StudioError.self) { try RecoveryRun.execute(old,start:.row(0)) }
}

@Test func recoveryRangeValidationAndMalformedDirectory() throws {
    func mark(_ a: Int,_ b: Int) -> Annotation { Annotation(first:a,last:b,tag:"getup",left:nil,right:nil) }
    var p = Project()
    for invalid in [[mark(2,2)], [mark(0,359)], [mark(10,20),mark(20,21)], [mark(350,360)], [mark(1,5)]] {
        p.marks = invalid
        #expect(throws:StudioError.self) { try Database(project:p) }
    }
    p.marks = []
    p.demoGetups = true
    let db = try Database(project:p)
    let data = db.pack(model:nil)
    let size = try #require(db.recovery?.count)
    let head = data.count-size
    let norms = head+48+String(cString:nmotion_recovery_schema()).utf8.count
    let ranges = norms+152, rows = ranges+64
    for stop in [head,head+46,norms,ranges+3,data.count-1] {
        #expect(!readableRecovery(data.prefix(stop)))
    }
    #expect(!readableRecovery(data+Data([0])))
    for (offset,word) in [(head,UInt32(0)),(head+4,2),(head+8,4097),(head+12,65),(head+16,0),
                          (head+44,0),(head+48,0),(norms,Float.nan.bitPattern),(norms+76,0),
                          (ranges,1),(ranges+4,1),(ranges+12,5),(ranges+16,0),(rows,Float.infinity.bitPattern),
                          (rows+76,4),(rows+80,Float.nan.bitPattern),(rows+80+24,Float(2).bitPattern)] {
        var bad = data
        bad.replaceSubrange(offset..<offset+4,with:withUnsafeBytes(of:word.littleEndian) { Data($0) })
        #expect(!readableRecovery(bad))
    }
}

@Test func getupCyclesAcceptOnlyCompatibleHostStates() throws {
    var p = Project()
    p.demoGetups = true
    let copy = try Project.read(p.encoded())
    #expect(copy.demoGetups)
    let db = try Database(project:copy)
    let packed = db.pack(model:nil)
    let learned = db.pack(model:try MotionModel(db))
    for kind in 1...4 {
        let demo = try RecoveryRun.execute(packed,start:.pose(kind))
        let input = demo.frames.prefix(demo.report.packetBytes)
        let playback = try RecoveryRun.execute(packed,start:.packet(input))
        let neural = try RecoveryRun.execute(learned,start:.packet(input))
        #expect(demo.report.range == kind-1)
        #expect(demo.report.normalAtTick == 97)
        #expect(demo.frames == playback.frames)
        #expect(neural.report.matchedRow == demo.report.matchedRow)
        let prefix = demo.report.normalAtTick*demo.report.packetBytes
        #expect(neural.frames.prefix(prefix) == playback.frames.prefix(prefix))
        #expect(neural.frames != playback.frames)
        var wrong = input
        wrong[25] ^= 1
        #expect(throws:StudioError.self) { try RecoveryRun.execute(packed,start:.packet(wrong)) }
        #expect(throws:StudioError.self) { try RecoveryRun.execute(packed,start:.packet(input.dropLast())) }
    }
}

@Test func recoveryCLIRespectsDestinations() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:folder) }
    let source = folder.appendingPathComponent("Sample.nmotionproject")
    try Project().encoded().write(to:source)
    let project = folder.appendingPathComponent("New.nmotionproject")
    let model = folder.appendingPathComponent("Model.nmotion")
    let result = folder.appendingPathComponent("result")
    _ = try Engine.run(["tag-getup",source.path,"20","59","--out",project.path])
    _ = try Engine.run(["features",project.path,"--out",model.path])
    let args = ["recover",model.path,"--row","5","--out",result.path]
    _ = try Engine.run(args)
    let report = result.appendingPathComponent("report.json")
    let old = try Data(contentsOf:report)
    #expect(throws:(any Error).self) { try Engine.run(args) }
    #expect(try Data(contentsOf:report) == old)
    #expect(throws:(any Error).self) { try Engine.run(["getups",source.path,"--out",source.path]) }
    #expect(try Data(contentsOf:source) == Project().encoded())
}

@Test func recoveryStageScrubsAndKeepsEditingTimeline() throws {
    var p = Project()
    p.demoGetups = true
    p["recoveryPreview"] = 3
    let start = try Engine.stage(p,page:2,mode:2,time:0)
    #expect(start.panes.count == 2 && start.current == 0)
    #expect(start.clip == "left" && start.cuts == [97,127])
    #expect(start.panes.allSatisfy { !$0.vertices.isEmpty })
    let normal = try Engine.stage(p,page:2,mode:2,time:1)
    #expect(normal.current == 126)
    let clips = try Engine.stage(p,page:1,mode:0,time:0)
    #expect(clips.count == 360)
    p.demoGetups = false
    p.marks = [Annotation(first:300,last:330,tag:"getup",left:nil,right:nil)]
    p["recoveryPreview"] = 5
    let custom = try Engine.stage(p,page:2,mode:0,time:0)
    #expect(custom.clip == "getup" && custom.cuts == [32,62])
    let timeline = try Engine.stage(p,page:1,mode:0,time:0)
    #expect(timeline.count == 360)
}

@Test func recoveryNormalMotionIncludesMovingHostAndRestart() throws {
    var p = Project()
    p.demoGetups = true
    let data = try Database(project:p).pack(model:nil)
    try data.withUnsafeBytes { raw in
        var m = nmotion(), state = nmotion_recovery(), pose = nmotion_handoff()
        let world: [Float] = [0,0,0,0,0,0,1]
        try #require(nmotion_open(&m,raw.baseAddress,raw.count)==1)
        try #require(nmotion_recovery_frame(&m,0,0,world,11,&pose)==1)
        try #require(nmotion_controller_recover(&m,&pose,0,18,&state)==1)
        let query = (0..<27).map { nmotion_f32(m.center.advanced(by:4*$0)) }
        let bad = nmotion_recovery_tick(&m,&state,query,0.9,0,2.5,3)
        #expect(bad == 0 && state.visible.tick == 11)
        for _ in 0..<96 {
            let phase = nmotion_recovery_tick(&m,&state,query,0.9,10,2.5,3)
            try #require(phase == 1)
        }
        for _ in 0..<20 {
            state.world.0 += 0.01
            let phase = nmotion_recovery_tick(&m,&state,query,0.9,10,2.5,3)
            try #require(phase == 2)
        }
        let speed = withUnsafeBytes(of:state.visible.values) { $0.loadUnaligned(fromByteOffset:28,as:Float.self) }
        #expect(abs(speed-0.6)<1e-4 && (state.visible.flags&3) == 3)
        var prior = state.visible
        try #require(nmotion_controller_recover(&m,&prior,0,18,&state)==1)
        #expect(state.normal_ticks == 0 && state.visible.tick == prior.tick)
        prior.flags = 0
        #expect(nmotion_controller_recover(&m,&prior,0,18,&state)==0)
    }
}
