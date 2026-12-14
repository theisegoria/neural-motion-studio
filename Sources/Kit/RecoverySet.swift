internal import CMotion
import Foundation
import simd

extension Project {
    public var demoGetups: Bool {
        get { self["demoGetups"] > 0.5 }
        set { values["demoGetups"] = newValue ? 1:nil }
    }

    public var getupTags: [Annotation] {
        marks.filter { $0.tag.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() == "getup" }
            .sorted { $0.first < $1.first }
    }

    var hasGetups: Bool { demoGetups || !getupTags.isEmpty }

    /// Clips needs the uncut editing timeline even when a tag is being repaired.
    var sourceTimeline: Project {
        guard hasGetups else { return self }
        var p = self
        p.demoGetups = false
        let ids = Set(getupTags.map(\.id))
        p.annotations = marks.map { mark in
            var result = mark
            if ids.contains(mark.id) { result.tag = "" }
            return result
        }
        return p
    }
}

struct RecoverySet {
    struct Range {
        let first, end, source, kind: Int
    }
    let joints: [Int]
    let rigID: UInt64
    var poses = [Pose]()
    var contacts = [Int]()
    var ranges = [Range]()

    static func build(_ source: Database, project: Project) throws -> Database {
        let clip = source.clip
        let rig = try project.retarget?.decode() ?? RetargetRig(clip)
        let chains = try rig.resolved()
        guard let spine = chains["spine"]?.last, let left = chains["leftArm"]?.last,
              let right = chains["rightArm"]?.last else {
            throw StudioError("Get-ups require a spine or chest, both hands and both feet.")
        }
        let joints = [spine,left,right] + clip.feet
        guard Set(joints).count == 5, !joints.contains(0) else { throw StudioError("Check the get-up joint assignments.") }
        var identity = Data()
        for j in clip.names.indices {
            identity.integer(clip.parents[j]+1)
            identity.integer(clip.names[j].utf8.count)
            identity.append(contentsOf:clip.names[j].utf8)
            if j != 0 {
                let v = clip.poses[0].t[j]
                identity.floats([v.x,v.y,v.z])
            }
        }
        let id = identity.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        var set = RecoverySet(joints:joints,rigID:max(1,id))
        let tags = project.getupTags
        guard tags.count <= 64, tags.allSatisfy({ $0.valid }) else { throw StudioError("Invalid getup ranges.") }
        let count = tags.reduce(0) { $0 + $1.last - $1.first + 1 } + (project.demoGetups ? 384:0)
        guard tags.count + (project.demoGetups ? 4:0) <= 64, count <= 4096, count*clip.names.count <= 524288 else {
            throw StudioError("Use at most 64 get-up ranges, 4,096 frames and 524,288 joint samples.")
        }

        var excluded = IndexSet()
        for tag in tags {
            guard tag.valid, tag.first < tag.last, tag.last < clip.poses.count,
                  clip.ends[tag.first] >= tag.last, !excluded.contains(tag.first) else {
                throw StudioError("Each getup tag needs two or more frames inside one clip, without overlaps.")
            }
            excluded.insert(integersIn:tag.first...tag.last)
            let first = set.poses.count
            for f in tag.first...tag.last {
                set.poses.append(clip.poses[f])
                set.contacts.append(Int(source.contacts[0][f])+2*Int(source.contacts[1][f]))
            }
            set.ranges.append(Range(first:first,end:set.poses.count,source:tag.first,kind:0))
        }
        if project.demoGetups {
            guard project.input == nil else { throw StudioError("Use the sample rig for procedural get-ups. Tag imported getup ranges in Clips.") }
            for kind in 1...4 { try set.generate(clip,chains:chains,kind:kind,frames:rig.frames()) }
        }
        var output = source
        if !excluded.isEmpty {
            var frames = [Int](), cuts = [Int]()
            for i in clip.poses.indices where !excluded.contains(i) {
                frames.append(i)
                if i == clip.ends[i] || excluded.contains(i+1) { cuts.append(frames.count) }
            }
            guard !cuts.isEmpty, cuts.count <= 64, zip([0]+cuts,cuts).allSatisfy({ $1-$0 >= 2 }) else {
                throw StudioError("Keep at least one ordinary clip. Each remaining interval needs two frames, up to 64 intervals.")
            }
            var ordinary = try Clip(names:clip.names,parents:clip.parents,poses:frames.map { clip.poses[$0] },
                                    segments:cuts).assigningFeet(clip.feet)
            ordinary.spans = clip.spans
            ordinary.sourceRows = frames
            let mask = source.contacts.map { side in frames.map { side[$0] } }
            output = Database(ordinary,threshold:Float(project["contact"]),mask:mask,cleanup:source.cleanup,retarget:source.retarget)
        }
        output.recovery = try set.encoded(parents:clip.parents)
        return output
    }

