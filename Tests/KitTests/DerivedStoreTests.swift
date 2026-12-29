import Foundation
import Testing
import simd
@testable import StudioKit

private func scratch() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("derived-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    return dir
}

private func longLegs() throws -> Data {
    try Data(contentsOf:URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/LongLegs.json"))
}

private func twoClips() -> Project {
    func bvh(_ origin: Int) -> Data {
        let header = """
        HIERARCHY
        ROOT Hips { OFFSET 0 100 0 CHANNELS 2 Zposition Yrotation
        JOINT LeftThigh { OFFSET -10 0 0 CHANNELS 0
          JOINT LeftKnee { OFFSET 0 -50 0 CHANNELS 0
            JOINT LeftFoot { OFFSET 0 -50 0 CHANNELS 0 }
          }
        }
        JOINT RightThigh { OFFSET 10 0 0 CHANNELS 0
          JOINT RightKnee { OFFSET 0 -50 0 CHANNELS 0
            JOINT RightFoot { OFFSET 0 -50 0 CHANNELS 0 }
          }
        }
        }
        MOTION
        Frames: 20
        Frame Time: 0.016666667
        """
        let rows = (0..<20).map { "\(Double(origin)+Double($0)*0.2) 25" }
        return Data(([header]+rows).joined(separator:"\n").utf8)
    }
    var project = Project()
    project.inputName = "first.bvh"
    project.input = bvh(0)
    project.additionalClips = [ClipInput(name:"last.bvh",bytes:bvh(500))]
    project.marks = [Annotation(first:0,last:39,tag:"lift",left:false,right:nil)]
    project.cleanFeet = true
    return project
}

private func json<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}

@Test func derivedStoreRestoresIdenticalMotion() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    var cleaned = Project()
    cleaned.cleanFeet = true
    var transferred = Project()
    try transferred.setTarget(longLegs(),filename:"LongLegs.json")
    var both = transferred
    both.cleanFeet = true
    both["retargetHands"] = 1
    both.marks = [Annotation(first:30,last:60,tag:"hand.left",left:nil,right:nil)]
    for (n,project) in [cleaned,transferred,both,twoClips()].enumerated() {
        let store = dir.appendingPathComponent("case\(n)")
        let clock = ContinuousClock()
        var fresh: Database?, restored: Database?
        let compute = try clock.measure { fresh = try Database(project:project) }
        let index = try DerivedStore.write(project,to:store)
        let source = try Clip.load(project)
        #expect(DerivedStore.load(project,source:source,from:store).0 == .current)
        let reuse = try clock.measure { restored = try Database(project:project,derived:store) }
        let a = try #require(fresh), b = try #require(restored)
        #expect(a.clip.poses.map(\.vector) == b.clip.poses.map(\.vector))
        #expect(a.clip.names == b.clip.names && a.clip.feet == b.clip.feet && a.clip.segments == b.clip.segments)
        #expect(a.pack(model:nil) == b.pack(model:nil))
        #expect(try json(a.cleanup) == json(b.cleanup))
        #expect(try json(a.retarget) == json(b.retarget))
        // Preparation alone, without feature extraction. Median of five runs each.
        func median(_ body: () throws -> Void) rethrows -> Duration {
            try (0..<5).map { _ in try clock.measure(body) }.sorted()[2]
        }
        let prepare = try median { _ = try Database.prepare(project) }
        let reload = try median { _ = try Database.prepare(project,derived:store) }
        print("Derived store case \(n): \(a.clip.poses.count) frames, \(index.stages.joined(separator:"+")), database \(compute) fresh and \(reuse) restored, preparation \(prepare) fresh and \(reload) restored")

        // Layout: XYZW per joint and XYZ root per frame, one pair of arrays per clip and stage.
        var first = 0
        for (i,end) in source.segments.enumerated() {
            let journal = try JSONDecoder().decode(DerivedStore.Journal.self,
                from:Data(contentsOf:store.appendingPathComponent("clip.\(i).ops.json")))
            #expect(journal.key == index.key && journal.firstFrame == first && journal.frames == end-first)
            #expect(journal.operations.first?.name == "import" && journal.operations.allSatisfy { $0.seed == 0 })
            #expect(journal.operations.map(\.name).filter { ["clean","retarget"].contains($0) } == index.stages)
            #expect(journal.derived.count == 2*index.stages.count)
            let stage = try #require(index.stages.last)
            let rotations = try Data(contentsOf:store.appendingPathComponent("clip.\(i).\(stage).rotations.f32"))
            let root = try Data(contentsOf:store.appendingPathComponent("clip.\(i).\(stage).root.f32"))
            #expect(rotations.count == (end-first)*a.clip.names.count*16 && root.count == (end-first)*12)
            first = end
        }
        if source.segments.count == 1 {
            // The arrays are the pose interchange of the same project.
            let poses = dir.appendingPathComponent("poses\(n)")
            try a.cloth(poses)
            let stage = try #require(index.stages.last)
            for part in ["rotations","root"] {
                #expect(try Data(contentsOf:poses.appendingPathComponent("pose.0.\(part).f32"))
                        == Data(contentsOf:store.appendingPathComponent("clip.0.\(stage).\(part).f32")))
            }
        }
        // Writing again reproduces every byte.
        var before = [String:Data]()
        for file in try FileManager.default.contentsOfDirectory(atPath:store.path) {
            before[file] = try Data(contentsOf:store.appendingPathComponent(file))
        }
        try DerivedStore.write(project,to:store)
        for (file,bytes) in before { #expect(try Data(contentsOf:store.appendingPathComponent(file)) == bytes) }
        #expect(try FileManager.default.contentsOfDirectory(atPath:store.path).count == before.count)
    }
    #expect(throws:StudioError.self) { try DerivedStore.write(Project(),to:dir.appendingPathComponent("none")) }
}

