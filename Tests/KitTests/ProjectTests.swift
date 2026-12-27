import Foundation
import Testing
@testable import StudioKit

@Test func projectRoundTrip() throws {
    let document = Project()
    let data = try document.encoded()
    #expect(try Project.read(data) == document)
    let bad = String(decoding: data, as: UTF8.self).replacingOccurrences(of: Studio.identifier, with: "foreign.app")
    #expect(throws: StudioError.self) { try Project.read(Data(bad.utf8)) }
    #expect(throws: (any Error).self) { try Project.read(data.prefix(5)) }
}

@Test func exampleBuildsGeometry() throws {
    let preview = try Engine.preview(Project(), mode: 0, time: 0.25)
    #expect(!preview.mesh.vertices.isEmpty)
    #expect(preview.mesh.vertices.count.isMultiple(of: 3))
    #expect(!preview.metrics.isEmpty)
    #expect(preview.mesh.vertices.allSatisfy { v in
        (0..<3).allSatisfy { v.position[$0].isFinite && v.color[$0].isFinite && v.normal[$0].isFinite }
    })
}

@Test func editingCommandsPreserveLinkedHistoryAndExistingOutputs() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let source = root.appendingPathComponent("Source.nmotionproject")
    let rig = root.appendingPathComponent("Target.json")
    let original = Project()
    let bytes = try original.encoded()
    try bytes.write(to: source)
    _ = try Engine.run(["rig", source.path, "--out", rig.path])
    let pin = try HistoryReference.make(file: rig, relativeTo: source, kind: "rig", role: "target")
    var history = try HistoryTimeline(data: bytes, tool: Studio.cli)
    history.enable()
    try history.link(pin)
    let archive = try history.encoded()
    try archive.write(to: source)
    let edits = [
        ["mirror"], ["clean"], ["retarget", rig.path], ["lock-feet"],
        ["fit-mode", "--conditioned"], ["getups"], ["tag-getup", "20", "59"]
    ]
    for edit in edits {
        let result = root.appendingPathComponent(edit[0] + ".nmotionproject")
        let args = [edit[0], source.path] + Array(edit.dropFirst()) + ["--out", result.path]
        _ = try Engine.run(args)
        let saved = try Data(contentsOf: result)
        var copy = try HistoryTimeline(data: saved, tool: Studio.cli)
        #expect(copy.enrolled && copy.projectId == history.projectId)
        #expect(copy.references == [pin] && copy.cursor == history.cursor + 1)
        let changed = copy.current
        #expect(try Project.read(changed) != original)
        try copy.undo()
        #expect(copy.current == bytes && copy.references == [pin])
        try copy.redo()
        #expect(copy.current == changed)
        #expect(throws: (any Error).self) { try Engine.run(args) }
        #expect(try Data(contentsOf: result) == saved)
        #expect(try Data(contentsOf: source) == archive)
    }
    #expect(try !files.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".motion-edit-") })
}

@Test func editingCommandsKeepRedoOnNoOpAndRejectDetachedOrDamagedHistory() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let elsewhere = root.appendingPathComponent("Elsewhere")
    try files.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let source = root.appendingPathComponent("Source.nmotionproject")
    let result = root.appendingPathComponent("Copy.nmotionproject")
    let detached = elsewhere.appendingPathComponent("Copy.nmotionproject")
    var p = Project()
    let bytes = try p.encoded() + Data("\n".utf8)
    var timeline = try HistoryTimeline(data: bytes, tool: Studio.cli)
    timeline.enable()
    p.name = "Retained redo"
    try timeline.record(p.encoded(), op: "Rename")
    try timeline.undo()
    let archive = try timeline.encoded()
    try archive.write(to: source)
    _ = try Engine.run(["fit-mode", source.path, "--original", "--out", result.path])
    #expect(try Data(contentsOf: result) == archive)
    #expect(throws: StudioError.self) {
        try Engine.run(["mirror", source.path, "--out", detached.path])
    }
    #expect(!files.fileExists(atPath: detached.path))
    var object = try #require(JSONSerialization.jsonObject(with: archive) as? [String: Any])
    object["name"] = "Mismatched visible payload"
    let damaged = try JSONSerialization.data(withJSONObject: object)
    try damaged.write(to: source)
    let rejected = root.appendingPathComponent("Rejected.nmotionproject")
    #expect(throws: HistoryError.self) {
        try Engine.run(["mirror", source.path, "--out", rejected.path])
    }
    #expect(!files.fileExists(atPath: rejected.path))
    #expect(try Data(contentsOf: source) == damaged)
}

