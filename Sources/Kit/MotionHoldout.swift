import Foundation
import simd
internal import CMotion

/// Fit once, then read independent recordings. This code deliberately does
/// not use MotionCache, the test set's normalization, or its search index.
enum MotionHoldout {
    struct Identity: Encodable {
        let id: String
        let frames: Int
        let posesSHA256, contactsSHA256: String
        /// Inclusive coordinates on the editable Clips timeline for tagged subsets.
        let sourceFirst, sourceLast: Int?
    }

    struct Take {
        let db: Database
        let ids: [Identity]
        let parents: Set<String>

        init(_ db: Database, labels: [String], origins: [String]) throws {
            guard labels.count == db.clip.segments.count, !origins.isEmpty,
                  Set(origins).count == origins.count else {
                throw StudioError("Repeated input or inconsistent clip boundaries.")
            }
            self.db = db
            parents = Set(origins)
            var first = 0, ids = [Identity]()
            for (index,end) in db.clip.segments.enumerated() {
                var poses = Data(), contacts = Data()
                for f in first..<end {
                    poses.floats(db.clip.poses[f].vector)
                    contacts.integer(Int(db.phase(f)))
                }
                ids.append(.init(id:labels[index],frames:end-first,
                                 posesSHA256:RetargetBinding.hash(poses),contactsSHA256:RetargetBinding.hash(contacts),
                                 sourceFirst:db.clip.sourceRows?[first],sourceLast:db.clip.sourceRows?[end-1]))
                first = end
            }
            guard Set(ids.map(\.posesSHA256)).count == ids.count else {
                throw StudioError("Duplicate motion in the same partition.")
            }
            self.ids = ids
        }

        static func read(_ p: Project, tag: String) throws -> Take {
            guard !p.hasGetups else { throw StudioError("Use locomotion clips without tagged recovery for holdout.") }
            var origins = p.input == nil ? ["Switchback"] : [String]()
            for input in p.clipInputs {
                let hash = RetargetBinding.hash(input.bytes)
                // Several animations of one file have one origin.
                if input.animation == nil || !origins.contains(hash) { origins.append(hash) }
            }
            let db = try Database(project:p)
            return try Take(db,labels:db.clip.segments.indices.map { "\(tag)-\($0+1)" },origins:origins)
        }

        /// Split only after validating the source as a unit. Preserve the contact
        /// decisions from the complete recording, including manual overrides.
        func interval(_ index: Int) throws -> Database {
            guard ids.count > 1 else { return db }
            let clip = db.clip
            let end = clip.segments[index], range = clip.starts[end-1]..<end
            let cut = try Clip(names:clip.names,parents:clip.parents,poses:Array(clip.poses[range]))
                .assigningFeet(clip.feet)
            return Database(cut,threshold:0,mask:db.contacts.map { Array($0[range]) })
        }
    }

    struct Audit: Codable, Equatable {
        let fitMethod: String?
        let fitFrames, joints, trainingRows, augmentedRows: Int
        let trainingRowsSHA256, augmentedRowsSHA256, normalizationSHA256: String
        let databaseSHA256, learnedSHA256: String
    }

    struct Fit {
        let train: Take
        let model: MotionModel
        let database, learned: Data
        let audit: Audit

        init(_ train: Take, conditioned: Bool = false) throws {
            self.train = train
            let db = train.db
            var ids = [Int](), augmented = [Int]()
            model = try MotionModel(db,conditioned:conditioned,audit:{ ids = $0; augmented = $1 })
            guard !ids.isEmpty, !augmented.isEmpty,
                  ids.allSatisfy({ db.features.indices.contains($0) && $0+1 <= db.clip.ends[$0] }),
                  augmented.allSatisfy(db.features.indices.contains) else {
                throw StudioError("Training selected an invalid row or crossed a segment.")
            }
            func hashRows(_ rows: [Int]) -> String {
                var bytes = Data()
                for row in rows { bytes.integer(row) }
                return RetargetBinding.hash(bytes)
            }
            database = db.pack(model:nil)
            learned = db.pack(model:model)
            var normalization = Data()
            normalization.floats(db.mean + db.invSD)
            audit = .init(fitMethod:conditioned ? "conditioned":nil,
                          fitFrames:db.features.count,joints:db.clip.names.count,
                          trainingRows:ids.count,augmentedRows:augmented.count,
                          trainingRowsSHA256:hashRows(ids),augmentedRowsSHA256:hashRows(augmented),
                          normalizationSHA256:RetargetBinding.hash(normalization),
                          databaseSHA256:RetargetBinding.hash(database),learnedSHA256:RetargetBinding.hash(learned))
        }
    }

