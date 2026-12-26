import Foundation
import Testing
@testable import StudioKit

private func stepClip(_ points: [V3], cuts: [Int]? = nil, root: [V3]? = nil) throws -> Clip {
    let poses = points.enumerated().map { i,p in
        let hip = root?[i] ?? V3(0,1,0)
        return Pose(t: [hip, p - hip, V3(0.1,-1,0)], q: [identityQ,identityQ,identityQ])
    }
    return try Clip(names:["Hips","LeftFoot","RightFoot"], parents:[-1,0,0], poses:poses, segments:cuts)
}

@Test func steadyContactsResetHeightsAndFilterAtEveryTake() throws {
    let a = [V3](repeating:.zero,count:12)
    let b = [V3](repeating:[3,2,0],count:11)
    let roots = (a+b).map { $0 + V3(0,1,0) }
    let clip = try stepClip(a+b,cuts:[12,23],root:roots)
    let base = Database(clip,threshold:0.055)
    let steady = Database(clip,threshold:0.055,steady:true)
    #expect(base.contacts[0].suffix(11).allSatisfy { $0 == 0 })
    #expect(steady.contacts.allSatisfy { $0.allSatisfy { $0 == 1 } })
    #expect(steady.footClock.feet[0].map(\.ticks) == [12,11])
    let tiny = try stepClip(a,cuts:[2,4,6,9,12])
    let short = Database(tiny,threshold:0.055,steady:true)
    #expect(short.contacts[0] == [0,0,0,0,0,0,1,1,1,1,1,1])
}

@Test func steadyContactsRejectAlternatingAnkleMotionWithoutLosingSmallJitter() throws {
    // At 60 Hz an 8 cm step every frame travels at 4.8 m/s, yet ¼–½–¼
    // smoothing turns every interior sample into exactly the same point.
    let alternating = (0..<24).map { V3($0.isMultiple(of: 2) ? -0.04 : 0.04, 0, 0) }
    let noise = alternating.map { $0 * 0.05 }
    let clip = try stepClip(alternating + noise, cuts: [24,48])
    let steady = Database(clip,threshold:0.055,steady:true)
    #expect(steady.contacts[0].prefix(24).allSatisfy { $0 == 0 })
    #expect(steady.contacts[0].suffix(24).allSatisfy { $0 == 1 })
    #expect(steady.footClock.feet[0] == [.init(first:24,end:48,age:0,ticks:24)])
    #expect(steady.footClock.feet[1].map(\.ticks) == [24,24])
    let height = Database(clip,threshold:0.055)
    #expect(height.contacts[0].allSatisfy { $0 == 1 })
    let manual = Annotation(first:5,last:8,tag:"",left:true,right:nil)
    let edited = Database(clip,threshold:0.055,annotations:[manual],steady:true)
    #expect(edited.footClock.feet[0].first == FootClock.Run(first:5,end:9,age:0,ticks:4))
}

@Test func steadyContactsKeepOneBadHeightFromLoweringTheSurroundingFloor() throws {
    // A single 30 mm tracking error has a filtered speed of just 0.45 m/s.
    // With a 10 mm clearance it used to erase 12 good ticks on each side.
    var points = [V3](repeating:.zero,count:25)
    points[12].y = -0.03
    let clip = try stepClip(points)
    let steady = Database(clip,threshold:0.01,steady:true)
    #expect(steady.contacts[0].indices.filter { steady.contacts[0][$0] == 0 } == [12])
    #expect(steady.footClock.feet[0].map(\.ticks) == [12,12])
    #expect(steady.footClock.feet[1].map(\.ticks) == [25])
}

