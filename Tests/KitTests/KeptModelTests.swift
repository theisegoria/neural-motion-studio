import Foundation
import Testing
@testable import StudioKit

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("kept-model-" + UUID().uuidString)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
    return url
}

/// One at a time: each fit keeps a thread busy, and other tests wait for theirs.
@Suite(.serialized) struct KeptModelTests {
    @Test(arguments:[false,true]) func keptModelHasEveryBit(_ conditioned: Bool) throws {
        let database = try Database(project:Project()), model = try MotionModel(database,conditioned:conditioned)
        let bytes = model.payload(), copy = try MotionModel(payload:bytes,database:database)
        #expect(copy.payload() == bytes)
        #expect(database.pack(model:copy) == database.pack(model:model))
        #expect(throws:StudioError.self) { try MotionModel(payload:bytes.dropLast(4),database:database) }
        #expect(throws:StudioError.self) { try MotionModel(payload:bytes + Data(count:4),database:database) }
    }

    @Test func finishedTrainingIsOnDiskBeforeTheComparison() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at:folder) }
        let results = TrainedResults(directory:folder,discard:{ _ in }), p = Project()
        // Cancelled right after the fit, while the controllers are compared.
        #expect(throws:CancellationError.self) {
            _ = try Engine.train(p,session:MotionCache(results:{ nil }),results:results) { progress,_,_ in
                if progress >= 0.86 { throw CancellationError() }
            }
        }
        let kept = try #require(results.entry(for:p.trainingKey()))
        #expect(kept.name == p.name && !kept.exported && kept.seconds > 0)

        // An edit drops the fit from memory. Going back to the old settings finds it on disk.
        let next = MotionCache(results:{ results })
        var edit = p
        edit["contact"] = 0.09
        _ = try next.read(edit,train:false)
        let found = try #require(try next.read(p,train:true).1)
        #expect(found.payload() == results.payload(for:try p.trainingKey()))

        var learned = p
        learned["learned"] = 0
        results.exported(learned,choice:"Model")
        #expect(results.entries.map(\.exported) == [false])
        learned["learned"] = 1
        results.exported(learned,choice:"Model")
        #expect(results.entries.map(\.exported) == [true])
    }

    @Test func keptModelIsUsedInsteadOfTraining() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at:folder) }
        let results = TrainedResults(directory:folder,discard:{ _ in }), p = Project()
        // The other fit under this key, so reading it back can't be mistaken for a training.
        let database = try Database(project:p), marked = try MotionModel(database,conditioned:true)
        results.store(marked.payload(),key:try p.trainingKey(),name:"Marked",seconds:1)
        let found = try #require(try MotionCache(results:{ results }).read(p,train:true).1)
        #expect(found.payload() == marked.payload())
        results.store(Data(count:64),key:try p.trainingKey(),name:"Damaged",seconds:1)
        #expect(results.networks(for:p,on:database) == nil)
        #expect(results.entries.isEmpty)
    }

    @Test func trainingKeyCountsWhatTheFitUses() throws {
        let p = Project(), key = try p.trainingKey()
        var same = p
        same.name = "Renamed"; same["speed"] = 2; same.lockControllerFeet = true; same.conditionedFit = false
        #expect(try same.trainingKey() == key)
        var other = p
        other["contact"] = 0.09
        #expect(try other.trainingKey() != key)
        other = p; other.conditionedFit = true
        #expect(try other.trainingKey() != key)

        // The clips count, not the names of their files or when they were added.
        func clips(_ name: String,_ bytes: String) -> Project {
            var p = Project()
            p.input = Data("HIERARCHY one".utf8); p.inputName = name
            p.additionalClips = [ClipInput(name:name,bytes:Data(bytes.utf8))]
            return p
        }
        #expect(try clips("a.bvh","HIERARCHY two").trainingKey() == clips("b.BVH","HIERARCHY two").trainingKey())
        #expect(try clips("a.bvh","HIERARCHY two").trainingKey() != clips("a.bvh","HIERARCHY three").trainingKey())
    }

    @Test func trainCommandKeepsAnExistingModel() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at:folder) }
        let source = folder.appendingPathComponent("walk.nmotionproject"), model = folder.appendingPathComponent("walk.nmotion")
        let project = try Project().encoded(), old = Data("trained before".utf8)
        try project.write(to:source)
        try old.write(to:model)
        #expect(throws:StudioError.self) { try Engine.run(["train",source.path,"--out",model.path]) }
        #expect(throws:StudioError.self) { try Engine.run(["train",source.path,"--out",model.path,"--conditioned"]) }
        #expect(try Data(contentsOf:model) == old)
        #expect(throws:StudioError.self) { try Engine.run(["train",source.path,"--out",source.path,"--force"]) }
        #expect(try Data(contentsOf:source) == project)
        #expect(try Engine.run(["train",source.path,"--out",model.path,"--force"]).hasSuffix("frames"))
        #expect(try Data(contentsOf:model) != old)
        #expect(try FileManager.default.contentsOfDirectory(atPath:folder.path).count == 2)
    }

    @Test func modelThatAppearedMeanwhileIsNotReplaced() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at:folder) }
        let model = folder.appendingPathComponent("walk.nmotion"), other = Data("other".utf8), mine = Data("mine".utf8)
        let report = try ModelOutput.write(to:model,source:folder.appendingPathComponent("walk.nmotionproject"),force:false) { file in
            try other.write(to:model)
            try mine.write(to:file)
        }
        #expect(report.hasPrefix("walk-2.nmotion"))
        #expect(try Data(contentsOf:model) == other)
        #expect(try Data(contentsOf:folder.appendingPathComponent("walk-2.nmotion")) == mine)
    }
}