    struct Split {
        private var origins, clips: Set<String>
        init(_ fit: Take) {
            origins = fit.parents
            clips = Set(fit.ids.map(\.posesSHA256))
        }

        mutating func admit(_ take: Take, against fit: Take) throws {
            let a = fit.db.clip, b = take.db.clip
            guard take.parents.count == 1, take.ids.count == 1 || b.sourceRows != nil else {
                throw StudioError("Supply one source recording per test project. It can have several tagged ranges.")
            }
            let hashes = take.ids.map(\.posesSHA256)
            guard origins.isDisjoint(with:take.parents), clips.isDisjoint(with:hashes) else {
                throw StudioError("Repeated recording. Use a different take, not another edit of the same input.")
            }
            guard a.names == b.names, a.parents == b.parents, a.feet == b.feet,
                  b.segments.allSatisfy({ end in
                    let start = b.starts[end-1]
                    return a.names.indices.dropFirst().allSatisfy {
                        simd_distance(a.poses[0].t[$0],b.poses[start].t[$0]) <= 0.0001
                    }
                  }) else {
                throw StudioError("Fit and test rigs must share joint names, hierarchy, feet and first-frame offsets.")
            }
            origins.formUnion(take.parents)
            clips.formUnion(hashes)
        }
    }

    struct Score: Encodable {
        let samples: Int
        let meanJointMeters, p95JointMeters, maxJointMeters, meanJointDegrees: Double
        let worstTargetFrame: Int
    }

    struct Errors {
        var distances = [Float]()
        var sum = 0.0, angles = 0.0
        var peak: Float = -1
        var worst = 0, count = 0

        mutating func record(_ pose: Pose, _ expected: Pose, parents: [Int], frame: Int) throws {
            let actual = pose.world(parents)
            for j in parents.indices {
                let d = simd_distance(actual.t[j],expected.t[j])
                let delta = actual.q[j] * expected.q[j].inverse
                let radians = 2*atan2(simd_length(delta.imag),abs(delta.real))
                guard d.isFinite, radians.isFinite else { throw StudioError("Nonfinite holdout prediction.") }
                if d > peak { peak = d; worst = frame }
                distances.append(d)
                sum += Double(d)
                angles += Double(radians)
            }
            count += 1
        }

        func score() -> Score? {
            guard count > 0 else { return nil }
            let n = distances.count
            return Score(samples:count,meanJointMeters:sum/Double(n),
                         p95JointMeters:Double(distances.sorted()[(95*n-1)/100]),
                         maxJointMeters:Double(peak),meanJointDegrees:angles*180/(.pi*Double(n)),worstTargetFrame:worst)
        }
    }

    struct Prediction: Encodable {
        let stride: Int
        let nearest, learned: Score
        let rollout10, rollout30, rollout60: Score?
        let cNearestRowDisagreements: Int
        let cMaxLearnedComponentDifference: Float
        let streamingDatabase, streamingLearned: Tracking
    }

    /// Reference-conditioned, including measured future travel. Report this
    /// separately from the causal playback with no reference pose feedback.
    static func predict(_ fit: Fit, _ observed: Database) throws -> Prediction {
        let train = fit.train.db
        let parents = observed.clip.parents, width = 7*parents.count
        let gap = max(1,(observed.features.count+599)/600)
        var classical = Errors(), horizon = [Errors](repeating:Errors(),count:4)
        var mismatch = 0, peak: Float = 0
        try fit.database.withUnsafeBytes { dbBytes in
            try fit.learned.withUnsafeBytes { netBytes in
                var db = nmotion(), net = nmotion()
                guard nmotion_open(&db,dbBytes.baseAddress,dbBytes.count) == 1,
                      nmotion_open(&net,netBytes.baseAddress,netBytes.count) == 1 else {
                    throw StudioError("Cannot reopen the fitted NMOT files.")
                }
                var out = [Float](repeating:0,count:width)
                for f in stride(from:0,to:observed.features.count,by:gap) {
                    try Task.checkCancellation()
                    let row = observed.features[f]
                    let x = row.indices.map { (row[$0]-train.mean[$0])*train.invSD[$0] }
                    let nearest = train.nearest(x,emphasis:0.9)
                    let cRow = nmotion_nearest(&db,x,0.9,&out,nil)
                    guard cRow >= 0 else { throw StudioError("No finite nearest row.") }
                    if cRow != nearest { mismatch += 1 }
                    for (k,step) in [0,10,30,60].enumerated() {
                        guard f+step <= observed.clip.ends[f], step == 0 || (f/gap)%10 == 0 else { continue }
                        let target = Pose.from(observed.vector(f+step)).world(parents)
                        if step == 0 {
                            try classical.record(Pose.from(train.vector(nearest)),target,parents:parents,frame:f)
                        }
                        let value = fit.model.predict(x,steps:step)
                        try horizon[k].record(value,target,parents:parents,frame:f+step)
                        if step == 0 {
                            guard nmotion_predict(&net,x,0,&out)==1 else { throw StudioError("Invalid portable prediction.") }
                            for (a,b) in zip(value.vector,out) { peak = max(peak,abs(a-b)) }
                        }
                    }
                }
            }
        }
        guard let nearest = classical.score(), let learned = horizon[0].score() else {
            throw StudioError("No held-out rows.")
        }
        return Prediction(stride:gap,nearest:nearest,learned:learned,rollout10:horizon[1].score(),
                          rollout30:horizon[2].score(),rollout60:horizon[3].score(),
                          cNearestRowDisagreements:mismatch,cMaxLearnedComponentDifference:peak,
                          streamingDatabase:try track(fit,observed,learned:false),
                          streamingLearned:try track(fit,observed,learned:true))
    }