    /// Deliberately simple choreography in the demo rig's +Z forward frame.
    /// Move from floor to crouch, establish two ankle anchors, then stand.
    /// The choreography uses world-aligned joint axes. A target with reference
    /// rotations receives the same world pose in its own joint frames.
    mutating func generate(_ clip: Clip, chains: [String:[Int]], kind: Int, frames: ReferenceFrames? = nil) throws {
        let first = poses.count
        let x = V3(1,0,0), z = V3(0,0,1)
        let start = Q(angle:(kind == 1 || kind == 3 ? 1:-1)*Float.pi/2,axis:kind <= 2 ? x:z)
        let legs = [chains["leftLeg"]!,chains["rightLeg"]!]
        let arms = [chains["leftArm"]!,chains["rightArm"]!]
        let native = clip.poses[0].t
        let offsets = frames?.aligned(offsets:native) ?? native
        let legLength = legs.map { simd_length(offsets[$0[1]]) + simd_length(offsets[$0[2]]) }.min()!
        func ease(_ t: Float) -> Float { let a = min(1,max(0,t)); return a*a*(3-2*a) }
        for f in 0..<96 {
            let t = Float(f)/95
            let tuck = ease(t/0.58), rise = ease((t-0.55)/0.45)
            let bend = tuck*(1-rise)
            var p = Pose(t:offsets,q:Array(repeating:identityQ,count:offsets.count))
            p.q[0] = simd_slerp(start,Q(angle:0.42*(1-rise),axis:x),tuck)
            p.q[joints[0]] = Q(angle:0.1*bend,axis:x)
            p.t[0] = V3(0,0.14+legLength*(0.32*tuck+0.55*rise),-0.12*bend)
            for side in 0...1 {
                let sign: Float = side == 0 ? -1:1
                let leg = legs[side], arm = arms[side]
                p.q[leg[0]] = Q(angle:-0.15-1.3*bend,axis:x)
                p.q[leg[1]] = Q(angle:0.3+1.42*bend,axis:x)
                p.q[leg[2]] = Q(angle:-0.15-0.54*bend,axis:x)
                p.q[arm[0]] = Q(angle:sign*(0.13+0.26*(1-rise)),axis:z) * Q(angle:-0.64*bend,axis:x)
                p.q[arm[1]] = Q(angle:-0.16-0.74*bend,axis:x)
                let weight = ease((t-0.26)/0.31)
                if weight > 0 {
                    let ankle = leg[2], here = p.world(clip.parents).t[ankle]
                    let goal = V3(sign*0.12,0.055,sign*0.055)
                    try FootCleanup.reach(clip,joint:ankle,goal:here+(goal-here)*weight,pose:&p)
                }
            }
            let floor = p.world(clip.parents).t.map(\.y).min()!
            p.t[0].y += max(0,0.008-floor)
            if let frames {
                let root = p.t[0]
                p = Pose(t:native,q:frames.native(p.q))
                p.t[0] = root
            }
            poses.append(p)
            contacts.append(t >= 0.58 ? 3:0)
        }
        ranges.append(Range(first:first,end:poses.count,source:0,kind:kind))
    }

    /// Independent from the C query. Differentiate local rotations, then accumulate
    /// each parent's contribution in world axes at the chosen endpoint.
    func features(_ frame: Int, _ range: Range, parents: [Int]) -> [Float] {
        let p = poses[frame], world = p.world(parents)
        let a = min(frame,range.end-2), torso = joints[0]
        let inv = world.q[torso].normalized.inverse
        var spin = V3.zero
        var j = torso
        while j >= 0 {
            let dq = (poses[a+1].q[j]*poses[a].q[j].inverse).normalized
            let axis = dq.imag
            let reverse = dq.real < 0 || (dq.real == 0 && (axis.x < 0 || (axis.x == 0 && (axis.y < 0 || (axis.y == 0 && axis.z < 0)))))
            let v = reverse ? -axis:axis
            let n = simd_length(v)
            let w = v*(n > 1e-7 ? 120*atan2(n,abs(dq.real))/n:120)
            j = parents[j]
            spin += j < 0 ? w:world.q[j].act(w)
        }
        func xyz(_ v: V3) -> [Float] { [v.x,v.y,v.z] }
        var result = xyz(inv.act(V3(0,1,0))) + [p.t[0].y]
        for i in joints.dropFirst() { result += xyz(inv.act(world.t[i]-world.t[torso])) }
        return result + xyz(inv.act(spin))
    }

    func encoded(parents: [Int]) throws -> Data {
        var raw = [[Float]]()
        for range in ranges {
            try Task.checkCancellation()
            for i in range.first..<range.end { raw.append(features(i,range,parents:parents)) }
        }
        var mean = [Float](), scales = [Float]()
        for k in 0..<19 {
            let avg = raw.reduce(0.0) { $0+Double($1[k]) }/Double(raw.count)
            let variance = raw.reduce(0.0) { sum,row in let d = Double(row[k])-avg; return sum+d*d }/Double(raw.count)
            guard avg.isFinite, variance.isFinite else { throw StudioError("Non-finite get-up features.") }
            mean.append(Float(avg)); scales.append(Float(1/max(0.08,sqrt(variance))))
        }
        var data = Data("RCVR".utf8)
        for word in [1,poses.count,ranges.count]+joints { data.integer(word) }
        data.integer(Int(rigID & 0xffffffff)); data.integer(Int(rigID >> 32))
        let schema = String(cString:nmotion_recovery_schema())
        data.integer(schema.utf8.count); data.append(contentsOf:schema.utf8)
        data.floats(mean); data.floats(scales)
        for r in ranges { for word in [r.first,r.end,r.source,r.kind] { data.integer(word) } }
        for i in poses.indices {
            data.floats((0..<19).map { (raw[i][$0]-mean[$0])*scales[$0] })
            data.integer(contacts[i])
            data.floats(poses[i].vector)
        }
        return data
    }
}
