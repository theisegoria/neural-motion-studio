import Foundation
import simd

struct Database: Sendable {
    let clip: Clip
    let features: [[Float]]
    let contacts: [[Float]]
    let contactStarts: [[Int]]
    let landings: [[SIMD3<Float>]]
    let stageSupports: [Int: StageSupports]
    var stanceGuide: StanceGuide
    /// Present only when a tag cut can shorten a marked support interval.
    var selectedClock: FootClock?
    let parentWords: [UInt32]
    let fixedOffsets: [Float]
    let cleanup: FootCleanupReport?
    let retarget: RetargetReport?
    let mean: [Float]
    let invSD: [Float]
    let standardized: [[Float]]
    let index: SearchIndex
    var recovery: Data?
    /// How the derived store beside the project took part, when one was requested.
    var store: DerivedUse?

    /// `derived` names a directory written by `DerivedStore`. A current store supplies
    /// the cleaned or retargeted poses. Anything else is ignored and recomputed.
    /// With `refresh`, motion that had to be computed is written back to `derived`.
    init(project: Project, derived: URL? = nil, refresh: Bool = false) throws {
        let source = try Database(source:project,derived:derived,refresh:refresh)
        let ordinary = project.hasGetups ? try RecoverySet.build(source,project:project) : source
        if let tag = project.matchTag {
            self = try ordinary.selectingTag(tag, in: project)
        } else {
            self = ordinary
        }
        store = source.store
    }

    /// Source motion with its contact mask and each derived stage.
    struct Prepared {
        let source: Clip
        let mask: [[Float]]
        var cleaned: Clip?
        var cleanup: FootCleanupReport?
        var retargeted: Clip?
        var report: RetargetReport?
        var store: DerivedUse?
        var clip: Clip { retargeted ?? cleaned ?? source }
    }

    static func prepare(_ project: Project, derived: URL? = nil, refresh: Bool = false) throws -> Prepared {
        let source = try Clip.load(project)
        let world = source.poses.map { $0.world(source.parents) }
        let mask = contactMask(source,world,Float(project["contact"]),project.marks,steady:project.steadyFeet)
        var result = Prepared(source:source,mask:mask)
        func compute(_ result: inout Prepared) throws {
            if project.cleanFeet {
                let cleaned = try FootCleanup.apply(source,world:world,mask:mask)
                result.cleaned = cleaned.clip
                result.cleanup = cleaned.report
            }
            if let binding = project.retarget {
                let transfer = try Retarget.apply(result.clip,to:binding.decode(),project:project,mask:mask)
                result.retargeted = transfer.0
                result.report = transfer.1
            }
        }
        if let derived, refresh, project.cleanFeet || project.retarget != nil {
            try DerivedStore.refresh(&result,project:project,at:derived,compute:compute)
            return result
        }
        if let derived, DerivedStore.restore(&result,project:project,from:derived) {
            result.store = .restored
            return result
        }
        try compute(&result)
        return result
    }

    private init(source project: Project, derived: URL?, refresh: Bool) throws {
        let threshold = Float(project["contact"])
        guard project.cleanFeet || project.retarget != nil else {
            self.init(try Clip.load(project),threshold:threshold,annotations:project.marks,steady:project.steadyFeet)
            return
        }
        let prepared = try Self.prepare(project,derived:derived,refresh:refresh)
        self.init(prepared.clip,threshold:threshold,mask:prepared.mask,cleanup:prepared.cleanup,retarget:prepared.report)
        store = prepared.store
    }

    static func contactMask(_ clip: Clip,_ joints: [Pose],_ threshold: Float,_ annotations: [Annotation],
                            steady: Bool = false) -> [[Float]] {
        var contacts = steady ? FootDetection.steady(clip,world:joints,clearance:threshold)
                              : heightContacts(clip,joints,threshold)
        for mark in annotations where mark.valid && mark.first < joints.count {
            for i in mark.first...min(mark.last,joints.count-1) {
                if let left = mark.left { contacts[0][i] = left ? 1 : 0 }
                if let right = mark.right { contacts[1][i] = right ? 1 : 0 }
            }
        }
        return contacts
    }

    private static func heightContacts(_ clip: Clip,_ joints: [Pose],_ threshold: Float) -> [[Float]] {
        let ground = joints.lazy.map { min($0.t[clip.feet[0]].y, $0.t[clip.feet[1]].y) }.min()!
        var contacts = Array(repeating:[Float](repeating:0,count:joints.count),count:2)
        for f in joints.indices {
            let left = max(clip.starts[f], f-1), right = min(f+1, clip.ends[f])
            for (side,j) in clip.feet.enumerated() {
                let speed = (joints[right].t[j].y - joints[left].t[j].y) * (60 / Float(right-left))
                if joints[f].t[j].y - ground <= threshold && abs(speed) < 0.65 { contacts[side][f] = 1 }
            }
        }
        return contacts
    }