    struct Result: Encodable {
        let partition: String
        let take: Identity
        let predictions: Prediction
    }

    struct Run: Encodable {
        let rig: String
        let training: [Identity]
        let audit: Audit
        let inSample: Prediction
        let takes: [Result]
        let playback: [Playback]
    }

    struct Report: Encodable {
        let format = "nmotion.holdout"
        let version = 1
        let playbackComplete: Bool
        let runs: [Run]

        init(runs: [Run]) {
            self.runs = runs
            playbackComplete = runs.allSatisfy { run in
                run.playback.count == 4 && run.playback.allSatisfy {
                    $0.stopped == nil && $0.completedTicks == 360 && $0.contactPairs == 345
                }
            }
        }
    }

    static func run(_ train: Take, rig: String, partitions: [String], conditioned: Bool = false,
                    load: (Int) throws -> Take) throws -> Run {
        let fit = try Fit(train,conditioned:conditioned)
        var split = Split(train), results = [Result]()
        for i in partitions.indices {
            let test = try load(i)
            try split.admit(test,against:train)
            for index in test.ids.indices {
                try Task.checkCancellation()
                results.append(.init(partition:partitions[i],take:test.ids[index],
                                     predictions:try predict(fit,test.interval(index))))
            }
        }
        return Run(rig:rig,training:train.ids,audit:fit.audit,inSample:try predict(fit,train.db),
                   takes:results,playback:try playback(fit))
    }

    static func command(_ arguments: [String]) throws -> String {
        if arguments == ["--stance-study","--csv"] { return try StanceSummary.csv() }
        var args = arguments
        let conditioned = args.last == "--conditioned"
        if conditioned { args.removeLast() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        if args.first == "--exports" {
            guard !conditioned else { throw StudioError("An exported controller already has a fixed fit.") }
            return String(decoding: try encoder.encode(exported(Array(args.dropFirst()))), as: UTF8.self)
        }
        if args == ["--stance-study"] {
            return String(decoding:try encoder.encode(stanceStudy(conditioned:conditioned)),as:UTF8.self)
        }
        let runs: [Run]
        if args == ["--tag-study"] {
            runs = try taggedStudy(conditioned:conditioned)
        } else if args == ["--synthetic"] || args == ["--confirmation"] {
            runs = try [false,true].map { try generatedRun(target:$0,conditioned:conditioned,
                                                            confirmation:args == ["--confirmation"]) }
        } else {
            guard (2...17).contains(args.count), !args.contains(where:{ $0.hasPrefix("--") }) else {
                throw StudioError("Use holdout --synthetic, --confirmation, --tag-study, --stance-study or fit.nmotionproject test.nmotionproject. Append --conditioned to select the conditioned fit.")
            }
            func project(_ index: Int) throws -> Project {
                try Project.read(Data(contentsOf:URL(fileURLWithPath:args[index])))
            }
            let p = try project(0)
            runs = [try run(Take.read(p,tag:"fit"),rig:"project",
                            partitions:Array(repeating:"test",count:args.count-1),
                            conditioned:conditioned || p.conditionedFit) { i in
                try Take.read(project(i+1),tag:"test-\(i+1)")
            }]
        }
        return String(decoding:try encoder.encode(Report(runs:runs)),as:UTF8.self)
    }
}

extension MotionHoldout {
    struct ExportTake: Encodable {
        let take: Identity
        let database, learned: Score
        let streamingDatabase, streamingLearned: Tracking
        /// Includes host queries, playback, hashing and comparison work.
        let databasePlaybackSeconds, learnedPlaybackSeconds: Double
    }

