import CMotion
import Foundation
import Testing
@testable import StudioKit

private func timedExcerpts() -> Project {
    var p = Project()
    func mark(_ first: Int,_ last: Int,_ left: Bool? = nil,_ right: Bool? = nil) -> Annotation {
        Annotation(first:first,last:last,tag:left == nil && right == nil ? "step":"",left:left,right:right)
    }
    p.marks = [mark(0,500,false,false),mark(0,35,true),mark(12,22,nil,true),
               mark(38,46,nil,true),mark(87,145,true),
               mark(14,27),mark(33,43),mark(57,65),mark(91,99)]
    p.matchTag = "step"
    return p
}

private func withClock(_ db: Database, model: MotionModel? = nil,
                       _ body: (inout nmotion, inout nmotion_clock, Data) throws -> Void) throws {
    let bytes = db.clockFile()
    try db.pack(model:model).withUnsafeBytes { file in
        var reader = nmotion()
        try #require(nmotion_open(&reader,file.baseAddress,file.count) == 1)
        var clock = nmotion_clock()
        try #require(bytes.withUnsafeBytes { nmotion_clock_open(&clock,&reader,$0.baseAddress,$0.count) } == 1)
        try body(&reader,&clock,bytes)
    }
}

@Test func footClockReconstructsStepsAtTagCutsAndDoesNotForecastAcrossGaps() throws {
    let p = timedExcerpts()
    let source = try Database(project:p.sourceTimeline)
    let db = try Database(project:p)
    let rows = try #require(db.clip.sourceRows)
    #expect(db.clip.segments == [14,25,34,43])
    let original = try db.pack(model:nil)
    let guide = try db.guideFile()
    let model = try MotionModel(db)
    let expected = db.footClock.feet
    #expect(expected[0] == [.init(first:0,end:14,age:14,ticks:36),
                            .init(first:14,end:17,age:33,ticks:36),
                            .init(first:34,end:43,age:4,ticks:59)])
    #expect(expected[1] == [.init(first:0,end:9,age:2,ticks:11),
                            .init(first:19,end:25,age:0,ticks:9)])
    for trained in [nil, Optional(model)] {
        try withClock(db,model:trained) { reader, clock, bytes in
            var profile = nmotion_stance_guide()
            try #require(guide.withUnsafeBytes { nmotion_stance_open(&profile,&reader,$0.baseAddress,$0.count) } == 1)
            #expect(guide.withUnsafeBytes { nmotion_clock_matches(&clock,$0.baseAddress,$0.count) } == 1)
            #expect(clock.frames == 43 && clock.segments == 4 && bytes.count == 128)
            try bytes.withUnsafeBytes { raw in
                // Visit both directions, including seeks to every cut.
                for frame in Array(rows.indices.reversed()) + Array(rows.indices) {
                    var time = nmotion_support_time()
                    try #require(nmotion_clock_at(&clock,raw.baseAddress,raw.count,UInt32(frame),&time) == 1)
                    let row = rows[frame], mask = source.phase(row)
                    #expect(time.mask == mask)
                    for side in 0...1 {
                        let foot = side == 0 ? time.left : time.right
                        let landing = (frame...db.clip.ends[frame]).first { db.contacts[side][$0] > 0 }
                        if let landing {
                            let at = rows[landing]
                            #expect(Int(foot.ticks) == Int(source.landings[side][at].z)+1)
                            #expect(Int(foot.age) == at-source.contactStarts[side][at])
                            #expect(Int(foot.until) == landing-frame)
                        } else {
                            #expect(foot.ticks == 0 && foot.age == 0 && foot.until == 0)
                        }
                    }
                    var sample = db.features[frame], reference = sample
                    let side = mask == 2 ? 1 : 0
                    let applied = db.stanceGuide.apply(to:&reference,contacts:mask,
                        age:row-source.contactStarts[side][row],ticks:Int(source.landings[side][row].z)+1)
                    var editor = sample
                    #expect(db.guide(&editor,at:frame) == applied)
                    #expect(editor == reference)
                    #expect(nmotion_clock_guide(&profile,&sample,&time) == (applied ? 1:2))
                    #expect(zip(reference,sample).allSatisfy { abs($0-$1) < 1e-5 })
                    #expect(sample.suffix(12) == db.features[frame].suffix(12))
                }
                var time = nmotion_support_time()
                time.mask = 73
                #expect(nmotion_clock_at(&clock,raw.baseAddress,raw.count,clock.frames,&time) == 0)
                #expect(nmotion_clock_at(&clock,raw.baseAddress,raw.count-1,0,&time) == 0)
                #expect(time.mask == 73)
            }
        }
    }
    #expect(try db.pack(model:nil) == original)
}