@Test func derivedStoreRecordsTheRetargetMapping() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    var project = Project()
    let rig = try longLegs()
    try project.setTarget(rig,filename:"LongLegs.json")
    project.preservePlants = false
    let store = dir.appendingPathComponent("store")
    try DerivedStore.write(project,to:store)
    let mapping = try JSONDecoder().decode(DerivedStore.Mapping.self,from:Data(contentsOf:store.appendingPathComponent("retarget.json")))
    #expect(mapping.target == "LongLegs.json" && mapping.sha256 == RetargetBinding.hash(rig))
    #expect(mapping.options == ["preservePlants":false,"pinHands":false])
    #expect(abs(mapping.legScale-1.2) < 1e-4)
    #expect(mapping.chains["spine"] == DerivedStore.Chain(source:["Spine","Chest"],target:["LowerSpine","MidSpine","Chest"]))
    #expect(mapping.chains["leftLeg"]?.source == ["LeftThigh","LeftShin","LeftFoot"])
    #expect(mapping.copied.contains("Head") && mapping.copied.contains("LeftToe"))
    let report = try #require(try Database(project:project).retarget)
    #expect(mapping.atRest == report.atRest && mapping.dropped == report.dropped && !mapping.atRest.isEmpty)
    let journal = try JSONDecoder().decode(DerivedStore.Journal.self,from:Data(contentsOf:store.appendingPathComponent("clip.0.ops.json")))
    let step = try #require(journal.operations.last)
    #expect(step.name == "retarget" && step.parameters["preservePlants"] == 0 && step.text?["sha256"] == mapping.sha256)
}

@Test func derivedStoreIgnoresStaleAndDamagedData() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    var project = Project()
    try project.setTarget(longLegs(),filename:"LongLegs.json")
    let store = dir.appendingPathComponent("store")
    try DerivedStore.write(project,to:store)
    let source = try Clip.load(project)
    let reference = try Database(project:project).pack(model:nil)
    func state(_ p: Project) -> DerivedStore.State { DerivedStore.load(p,source:source,from:store).0 }

    // Controller, training and naming settings keep the store current.
    var tuned = project
    tuned["speed"] = 2; tuned["blend"] = 4; tuned.name = "Renamed"; tuned.lockControllerFeet = true; tuned.conditionedFit = true
    #expect(state(tuned) == .current)

    // Anything that changes prepared motion makes it stale, and the result is recomputed.
    var edited = project
    edited["contact"] = 0.07
    #expect(state(edited) == .stale)
    #expect(try Database(project:edited,derived:store).pack(model:nil) == Database(project:edited).pack(model:nil))
    var unplanted = project
    unplanted.preservePlants = false
    #expect(state(unplanted) == .stale)
    var marked = project
    marked.marks = [Annotation(first:10,last:20,tag:"",left:true,right:nil)]
    #expect(state(marked) == .stale)
    var cleaned = project
    cleaned.cleanFeet = true
    #expect(state(cleaned) == .stale)
    #expect(DerivedStore.load(project,source:source,from:dir.appendingPathComponent("absent")).0 == .missing)

    // One changed bit in an array is detected.
    let array = store.appendingPathComponent("clip.0.retarget.rotations.f32")
    let intact = try Data(contentsOf:array)
    var flipped = intact
    flipped[flipped.count/2] ^= 1
    try flipped.write(to:array)
    #expect(state(project) == .damaged)
    #expect(try Database(project:project,derived:store).pack(model:nil) == reference)
    try intact.dropLast(16).write(to:array)
    #expect(state(project) == .damaged)
    try intact.write(to:array)
    #expect(state(project) == .current)

    let index = store.appendingPathComponent(DerivedStore.indexName)
    let saved = try Data(contentsOf:index)
    // Old imports could lose the final pose (revision 2) or include a mesh
    // as a joint (revision 3). Revision 4 could bend a straight knee backwards
    // after a turn. Revision 5 could discard small joint reference rotations.
    var previous = try JSONDecoder().decode(DerivedStore.Index.self,from:saved)
    for revision in [2,3,4,5] {
        previous.revision = revision
        try JSONEncoder().encode(previous).write(to:index)
        #expect(state(project) == .stale)
        #expect(try Database(project:project,derived:store).pack(model:nil) == reference)
    }

    // An interrupted refresh has no index. A truncated index restores nothing.
    try saved.prefix(saved.count/2).write(to:index)
    #expect(state(project) == .damaged)
    #expect(try Database(project:project,derived:store).pack(model:nil) == reference)
    try FileManager.default.removeItem(at:index)
    #expect(state(project) == .missing)

    // Unrelated directories are never cleared.
    let foreign = dir.appendingPathComponent("foreign")
    try FileManager.default.createDirectory(at:foreign,withIntermediateDirectories:true)
    try Data("keep".utf8).write(to:foreign.appendingPathComponent("notes.txt"))
    #expect(throws:StudioError.self) { try DerivedStore.write(project,to:foreign) }
    try Data("keep".utf8).write(to:foreign.appendingPathComponent("clip.0.ops.json"))
    #expect(throws:StudioError.self) { try DerivedStore.write(project,to:foreign) }
    #expect(try Data(contentsOf:foreign.appendingPathComponent("notes.txt")) == Data("keep".utf8))
    #expect(throws:StudioError.self) { try DerivedStore.write(project,to:foreign.appendingPathComponent("notes.txt")) }
}