    struct ExportReport: Encodable {
        let format = "nmotion.export-holdout/1"
        let databaseSHA256, learnedSHA256: String
        let playback: PlaybackSettings
        let takes: [ExportTake]
    }

    /// Reopen the exact two user-selected files without running the fitter. Check the fit
    /// project's rows, joint order, segment boundaries and normalization before a C call.
    static func exported(_ args: [String]) throws -> ExportReport {
        guard (4...19).contains(args.count), !args.contains(where: { $0.hasPrefix("--") }) else {
            throw StudioError("Use holdout --exports database.nmotion learned.nmotion fit.nmotionproject test.nmotionproject …")
        }
        func data(_ i: Int) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: args[i])) }
        let database = try data(0), learned = try data(1)
        let project = try Project.read(data(2))
        let train = try Take.read(project, tag: "fit")
        let settings = PlaybackSettings(project)
        let metadataEnd = 32 + train.db.featureMetadata().count
        guard database == train.db.pack(model: nil), learned.count >= metadataEnd,
              database.prefix(8) == learned.prefix(8), database[12..<metadataEnd] == learned[12..<metadataEnd] else {
            throw StudioError("The exported model, database and fit project do not describe the same motion.")
        }
        var split = Split(train), results = [ExportTake]()
        try database.withUnsafeBytes { dbBytes in
            try learned.withUnsafeBytes { netBytes in
                var db = nmotion(), net = nmotion()
                guard nmotion_open(&db, dbBytes.baseAddress, dbBytes.count) == 1, db.learned == 0,
                      nmotion_open(&net, netBytes.baseAddress, netBytes.count) == 1, net.learned == 1 else {
                    throw StudioError("Cannot reopen the supplied database and learned controller.")
                }
                var normalized = [Float](repeating: 0, count: 27)
                var out = [Float](repeating: 0, count: train.db.clip.names.count * 7)
                for i in 3..<args.count {
                    let take = try Take.read(Project.read(data(i)), tag: "test-\(i-2)")
                    try split.admit(take, against: train)
                    for j in take.ids.indices {
                        let observed = try take.interval(j), parents = observed.clip.parents
                        var nearest = Errors(), predicted = Errors()
                        for f in observed.features.indices {
                            try Task.checkCancellation()
                            let target = Pose.from(observed.vector(f)).world(parents)
                            nmotion_normalize(&db, observed.features[f], &normalized)
                            guard normalized.allSatisfy(\.isFinite),
                                  nmotion_nearest_weighted(&db, normalized, settings.weights, &out, nil) >= 0,
                                  out.allSatisfy(\.isFinite) else {
                                throw StudioError("Invalid nearest-neighbour output at frame \(f).")
                            }
                            try nearest.record(Pose.from(out), target, parents: parents, frame: f)
                            guard nmotion_predict(&net, normalized, 0, &out) == 1, out.allSatisfy(\.isFinite) else {
                                throw StudioError("Invalid learned output at frame \(f).")
                            }
                            try predicted.record(Pose.from(out), target, parents: parents, frame: f)
                        }
                        guard let a = nearest.score(), let b = predicted.score(),
                              a.samples == take.ids[j].frames, b.samples == a.samples else {
                            throw StudioError("Incomplete coverage of the reserved take.")
                        }
                        let clock = ContinuousClock(), start = clock.now
                        let classic = try track(database, train: train.db, observed: observed, learned: false,
                                                limit: a.samples, settings: settings)
                        let middle = clock.now
                        let network = try track(learned, train: train.db, observed: observed, learned: true,
                                                limit: b.samples, settings: settings)
                        let end = clock.now
                        guard classic.error.samples == a.samples, network.error.samples == b.samples,
                              classic.contact.pairs == network.contact.pairs else {
                            throw StudioError("Unequal streaming playback coverage.")
                        }
                        results.append(.init(take: take.ids[j], database: a, learned: b,
                                             streamingDatabase: classic, streamingLearned: network,
                                             databasePlaybackSeconds: (middle - start) / .seconds(1),
                                             learnedPlaybackSeconds: (end - middle) / .seconds(1)))
                    }
                }
            }
        }
        return ExportReport(databaseSHA256: RetargetBinding.hash(database), learnedSHA256: RetargetBinding.hash(learned),
                            playback: settings, takes: results)
    }
}
