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