    init(_ clip: Clip, threshold: Float, annotations: [Annotation] = [], mask: [[Float]]? = nil, cleanup: FootCleanupReport? = nil, retarget: RetargetReport? = nil, steady: Bool = false) {
        self.clip = clip
        self.cleanup = cleanup
        self.retarget = retarget
        let joints = clip.poses.map { $0.world(clip.parents) }
        contacts = mask ?? Self.contactMask(clip,joints,threshold,annotations,steady:steady)
        contactStarts = Self.contactStarts(contacts,clip)
        landings = Self.landings(contacts,clip,joints)
        stageSupports = StageSupports.measure(clip, joints, contactStarts, landings)
        parentWords = clip.parents.map { UInt32($0+1) }
        let bind = clip.poses[0].t
        let rigid = clip.poses.allSatisfy { pose in
            bind.indices.dropFirst().allSatisfy { simd_distance_squared(pose.t[$0],bind[$0]) <= 1e-12 }
        }
        fixedOffsets = rigid ? bind.flatMap { [$0.x,$0.y,$0.z] }:[]
        let up = V3(0,1,0), front = V3(0,0,1)
        let headings = joints.map {
            let v = $0.q[0].act(front)
            return gaitRotation(angle: atan2(v.x, v.z), axis: up)
        }
        var raw = [[Float]]()
        func components(_ p: V3) -> [Float] { [p.x, p.y, p.z] }
        for f in joints.indices {
            let left = max(clip.starts[f], f-1), right = min(f+1, clip.ends[f])
            let inv = headings[f].inverse
            let root = joints[f].t[0]
            func velocity(_ j: Int) -> V3 {
                inv.act(joints[right].t[j] - joints[left].t[j]) * (60 / Float(right-left))
            }
            var x = [Float]()
            for j in clip.feet { x += components(inv.act(joints[f].t[j]-root)) }
            for j in clip.feet { x += components(velocity(j)) }
            x += components(velocity(0))
            let future = [20,40,60].map { min(f+$0,clip.ends[f]) }
            for i in future {
                let p = inv.act(joints[i].t[0] - root)
                x += [p.x,p.z]
            }
            for i in future {
                let d = inv.act(headings[i].act(front))
                x += [d.x,d.z]
            }
            raw.append(x)
        }
        var center = [Float](repeating: 0,count: 27)
        var scale = center
        for x in raw { for i in 0..<27 { center[i] += x[i] / Float(raw.count) } }
        for x in raw { for i in 0..<27 { let d = x[i]-center[i]; scale[i] += d*d / Float(raw.count) } }
        scale = scale.map { 1 / max(0.08, sqrt($0)) }
        features = raw
        stanceGuide = StanceGuide(features:raw,contacts:contacts,ends:clip.ends)
        mean = center; invSD = scale
        standardized = raw.map { row in (0..<27).map { (row[$0]-center[$0]) * scale[$0] } }
        index = SearchIndex(standardized)
    }

    func query(frame: Int, project: Project) -> [Float] {
        var x = features[frame]
        if project.guideStance { guide(&x,at:frame) }
        let angle = Float(project["turn"]) * .pi / 180
        for t in 0..<3 {
            let fraction = Float(t+1)/3, yaw = angle * fraction, distance = Float(project["speed"]) * fraction
            x[15+2*t] = distance * sin(yaw*0.5)
            x[16+2*t] = distance * cos(yaw*0.5)
            x[21+2*t] = sin(yaw)
            x[22+2*t] = cos(yaw)
        }
        return (0..<27).map { (x[$0]-mean[$0]) * invSD[$0] }
    }

    func nearest(_ query: [Float], emphasis: Float) -> Int {
        index.search(standardized,query,Array(repeating:1,count:15) + Array(repeating:emphasis,count:12))
    }

    func vector(_ frame: Int) -> [Float] {
        var p = clip.poses[frame]
        p.t[0].x = 0; p.t[0].z = 0
        let forward = p.q[0].act(V3(0,0,1))
        p.q[0] = gaitRotation(angle: -atan2(forward.x,forward.z), axis: V3(0,1,0)) * p.q[0]
        for j in p.q.indices where simd_dot(p.q[j].vector, clip.poses[0].q[j].vector) < 0 {
            p.q[j] = Q(vector: -p.q[j].vector)
        }
        return p.vector
    }

