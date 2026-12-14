import Foundation
import Testing
@testable import StudioKit

/// The layer the document window calls: `Engine.stage`, `Engine.train` and
/// `Engine.exportChoice` with the saved project file.
private func scratch() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
    return dir
}

private func prepared() throws -> Project {
    var project = Project()
    try project.setTarget(Data(contentsOf:URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/LongLegs.json")),filename:"LongLegs.json")
    project.cleanFeet = true
    return project
}

private func files(_ directory: URL) -> [String:Data] {
    var result = [String:Data]()
    for name in (try? FileManager.default.contentsOfDirectory(atPath:directory.path)) ?? [] {
        result[name] = try? Data(contentsOf:directory.appendingPathComponent(name))
    }
    return result
}

/// Any other project evicts the single cached database, as closing a document does.
private func evict() throws {
    var other = Project()
    other["contact"] = 0.02
    _ = try Engine.stage(other,page:1,mode:0,time:0)
}

@Test func memoryOnlyPreparationLeavesSavedMotionUntouched() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let project = try prepared()
    let file = dir.appendingPathComponent("Saved.nmotionproject")
    try project.encoded().write(to: file)
    let output = dir.appendingPathComponent("Memory.nmotion")
    let first = try Engine.stage(project, page: 1, mode: 0, time: 0.3, source: nil)
    #expect(first.derived == nil)
    try Engine.exportChoice(project, name: "Model", to: output, source: nil)
    #expect(DerivedStore.sidecar(file) == nil)
    let before = try Data(contentsOf: output)
    #expect(try Engine.stage(project, page: 1, mode: 0, time: 0.3, source: file).derived == .written)
    let directory = try #require(DerivedStore.sidecar(file))
    let previous = files(directory)
    #expect(!previous.isEmpty)
    let disk = dir.appendingPathComponent("Disk.nmotion")
    try Engine.exportChoice(project, name: "Model", to: disk, source: file)
    #expect(try Data(contentsOf: disk) == before)
    var edited = project
    edited["contact"] = 0.032
    #expect(try Engine.stage(edited, page: 1, mode: 0, time: 0.3, source: nil).derived == nil)
    _ = try Engine.train(edited, source: nil) { _, _, _ in }
    #expect(files(directory) == previous)
    #expect(try Data(contentsOf: file) == project.encoded())
}

@Test func openDocumentWritesAndRestoresItsDerivedStore() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    let project = try prepared()
    let file = dir.appendingPathComponent("Walk.nmotionproject")
    try project.encoded().write(to:file)
    let store = DerivedStore.directory(for:file)
    #expect(store.lastPathComponent == "Walk.nmotionproject.derived" && DerivedStore.sidecar(file) == nil)
    let reference = try Database(project:project)

    // The first Clips frame computes and leaves a current store beside the file.
    let first = try Engine.stage(project,page:1,mode:0,time:0.3,source:file)
    #expect(first.derived == .written && DerivedStore.sidecar(file)?.path == store.path)
    #expect(DerivedStore.load(project,source:try Clip.load(project),from:store).0 == .current)
    let written = files(store)
    #expect(written.count == 7)

    // Reopening restores the same motion without touching a byte of the store.
    try evict()
    let reopened = try Engine.stage(project,page:1,mode:0,time:0.3,source:file)
    #expect(reopened.derived == .restored && files(store) == written)
    #expect(reopened.current == first.current && reopened.curves == first.curves && reopened.count == first.count)
    #expect(reopened.cleanup?.afterMetersPerSecond == reference.cleanup?.afterMetersPerSecond)
    #expect(reopened.retarget?.legScale == reference.retarget?.legScale)
    let cache = MotionCache()
    let (restored,_) = try cache.read(project,train:false,derived:store,refresh:true)
    #expect(restored.store == .restored && restored.pack(model:nil) == reference.pack(model:nil))
    #expect(restored.clip.poses.map(\.vector) == reference.clip.poses.map(\.vector))

    // Controller settings keep the store. The export uses it and matches a fresh computation.
    var tuned = project
    tuned["speed"] = 2; tuned["blend"] = 4
    #expect(try MotionCache().read(tuned,train:false,derived:store,refresh:true).0.store == .restored)
    try evict()
    let out = dir.appendingPathComponent("Walk.nmotiondb"), plain = dir.appendingPathComponent("Plain.nmotiondb")
    try Engine.exportChoice(project,name:"Database",to:out,source:file)
    try evict()
    try Engine.exportChoice(project,name:"Database",to:plain)
    #expect(try Data(contentsOf:out) == Data(contentsOf:plain) && files(store) == written)

    // An edit that changes the motion is computed again and replaces the store.
    var edited = project
    edited["contact"] = 0.07
    let changed = try Engine.stage(edited,page:1,mode:0,time:0.3,source:file)
    #expect(changed.derived == .written && files(store) != written)
    let source = try Clip.load(project)
    #expect(DerivedStore.load(edited,source:source,from:store).0 == .current)
    #expect(DerivedStore.load(project,source:source,from:store).0 == .stale)
    #expect(try MotionCache().read(edited,train:false,derived:store,refresh:true).0.pack(model:nil)
            == Database(project:edited).pack(model:nil))

    // A document saved under a new name gets its own store on the next frame.
    let copy = dir.appendingPathComponent("Copy.nmotionproject")
    let moved = try Engine.stage(edited,page:1,mode:0,time:0.3,source:copy)
    #expect(moved.derived == .written && DerivedStore.sidecar(copy) != nil)
    #expect(files(DerivedStore.directory(for:copy)) == files(store))

    // Later frames of one document reuse the database in memory. The store is not read
    // again, so removing it changes nothing until the file moves once more.
    let session = MotionCache(), home = DerivedStore.directory(for:copy)
    #expect(try session.read(edited,train:false,derived:home,refresh:true).0.store == .restored)
    try FileManager.default.removeItem(at:home)
    tuned = edited
    tuned["turn"] = -40
    #expect(try session.read(tuned,train:false,derived:home,refresh:true).0.store == .restored)
    #expect(DerivedStore.sidecar(copy) == nil)
    #expect(try session.read(tuned,train:false,derived:store,refresh:true).0.store == .restored)
    #expect(try session.read(tuned,train:false,derived:home,refresh:true).0.store == .written)
    #expect(files(home) == files(store))
}

