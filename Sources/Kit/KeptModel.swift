import Foundation

extension Project {
    /// Names the networks that these clips and settings train, in `TrainedResults`. The bytes of the clips count, their
    /// file names and identities don't, and neither does what only steers or shows the motion. Raise the number when
    /// the fit or `payload` changes.
    public func trainingKey() throws -> String {
        var inputs = MotionCache.key(self)
        inputs.name = ""
        inputs.trainingHistory = nil
        // The preparation needs to know that a clip is BVH, no more of its name.
        func kind(_ name: String?) -> String? { name?.lowercased().hasSuffix(".bvh") == true ? ".bvh" : nil }
        let first = inputs.input
        inputs.input = nil; inputs.inputName = kind(inputs.inputName)
        inputs.inputOrigin = nil; inputs.primaryClipID = nil
        let id = UUID(uuid:(0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))
        let more = inputs.additionalClips ?? []
        inputs.additionalClips = more.map { ClipInput(id:id,name:kind($0.name) ?? "",bytes:Data(),animation:$0.animation) }
        inputs.annotations = inputs.annotations?.map {
            Annotation(id:id,first:$0.first,last:$0.last,tag:$0.tag,left:$0.left,right:$0.right)
        }
        if let rig = inputs.retarget { inputs.retarget = RetargetBinding(filename:"",bytes:Data(),sha256:rig.sha256) }
        // Off and never touched are the same.
        for option in ["conditionedFit","cleanFeet","steadyFeet","demoGetups"] where inputs.values[option] == 0 {
            inputs.values[option] = nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let trainer = "nmotion.networks.1 prepared.\(DerivedStore.revision) support.\(FootDetection.supportRevision)"
        return try TrainedResults.key(trainer,[encoder.encode(inputs),first ?? Data()] + more.map(\.bytes))
    }
}

extension TrainedResults {
    /// Call it when an export that a person saved is in its place. Only these two hold the networks.
    public func exported(_ project: Project, choice: String) {
        guard choice == "Networks" || (choice == "Model" && project["learned"] > 0.5),
              let key = try? project.trainingKey() else { return }
        markExported(key)
    }

    func networks(for project: Project, on database: Database) -> MotionModel? {
        guard let key = try? project.trainingKey(), let bytes = payload(for:key) else { return nil }
        do { return try MotionModel(payload:bytes,database:database) }
        catch {
            setAside(key:key)
            return nil
        }
    }
}

extension MotionModel {
    /// Every bit of the fit, for `TrainedResults` only. Games get the format in NMOTION_FORMAT.md.
    func payload() -> Data {
        var data = Data()
        for network in [projector,stepper,decompressor] { data.network(network) }
        return data
    }

    init(payload: Data, database: Database) throws {
        var reader = PayloadReader(payload)
        let features = database.standardized[0].count, state = features+32
        projector = try reader.network(from:features,to:state)
        stepper = try reader.network(from:state,to:state)
        decompressor = try reader.network(from:state,to:database.vector(0).count)
        try reader.finish()
    }
}
