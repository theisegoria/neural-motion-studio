import Foundation
import Testing
@testable import StudioKit

private func take(_ n: Int, _ length: Int = 8, root: String = "Hips") -> ClipInput {
    let text = """
    HIERARCHY
    ROOT \(root) { OFFSET 0 100 0 CHANNELS 3 Xposition Yposition Zposition
    JOINT LeftFoot { OFFSET -10 -100 0 CHANNELS 0 }
    JOINT RightFoot { OFFSET 10 -100 0 CHANNELS 0 }
    }
    MOTION
    Frames: \(length)
    Frame Time: 0.016666667
    """ + "\n" + (0..<length).map { "\(n*100 + $0) 0 0" }.joined(separator: "\n") + "\n"
    return ClipInput(name: "take\(n).bvh", bytes: Data(text.utf8))
}

@Suite struct ClipEditingTests {
    @Test func activeTakeKeepsFramesAndOverridesAfterMultipleEdits() throws {
        let a = take(1), b = take(2, 6), c = take(3, 9)
        var p = try Project().editingClips(.replace([a,b,c]))
        p.marks = [
            Annotation(first: 6, last: 10, tag: "stride", left: true, right: false),
            Annotation(first: 10, last: 10, tag: "release", left: false, right: true),
            Annotation(first: 15, last: 22, tag: "turn", left: nil, right: true)
        ]
        let trimmed = try p.editingClips(.trim(b.id, first: 1, last: 4))
        let reversed = try trimmed.editingClips(.move(b.id, to: 0))
        let moved = try Project.read(reversed.encoded())
        #expect(moved.clipInputs == [b,a,c])
        #expect(moved.marks.map(\.first).sorted() == [0,1,10,13])
        #expect(moved.marks.filter { $0.tag == "stride" }.map(\.last).sorted() == [1,11])
        #expect(Set(moved.marks.map(\.id)).count == moved.marks.count)
        let db = try Database(project:moved)
        #expect(db.clip.segments == [4,12,21])
        #expect(db.contacts[0][0] == 1 && db.contacts[0][1] == 0)
        #expect(db.contacts[1][0] == 0 && db.contacts[1][1] == 1)
        let original = try Clip.load(p)
        #expect(db.clip.poses[0].t == original.poses[9].t)
        #expect(db.clip.poses[3].t == original.poses[12].t)
        let restored = try moved.editingClips(.restore(b.id))
        #expect(restored.marks.map(\.first).sorted() == [1,2,12,15])
        #expect(restored.clipTrims == nil)
        let removed = try restored.editingClips(.remove(b.id))
        #expect(removed.clipInputs == [a,c])
        #expect(removed.marks.map(\.first) == [6,9])
        #expect(removed.marks.map(\.last) == [7,16])
        #expect(try Clip.load(removed).poses[0].t == original.poses[0].t)
    }

    @Test func legacyTrimDoesNotHideAppendedTakesOrMislabelTheFirstFrame() throws {
        let a = take(1), b = take(2), c = take(3)
        var p = try Project().editingClips(.replace([a,b]))
        p["trimStart"] = 10
        p["trimEnd"] = 14
        let scene = try Engine.stage(p, page:1, mode:0, time:0)
        #expect(scene.clip == b.name)
        #expect(scene.cuts == [5])
        #expect(scene.clips.map(\.count) == [0,5])
        p.marks = [Annotation(first: 0, last: 2, tag: "wave", left: false, right: true)]
        p.record(try TrainingRecord(project:p))
        let updated = try p.editingClips(.append([c]))
        #expect(updated.history.isEmpty)
        #expect(updated.marks == p.marks)
        #expect(try Clip.load(updated).segments == [5,13])
        let last = try Engine.stage(updated, page:1, mode:0, time:1)
        #expect(last.clip == c.name && last.current == 12)
        let all = try updated.editingClips(.restore(a.id)).editingClips(.restore(b.id))
        #expect(try Clip.load(all).segments == [8,16,24])
        #expect(all.marks[0].first == 10)
        let rerun = try all.restoring(TrainingRecord(project:updated))
        #expect(try Clip.load(rerun).segments == [5,13])
    }