@Test func steadyContactsPreferStationaryFootAndKeepExplicitChoices() throws {
    let sliding = try stepClip((0..<45).map { V3(Float($0)/30,0,0) })
    let height = Database(sliding,threshold:0.055)
    #expect(height.contacts[0].allSatisfy { $0 == 1 })
    let marks = [Annotation(first:3,last:7,tag:"",left:true,right:false),
                 Annotation(first:5,last:6,tag:"",left:false,right:nil)]
    let fixed = Database(sliding,threshold:0.055,annotations:marks,steady:true)
    #expect(fixed.contacts[0].indices.filter { fixed.contacts[0][$0] == 1 } == [3,4,7])
    #expect(fixed.contacts[1].indices.filter { fixed.contacts[1][$0] == 0 } == Array(3...7))
    let walking = (0..<60).map { i in V3(Float(min(24,max(0,i-18)))/60,0,0) }
    let stop = Database(try stepClip(walking),threshold:0.055,steady:true)
    #expect(stop.contacts[0][2] == 1 && stop.contacts[0][30] == 0 && stop.contacts[0][57] == 1)
    let lift = (0..<80).map { i in V3(0,(18..<65).contains(i) ? 0.65 : 0,0) }
    let raised = Database(try stepClip(lift),threshold:0.055,steady:true)
    #expect(raised.contacts[0][40] == 0 && raised.contacts[0][73] == 1)
}

@Test func steadyContactsRespectCacheHistoryCleanupAndPreview() throws {
    var p = Project()
    let original = try p.encoded()
    let key = try DerivedStore.key(p)
    let cache = MotionCache()
    let baseline = try cache.read(p,train:false).0
    p.steadyFeet = true
    p.marks = [Annotation(first:2,last:5,tag:"",left:true,right:false)]
    let detected = try cache.read(p,train:false).0
    #expect(try DerivedStore.key(p) != key)
    #expect(detected.contacts[0][3] == 1 && detected.contacts[1][3] == 0)
    let preview = try Engine.stage(p,page:1,mode:0,time:0.25)
    #expect(preview.curves == detected.contacts)
    p.cleanFeet = true
    let cleaned = try Database(project:p)
    #expect(cleaned.contacts == detected.contacts)
    #expect(cleaned.cleanup?.contactPairs == (try FootDetection.Report(p)).contactPairs)
    p.steadyFeet = false
    p.cleanFeet = false
    p.marks = []
    #expect(try p.encoded() == original)
    #expect(try cache.read(p,train:false).0.clockFile() == baseline.clockFile())
    var invalid = p
    invalid["steadyFeet"] = 0.5
    #expect(throws:StudioError.self) { try Project.read(invalid.encoded()) }
}

@Test func steadyContactsCLIWritesASeparateProjectAndRoundTripsHistory() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    let input = dir.appendingPathComponent("Source.nmotionproject")
    let output = dir.appendingPathComponent("Edited.nmotionproject")
    var p = Project()
    p.marks = [Annotation(first:0,last:359,tag:"",left:false,right:false),
               Annotation(first:17,last:19,tag:"",left:nil,right:true)]
    var history = try HistoryTimeline(data:p.encoded(),tool:Studio.cli)
    history.enable()
    let original = try history.encoded()
    try original.write(to:input)
    let edit = ["contacts",input.path,"--mode","steady","--out",output.path]
    let result = try Engine.run(edit)
    #expect(try Engine.run(["contacts",output.path]) == result)
    let data = try Data(contentsOf:output)
    let saved = try HistoryTimeline(data:data,tool:Studio.cli)
    let restored = try Project.read(saved.current)
    #expect(saved.enrolled && restored.steadyFeet && restored.marks == p.marks)
    let report = try FootDetection.Report(restored)
    #expect(report.contactPairs == 2 && report.intervals.count == 1)
    #expect(report.intervals[0].first == 17 && report.intervals[0].last == 19)
    #expect(throws: (any Error).self) { try Engine.run(edit) }
    #expect(throws:StudioError.self) { try Engine.run(["contacts",input.path,"--mode","auto","--out",output.path]) }
    #expect(try Data(contentsOf:input) == original)
    #expect(try Data(contentsOf:output) == data)
}