    typealias Sample = (pose: Pose, source: Int, features: [Float])
    typealias LockedSample = (raw: Sample, pose: Pose, limited: Int, drop: Float)

    func sample(frame: Int, project: Project, model: MotionModel?) -> Sample {
        let weights = model == nil ? Engine.weights(project) : []
        return sample(frame:frame,project:project,model:model) { boundary in
            index.search(standardized,query(frame:boundary,project:project),weights)
        }
    }

    /// Evaluate either path from the same timed query. Predict through the previous
    /// search boundary, then decay the difference in joint-local space.
    private func sample(frame: Int, project: Project, model: MotionModel?, nearest: (Int) -> Int) -> Sample {
        let interval = max(1,Int(project["interval"]))
        let age = (frame-clip.starts[frame]) % interval
        let f = frame-age
        let original, current, step0: Pose
        let advance: Int
        let state: [Float]
        if let model {
            let start = model.projector(query(frame:f,project:project))
            step0 = Pose.from(model.decompressor(start))
            var now = start
            for _ in 0..<age { now = model.stepper(now) }
            state = Array(now.prefix(27))
            current = Pose.from(model.decompressor(now))
            original = f == clip.starts[f] ? step0 : model.predict(query(frame:f-interval,project:project),steps:interval)
            advance = frame
        } else {
            let id = nearest(f)
            advance = min(id+age,clip.ends[id])
            state = standardized[advance]
            current = Pose.from(vector(advance))
            step0 = Pose.from(vector(id))
            if f == clip.starts[f] {
                original = step0
            } else {
                let prior = nearest(f-interval)
                original = Pose.from(vector(min(clip.ends[prior],prior+interval)))
            }
        }
        let halfLife = max(0.1, Float(project["blend"]))
        let end = exp2(-Float(interval)/halfLife)
        let decay = (exp2(-Float(age)/halfLife) - end)/(1-end)
        var result = current
        for j in current.t.indices {
            result.t[j] += (original.t[j]-step0.t[j])*decay
            let delta = original.q[j] * step0.q[j].inverse
            result.q[j] = simd_slerp(identityQ,delta,decay) * current.q[j]
        }
        return (result,advance,state)
    }

    /// One foot-lock solve may ask for 23 consecutive poses plus both touchdown
    /// seeds. Share searches only inside that solve. The absolute query boundary
    /// distinguishes takes, including cuts that fall between interval multiples.
    func lockedSample(frame: Int, project: Project, model: MotionModel?,
                      search: (Int) -> Int) throws -> LockedSample {
        var rows = [Int:Int]()
        func at(_ tick: Int) -> Sample {
            sample(frame:tick,project:project,model:model) { boundary in
                if let found = rows[boundary] { return found }
                let found = search(boundary)
                rows[boundary] = found
                return found
            }
        }
        let raw = at(frame)
        let locked = try plantPose(raw.pose,frame:frame,project:project,model:model) { at($0).pose }
        return (raw,locked.pose,locked.limited,locked.drop)
    }

    func lockedSample(frame: Int, project: Project, model: MotionModel?) throws -> LockedSample {
        let weights = model == nil ? Engine.weights(project) : []
        return try lockedSample(frame:frame,project:project,model:model) { boundary in
            index.search(standardized,query(frame:boundary,project:project),weights)
        }
    }

    func match(frame: Int, project: Project, model: MotionModel?) throws -> (Pose,Int) {
        if project.lockControllerFeet {
            let locked = try lockedSample(frame:frame,project:project,model:model)
            return (locked.pose,locked.raw.source)
        }
        let raw = sample(frame:frame,project:project,model:model)
        return (raw.pose,raw.source)
    }

    private var layout: Int { recovery == nil ? (clip.segments.count > 1 ? 2:1) : 3 }

    func featureMetadata() -> Data {
        var data = Data()
        for parent in clip.parents { data.integer(parent+1) }
        for name in clip.names { data.integer(name.utf8.count); data.append(contentsOf: name.utf8) }
        if layout >= 2 {
            data.integer(clip.segments.count)
            for end in clip.segments { data.integer(end) }
        }
        data.floats(mean); data.floats(invSD)
        return data
    }