@Test func derivedStoreCommandLine() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    let source = dir.appendingPathComponent("Source.nmotionproject")
    let long = dir.appendingPathComponent("Long.nmotionproject")
    let rig = dir.appendingPathComponent("LongLegs.json")
    try Project().encoded().write(to:source)
    try longLegs().write(to:rig)
    _ = try Engine.run(["retarget",source.path,rig.path,"--out",long.path])
    func features(_ name: String) throws -> Data {
        let out = dir.appendingPathComponent(name)
        _ = try Engine.run(["features",long.path,"--out",out.path])
        return try Data(contentsOf:out)
    }
    let plain = try features("Plain.nmotion")
    #expect(try Engine.run(["derive",long.path,"--check"]).contains("\"missing\""))
    #expect(throws:StudioError.self) { try Engine.run(["derive",source.path,"--out",dir.appendingPathComponent("none").path]) }
    let summary = try Engine.run(["derive",long.path,"--out",long.path+".derived"])
    #expect(summary.contains("\"current\"") && summary.contains("\"retarget\""))
    #expect(!summary.contains(dir.path))
    #expect(try Engine.run(["derive",long.path,"--check"]).contains("\"current\""))
    #expect(DerivedStore.sidecar(long) != nil && DerivedStore.sidecar(source) == nil)
    #expect(try features("Stored.nmotion") == plain)
    let exported = dir.appendingPathComponent("Export.nmotion")
    try Engine.export(Project.read(Data(contentsOf:long)),to:exported,source:long)
    #expect(try Data(contentsOf:exported) == plain)
    // The store is bound to the project it was written for.
    #expect(try Engine.run(["derive",source.path,"--check",long.path+".derived"]).contains("\"stale\""))
    #expect(throws:StudioError.self) { try Engine.run(["derive",long.path,"--out"]) }
}

@Test func cancelledWriteKeepsTheOldStore() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    let store = dir.appendingPathComponent("walk.derived"), old = twoClips()
    try DerivedStore.write(old,to:store)
    try Data("view".utf8).write(to:store.appendingPathComponent(".DS_Store"))
    var project = old
    project["contact"] = 0.09
    let next = project, prepared = try Database.prepare(next)
    let stopped = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try DerivedStore.write(next,prepared:prepared,to:store)
    }
    await #expect(throws:CancellationError.self) { try await stopped.value }
    #expect(try DerivedStore.load(old,source:Clip.load(old),from:store).0 == .current)
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path) == ["walk.derived"])

    // The complete one replaces it through a link too, and what isn't part of a store stays.
    let link = dir.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at:link,withDestinationURL:store)
    try DerivedStore.write(next,prepared:prepared,to:link)
    #expect(try DerivedStore.load(next,source:Clip.load(next),from:store).0 == .current)
    #expect(try Data(contentsOf:store.appendingPathComponent(".DS_Store")) == Data("view".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).sorted() == ["link","walk.derived"])
}

@Test func leftoversOfACrashedWriteGoAfterADay() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    let manager = FileManager.default, store = dir.appendingPathComponent("walk.derived")
    func leftover(_ hours: Double,_ file: String) throws -> URL {
        let folder = dir.appendingPathComponent(".walk.derived.\(UUID().uuidString).writing")
        try manager.createDirectory(at:folder,withIntermediateDirectories:false)
        try Data([1]).write(to:folder.appendingPathComponent(file))
        try manager.setAttributes([.modificationDate:Date(timeIntervalSinceNow:-3600*hours)],ofItemAtPath:folder.path)
        return folder
    }
    let old = try leftover(30,"clip.0.ops.json"), recent = try leftover(1,"clip.0.ops.json"), foreign = try leftover(30,"notes.txt")
    try DerivedStore.write(twoClips(),to:store)
    #expect(!manager.fileExists(atPath:old.path) && manager.fileExists(atPath:recent.path))
    #expect(manager.fileExists(atPath:foreign.appendingPathComponent("notes.txt").path))
}