    @Test func invalidEditsNeverMutateTheProject() throws {
        let a = take(1)
        let p = try Project().editingClips(.replace([a]))
        let original = try p.encoded()
        let bad: [ClipEdit] = [.append([take(2, root:"Other")]), .remove(a.id),
                               .trim(a.id,first:5,last:5), .trim(a.id,first:-1,last:2),
                               .trim(a.id,first:0,last:Int.max), .move(a.id,to:1), .restore(UUID()),
                               .append([a]), .replace([]), .append((1...64).map { take($0) })]
        for edit in bad { #expect(throws: StudioError.self) { try p.editingClips(edit) } }
        #expect(try p.encoded() == original)
        var damaged = p
        damaged.clipTrims = [.init(start: 2, end: 70_000)]
        #expect(throws: StudioError.self) { try Clip.load(damaged) }
        damaged.clipTrims = [.init(start: 0, end: 1)]
        #expect(throws: StudioError.self) { try Project.read(damaged.encoded()) }
    }

    @Test func cliKeepsHistoryReferencesAndRejectsOverwrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let project = dir.appendingPathComponent("Input.nmotionproject")
        let output = dir.appendingPathComponent("Edited.nmotionproject")
        let original = try Project().editingClips(.replace([take(1), take(2)]))
        var h = try HistoryTimeline(data:original.encoded(),tool:Studio.cli)
        h.enable()
        let file = dir.appendingPathComponent("source.bvh")
        try take(1).bytes.write(to:file)
        let pin = try HistoryReference.make(file:file,relativeTo:project,kind:"source",role:"take")
        try h.link(pin)
        let backup = try h.encoded()
        try backup.write(to:project)
        let args = ["clips",project.path,"--trim","2","2","6","--out",output.path]
        let report = try Engine.run(args)
        let spans = try JSONDecoder().decode([ClipSpan].self,from:Data(report.utf8))
        #expect(spans.map(\.count) == [8,5])
        let result = try Data(contentsOf:output)
        #expect(throws: (any Error).self) { try Engine.run(args) }
        #expect(try Data(contentsOf:output) == result)
        #expect(try Data(contentsOf:project) == backup)
        var loaded = try HistoryTimeline(data:result,tool:Studio.cli)
        #expect(loaded.references == [pin])
        #expect(loaded.undoName == "Trim Clip")
        try loaded.undo()
        #expect(try Project.read(loaded.current) == original)
        try loaded.redo()
        #expect(try Clip.load(Project.read(loaded.current)).segments == [8,13])
    }
}

@Test func clipEditingRecoveryTagsUseTheOrdinaryMatchClock() throws {
    var p = Project()
    let hidden = Annotation(first:120,last:159,tag:"getup",left:nil,right:nil)
    let step = Annotation(first:170,last:199,tag:"stride",left:true,right:nil)
    p.marks = [hidden,step]
    let all = try Engine.stage(p,page:1,mode:0,time:0.5)
    #expect(all.timelineTags == p.marks)
    let ordinary = try Engine.stage(p,page:2,mode:0,time:0.6)
    #expect(ordinary.timelineTags.count == 1)
    let actual = try #require(ordinary.timelineTags.first)
    #expect(actual.id == step.id && actual.first == 130 && actual.last == 159)
    #expect(ordinary.sourceFrame == ordinary.current + (ordinary.current < 120 ? 0 : 40))
}

@Test func clipEditingSupportsRepeatedNamesAndRetainsDerivativeBoundaries() throws {
    let a = take(1), b = ClipInput(name:a.name,bytes:take(2).bytes), c = take(3)
    var project = try Project().editingClips(.replace([a,b,c]))
    let positions = try Clip.load(project).poses.map(\.t)
    project.marks = [
        Annotation(first: 0,last:23,tag:"all",left:false,right:nil),
        Annotation(first: 3,last:17,tag:"inner",left:true,right:nil),
        Annotation(first: 12,last:16,tag:"late",left:false,right:true)
    ]
    let original = try Database(project:project)
    for (from, input) in [a,b,c].enumerated() {
        for to in 0..<3 {
            var rows = [Array(0..<8),Array(8..<16),Array(16..<24)]
            rows[from] = Array(rows[from][1...6])
            let source = rows.remove(at:from)
            rows.insert(source,at:to)
            let expected = rows.flatMap { $0 }
            let edited = try project.editingClips(.trim(input.id,first:1,last:6))
                .editingClips(.move(input.id,to:to))
            let db = try Database(project:Project.read(edited.encoded()))
            #expect(db.clip.poses.map(\.t) == expected.map { positions[$0] })
            #expect(db.contacts[0] == expected.map { original.contacts[0][$0] })
            #expect(db.contacts[1] == expected.map { original.contacts[1][$0] })
            #expect(db.features.allSatisfy { abs($0[12]) < 1.0 })
            #expect(db.pack(model:nil)[4] == 2)
            #expect(db.clip.spans[to].id == input.id)
        }
    }
}

@Test func clipEditingRestoresAStoredTrimWithoutChangingTheSource() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:url) }
    var a = Project()
    a.cleanFeet = true
    let single = try Clip.load(a)
    let id = try #require(single.spans.first?.id)
    let b = try a.editingClips(.trim(id,first:70,last:220))
    _ = try DerivedStore.write(b,to:url)
    let prepared = try Database(project:b,derived:url)
    #expect(prepared.store == .restored)
    #expect(prepared.clip.spans.first?.first == 70)
    #expect(prepared.clip.spans.first?.count == 151)
    let full = try b.editingClips(.restore(id))
    #expect(full == a)
    #expect(try Database(project:full,derived:url).store == nil)
}