@Test func footClockFitsVisiblePhasesWithoutStretchingCutsOrReadingExcludedFrames() throws {
    let p = timedExcerpts()
    let db = try Database(project:p)
    // Synthetic body value equals the original left stance phase. The first
    // two excerpts meet that curve at opposite ends of the retained range.
    let values = db.features.indices.map { frame -> [Float] in
        guard let run = db.footClock.contact(0,at:frame) else { return Array(repeating:1000,count:27) }
        let phase = Float(frame-run.first+run.age)/Float(run.ticks-1)
        return Array(repeating:phase,count:27)
    }
    let profile = StanceGuide(features:values,contacts:db.contacts,ends:db.clip.ends,clock:db.footClock)
    let stretched = StanceGuide(features:values,contacts:db.contacts,ends:db.clip.ends)
    #expect(profile.spans[0] == 3)
    for k in 2...16 {
        let feature = profile.values[k*StanceGuide.width]
        #expect(abs(feature-Float(k)/16) < 0.00001)
    }
    #expect(stretched.values[0] > 0.4)
    #expect(abs(profile.values[0]-0.125) < 0.00001)
}

@Test func footClockChecksMetadataContactEditsAndIntervalStructure() throws {
    let p = timedExcerpts()
    let db = try Database(project:p)
    var changed = p
    changed.marks.append(Annotation(first:16,last:17,tag:"",left:false,right:nil))
    let other = try Database(project:changed)
    let mismatchedGuide = try other.guideFile()
    try withClock(db) { reader, valid, bytes in
        func accepts(_ data: Data) -> Bool {
            var index = nmotion_clock()
            return data.withUnsafeBytes { nmotion_clock_open(&index,&reader,$0.baseAddress,$0.count) } == 1
        }
        #expect(!accepts(bytes.dropLast()))
        #expect(!accepts(bytes+Data([0])))
        #expect(!accepts(other.clockFile()))
        for i in bytes.indices {
            var corrupt = bytes
            corrupt[i] ^= 1
            #expect(!accepts(corrupt))
        }
        // Repair the checksum after changing a count, interval or contact hash.
        for (offset,value) in [(16,100000),(32,0),(40,1),(44,15),(48,36),(52,27),(56,13),(60,14),
                               (64,34),(72,33),(84,72001),(104,15),(108,26),(112,1)] {
            var forged = Data(bytes.dropLast(8))
            var replacement = Data()
            replacement.integer(value)
            forged.replaceSubrange(offset..<(offset+4),with:replacement)
            let hash = StanceGuide.fingerprint(forged)
            forged.integer(Int(hash & 0xffffffff))
            forged.integer(Int(hash >> 32))
            #expect(!accepts(forged))
        }
        #expect(mismatchedGuide.withUnsafeBytes { nmotion_clock_matches(&valid,$0.baseAddress,$0.count) } == 0)
    }
}

@Test func footClockExportsTheSameFileFromEditorAndCommand() throws {
    let p = timedExcerpts()
    let file = try p.encoded(), db = try Database(project:p)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let source = folder.appendingPathComponent("Source.nmotionproject")
    let ui = folder.appendingPathComponent("Editor.nmclock")
    let cli = folder.appendingPathComponent("CLI.nmclock")
    try file.write(to:source)
    try Engine.exportChoice(p,name:"FootClock",to:ui,source:source)
    _ = try Engine.run(["foot-clock",source.path,"--out",cli.path])
    #expect(try Data(contentsOf:ui) == db.clockFile())
    #expect(try Data(contentsOf:cli) == db.clockFile())
    #expect(throws:Error.self) { try Engine.run(["foot-clock",source.path,"--out",cli.path]) }
    #expect(throws:Error.self) { try Engine.exportChoice(p,name:"FootClock",to:source,source:source) }
    #expect(try Data(contentsOf:source) == file)
}

@Test func footClockCanDescribeFlightWithoutAStanceGuide() throws {
    var p = Project()
    p.marks = [Annotation(first:0,last:71999,tag:"",left:false,right:false)]
    let db = try Database(project:p)
    try withClock(db) { _, index, bytes in
        var time = nmotion_support_time()
        #expect(bytes.count == 48)
        #expect(bytes.withUnsafeBytes { nmotion_clock_at(&index,$0.baseAddress,$0.count,index.frames-1,&time) } == 1)
        #expect(time.mask == 0 && time.left.ticks == 0 && time.right.ticks == 0)
    }
}