@Test func bvhScaleFlagKeepsSourceAndRejectsInvalidUnits() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    let input = dir.appendingPathComponent("Motion.bvh")
    let output = dir.appendingPathComponent("Imported.nmotionproject")
    let raw = Data("""
    HIERARCHY
    ROOT Hips {
    OFFSET 0 0 0 CHANNELS 6 Xposition Yposition Zposition Zrotation Yrotation Xrotation
    JOINT LeftFoot { OFFSET 2 -16 0 CHANNELS 3 Zrotation Yrotation Xrotation End Site { OFFSET 0 0 1 } }
    JOINT RightFoot { OFFSET -2 -16 0 CHANNELS 3 Zrotation Yrotation Xrotation End Site { OFFSET 0 0 1 } }
    }
    MOTION
    Frames: 2
    Frame Time: 0.016666667
    0 16 0 0 0 0 0 0 0 0 0 0
    0 16 1 0 0 0 0 0 0 0 0 0
    """.utf8)
    try raw.write(to:input)
    func args(_ scale: String) -> [String] { ["import",input.path,"--bvh-scale",scale,"--out",output.path] }
    for bad in ["0","nan","inf","-1","1.1"] { #expect(throws:StudioError.self) { try Engine.run(args(bad)) } }
    #expect(!FileManager.default.fileExists(atPath:output.path))
    _ = try Engine.run(args("0.05644444444444444"))
    let p = try Project.read(Data(contentsOf:output))
    #expect(p.input == raw)
    #expect(abs(try Clip.load(p).poses[0].t[0].y - 0.9031111) < 1e-5)
    let saved = try Data(contentsOf:output)
    #expect(throws:StudioError.self) { try Engine.run(args("0.01")) }
    #expect(try Data(contentsOf:output) == saved)
}

@Test func supportChangesLevelWithoutStretchingOrErasingTheStep() throws {
    for delta: Float in [-0.18,0.18] {
        let a = Array(repeating:V3.zero,count:16)
        let b = Array(repeating:V3(0,delta,0.35),count:16)
        let points = a+b+a
        let clip = try stepClip(points,cuts:[32,48],root:points.map { $0 + V3(0,1,0) })
        let db = Database(clip,threshold:0.055,steady:true)
        let first = StagePlacement(clip,frame:0), second = StagePlacement(clip,frame:21)
        #expect(db.contacts[0][10] == 1 && db.contacts[0][21] == 1)
        #expect(db.contacts[0][15] == 0 && db.contacts[0][16] == 0)
        #expect(first.origin == second.origin && first.scale == second.scale)
        let before = first.marker(landing:db.landings[0][10])
        let after = second.marker(landing:db.landings[0][21])
        let rootChange = Pose.from(db.vector(21)).t[0].y - Pose.from(db.vector(10)).t[0].y
        #expect(abs(rootChange - delta) < 1e-6)
        #expect(abs(after-before-rootChange*first.scale) < 1e-6)
        let supports = try #require(db.stageSupports[0])
        let early = supports.layout(clip, 10, first)
        let later = supports.layout(clip, 21, second)
        #expect(early.floor == later.floor)
        #expect(early.floor <= min(before, after) - 0.0179)
        #expect(early.pads.contains { abs($0.center.y + 0.018 - after) < 1e-5 })
        #expect(later.pads.contains { abs($0.center.y + 0.018 - before) < 1e-5 })
        #expect(abs(later.transform.y - 0.35 * first.scale) < 1e-5)
        #expect(supports.pads.allSatisfy { $0.end < 32 })
        let next = StagePlacement(clip,frame:32)
        let flat = try #require(db.stageSupports[32])
        #expect(flat.layout(clip, 32, next).pads.isEmpty)
        #expect(abs(next.marker(landing:db.landings[0][32]) - before) < 1e-6)
    }
}