    func pack(model: MotionModel?) -> Data {
        var data = Data("NMOT".utf8)
        for n in [layout, model == nil ? 0:1, clip.names.count,features.count,60,27,32] { data.integer(n) }
        data.append(featureMetadata())
        if let model {
            data.network(model.projector)
            data.network(model.stepper)
            data.network(model.decompressor)
        } else {
            for f in features.indices {
                data.floats(standardized[f])
                data.floats([contacts[0][f], contacts[1][f]])
                data.floats(vector(f))
            }
        }
        if let recovery { data.append(recovery) }
        return data
    }
}

struct MotionModel: Sendable {
    let projector, stepper, decompressor: Regressor

    init(_ db: Database, conditioned: Bool = false, audit: (([Int],[Int]) -> Void)? = nil,
         progress: TrainingProgress? = nil) throws {
        try progress?(0.03,"Building training samples",nil)
        let n = db.features.count
        let step = max(1,(n+2047)/2048)
        let ids = Array(stride(from: 0,to: n-1,by: step)).filter { $0 % 7 != 6 && $0 < db.clip.ends[$0] }
        guard !ids.isEmpty else { throw StudioError("No training samples.") }
        let poses = ids.map(db.vector)
        let width = poses[0].count
        // A fixed orthogonal cosine sketch keeps the latent bottleneck independent of rig size.
        let projection: [Float] = (0..<(width*32)).map { i in
            let angle = Float(i % 32 + 1) * (Float(i/32) + 0.5) * Float.pi / Float(width)
            return cos(angle) * sqrt(2 / Float(width))
        }
        func latent(_ pose: [Float]) -> [Float] {
            multiply(pose,projection,rows: 1,inner: width,columns: 32)
        }
        var states = [[Float]](), next = [[Float]]()
        for (i,f) in ids.enumerated() {
            states.append(db.standardized[f] + latent(poses[i]))
            next.append(db.standardized[f+1] + latent(db.vector(f+1)))
        }
        try Task.checkCancellation()
        // Fit the projector to actual nearest rows for counterfactual steering queries too.
        try progress?(0.11,"Augmenting steering queries",nil)
        var inputs = ids.map {db.standardized[$0]}
        var targets = states
        var augmentedRows = [Int]()
        let count = min(ids.count, max(16, min(768, 2_000_000/n)))
        for i in 0..<count {
            if i.isMultiple(of:16) {
                try Task.checkCancellation()
                try progress?(0.11+0.23*Double(i)/Double(count),"Augmenting steering queries",nil)
            }
            let f = ids[i*ids.count/count]
            var request = Project()
            request["speed"] = 0.4 + 1.8 * Double((i*17)%31) / 30
            request["turn"] = Double((i*29)%121)-60
            let q = db.query(frame:f,project:request)
            let selected = db.nearest(q,emphasis:0.9)
            if audit != nil { augmentedRows.append(selected) }
            inputs.append(q)
            targets.append(db.standardized[selected] + latent(db.vector(selected)))
        }
        audit?(ids,augmentedRows)
        func fit(_ x: [[Float]],_ y: [[Float]],_ seed: UInt64) throws -> Regressor {
            if conditioned { return try .conditioned(x,y,observedCount:ids.count,seed:seed) }
            return Regressor(x:x,y:y,hidden:[96],seed:seed,ridge:0.02)
        }
        func measure(_ net: Regressor,_ name: String,_ inputs: [[Float]],_ expected: [[Float]],_ start: Double) throws {
            guard let progress else { return }
            let n = min(inputs.count,48)
            for index in 0..<n {
                let i = index * inputs.count/n
                let predicted = net(inputs[i])
                let loss = zip(predicted,expected[i]).reduce(0.0) { $0 + Double(($1.0-$1.1)*($1.0-$1.1)) } / Double(predicted.count)
                try progress(start + 0.13*Double(index)/Double(n),"Checking " + name,Measurement(name:name,step:index+1,value:loss))
            }
        }
        try progress?(0.35,"Fitting projector",nil)
        projector = try fit(inputs,targets,441)
        try Task.checkCancellation()
        try measure(projector,"Projector",inputs,targets,0.37)
        try progress?(0.51,"Fitting stepper",nil)
        stepper = try fit(states,next,442)
        try Task.checkCancellation()
        try measure(stepper,"Stepper",states,next,0.53)
        try progress?(0.67,"Fitting decompressor",nil)
        decompressor = try fit(states,poses,443)
        try measure(decompressor,"Decompressor",states,poses,0.69)
    }

    func predict(_ query: [Float], steps: Int) -> Pose {
        var state = projector(query)
        for _ in 0..<steps { state = stepper(state) }
        return Pose.from(decompressor(state))
    }
}