@Test func motionExportsProtectUndoRedoBundlesAndPreparedMotion() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("Scan")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let source = root.appendingPathComponent("Source.nmotionproject")
    let rig = root.appendingPathComponent("Target.json")
    let manifest = folder.appendingPathComponent("manifest.json")
    let marker = Data("original".utf8)
    try marker.write(to: rig)
    try marker.write(to: manifest)
    let p = Project()
    var history = try HistoryTimeline(data: p.encoded(), tool: Studio.cli)
    history.enable()
    try history.link(.make(file: folder, relativeTo: source, kind: "bundle", role: "clip"))
    try history.unlink(role: "clip")
    try history.link(.make(file: rig, relativeTo: source, kind: "rig", role: "target"))
    try history.undo()
    #expect(history.references.isEmpty)
    let bytes = try history.encoded()
    try bytes.write(to: source)
    let alias = root.appendingPathComponent("Alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    let store = DerivedStore.directory(for: source)
    try fm.createDirectory(at: store, withIntermediateDirectories: false)
    let sidecar = store.appendingPathComponent("original.bin")
    try marker.write(to: sidecar)
    let other = root.appendingPathComponent("Other.NMotionProject")
    try marker.write(to: other)
    for target in [rig, manifest, alias.appendingPathComponent("new.json"), sidecar, other] {
        #expect(throws: StudioError.self) { try Engine.run(["rig", source.path, "--out", target.path]) }
        #expect(throws: StudioError.self) { try Engine.exportChoice(p, name: "Database", to: target, source: source) }
    }
    #expect(throws: StudioError.self) { try Engine.run(["features", source.path, "--out", rig.path]) }
    #expect(throws: StudioError.self) { try Engine.export(p, to: rig, source: source) }
    let shortcut = folder.appendingPathComponent("linked.nmotionproject")
    try fm.createSymbolicLink(at: shortcut, withDestinationURL: source)
    #expect(throws: StudioError.self) { try Engine.run(["rig", shortcut.path, "--out", rig.path]) }
    for target in [rig, manifest, sidecar, other] { #expect(try Data(contentsOf: target) == marker) }
    #expect(!fm.fileExists(atPath: folder.appendingPathComponent("new.json").path))
    #expect(try Data(contentsOf: source) == bytes)
    let result = root.appendingPathComponent("New.json")
    _ = try Engine.run(["rig", source.path, "--out", result.path])
    #expect(try Data(contentsOf: result).count > marker.count)
}

@Test @MainActor func motionEditorRechecksLiveLinksAndOutputIdentityBeforePublication() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let source = root.appendingPathComponent("Source.nmotionproject")
    let result = root.appendingPathComponent("metrics.jsonl")
    let old = Data("old".utf8), replacement = Data("new".utf8), data = Data("generated".utf8)
    try old.write(to: result)
    let project = try Project().encoded()
    try project.write(to: source)
    var live = try HistoryTimeline(data: project, tool: Studio.cli)
    live.enable()
    try live.link(.make(file: result, relativeTo: source, kind: "stats", role: "review"))
    let linked = live
    var reads = 0
    do {
        try await Engine.writeEditorExport(to: result, document: {
            reads += 1
            return (source, reads == 1 ? nil : linked)
        }) { try data.write(to: $0) }
        Issue.record("A newly linked output was replaced.")
    } catch is StudioError {}
    #expect(reads == 2)
    #expect(try Data(contentsOf: result) == old)
    do {
        try await Engine.writeEditorExport(to: result, document: { (source, nil) }) {
            try data.write(to: $0)
            try replacement.write(to: result, options: .atomic)
        }
        Issue.record("The intervening file was replaced.")
    } catch is StudioError {}
    #expect(try Data(contentsOf: result) == replacement)
    do {
        try await Engine.writeEditorExport(to: result, document: { (source, nil) }) {
            try data.write(to: $0)
            await Task.yield()
            throw CancellationError()
        }
        Issue.record("Cancellation did not stop the export.")
    } catch is CancellationError {}
    #expect(try Data(contentsOf: result) == replacement)
    try await Engine.writeEditorExport(to: result, document: { (source, nil) }) { try data.write(to: $0) }
    #expect(try Data(contentsOf: result) == data)
    let bundle = root.appendingPathComponent("Runtime")
    try await Engine.writeEditorExport(to: bundle, document: { (source, nil) }) { path in
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try data.write(to: path.appendingPathComponent("model"))
    }
    #expect(try Data(contentsOf: bundle.appendingPathComponent("model")) == data)
    #expect(try !fm.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".motion-export-") })
}