@Test func derivedStoreNeverBlocksAnOpenDocument() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    let project = try prepared()
    let reference = try Database(project:project).pack(model:nil)

    // An untitled document, or a project without cleanup or a target, uses no store.
    #expect(try Engine.stage(project,page:1,mode:0,time:0.3).derived == nil)
    let plain = dir.appendingPathComponent("Plain.nmotionproject")
    #expect(try Engine.stage(Project(),page:1,mode:0,time:0.3,source:plain).derived == nil)
    #expect(DerivedStore.sidecar(plain) == nil)

    // A location that cannot hold a store still shows the motion.
    let absent = dir.appendingPathComponent("missing/Walk.nmotionproject")
    #expect(try Engine.stage(project,page:1,mode:0,time:0.3,source:absent).derived == .unavailable)
    let (unstored,_) = try MotionCache().read(project,train:false,derived:DerivedStore.directory(for:absent),refresh:true)
    #expect(unstored.store == .unavailable && unstored.pack(model:nil) == reference)

    // Another folder with the store's name is left alone.
    let taken = dir.appendingPathComponent("Taken.nmotionproject")
    let foreign = DerivedStore.directory(for:taken)
    try FileManager.default.createDirectory(at:foreign,withIntermediateDirectories:true)
    try Data("keep".utf8).write(to:foreign.appendingPathComponent("notes.txt"))
    #expect(try Engine.stage(project,page:1,mode:0,time:0.3,source:taken).derived == .unavailable)
    #expect(files(foreign) == ["notes.txt":Data("keep".utf8)])

    // An interrupted or damaged store is replaced.
    let file = dir.appendingPathComponent("Walk.nmotionproject")
    let store = DerivedStore.directory(for:file)
    #expect(try Engine.stage(project,page:1,mode:0,time:0.3,source:file).derived == .written)
    let intact = files(store)
    try FileManager.default.removeItem(at:store.appendingPathComponent(DerivedStore.indexName))
    #expect(try MotionCache().read(project,train:false,derived:store,refresh:true).0.store == .written)
    #expect(files(store) == intact)
    let array = store.appendingPathComponent("clip.0.retarget.rotations.f32")
    var flipped = try Data(contentsOf:array)
    flipped[flipped.count/2] ^= 1
    try flipped.write(to:array)
    let (repaired,_) = try MotionCache().read(project,train:false,derived:store,refresh:true)
    #expect(repaired.store == .written && repaired.pack(model:nil) == reference && files(store) == intact)
}

@Test func clipsAndMatchShareOneDerivedStore() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at:dir) }
    var project = Project()
    project.cleanFeet = true
    project.demoGetups = true
    project.marks = [Annotation(first:300,last:330,tag:"getup",left:nil,right:nil),
                     Annotation(first:10,last:20,tag:"",left:true,right:nil)]
    #expect(try DerivedStore.key(project) == DerivedStore.key(project.sourceTimeline))
    var untagged = project
    untagged.marks = [project.marks[1]]
    #expect(try DerivedStore.key(project) != DerivedStore.key(untagged))
    let file = dir.appendingPathComponent("Getups.nmotionproject")
    // Clips shows the uncut timeline. Match adds the recovery rows to the same prepared motion.
    #expect(try Engine.stage(project,page:1,mode:0,time:0.3,source:file).derived == .written)
    let stored = files(DerivedStore.directory(for:file))
    let match = try Engine.stage(project,page:2,mode:0,time:0.3,source:file)
    #expect(match.derived == .restored && files(DerivedStore.directory(for:file)) == stored)
    let cache = MotionCache()
    let (db,_) = try cache.read(project,train:false,derived:DerivedStore.directory(for:file),refresh:true)
    #expect(db.store == .restored && db.recovery != nil)
    #expect(db.pack(model:nil) == (try Database(project:project).pack(model:nil)))
}
