import CryptoKit
import Foundation
import simd

/// A portable target describes neutral offsets in metres, in the source rig's local axes.
struct RetargetRig: Codable, Sendable {
    struct Joint: Codable, Sendable {
        var name: String
        var parent: Int
        var offset: V3
    }
    var version = 1
    var joints: [Joint]
    var chains: [String:[String]]
    var sourceChains: [String:[String]]?
    var names: [String] { joints.map(\.name) }
    var parents: [Int] { joints.map(\.parent) }

    init(_ clip: Clip) throws {
        let offsets = clip.poses[0].t
        joints = clip.names.indices.map { Joint(name:clip.names[$0],parent:clip.parents[$0],offset:$0 == 0 ? .zero : offsets[$0]) }
        chains = [:]
        let labels = clip.names.map { $0.lowercased() }
        func add(_ key: String, _ ids: [Int]) {
            if !ids.isEmpty { chains[key] = ids.map { clip.names[$0] } }
        }
        func limb(_ key: String,_ end: Int) {
            let middle = clip.parents[end]
            if middle > 0 && clip.parents[middle] > 0 { add(key,[clip.parents[middle],middle,end]) }
        }
        for (i,side) in ["left","right"].enumerated() {
            limb(side+"Leg",clip.feet[i])
            let ids = labels.indices.filter {
                let n = labels[$0], short = String(side.prefix(1))
                return n.contains(side) || n.hasSuffix("."+short) || n.hasSuffix("_"+short) || n.hasPrefix(short+"_")
            }
            if let end = ids.first(where:{ labels[$0].hasSuffix("hand") || labels[$0].contains("wrist") || labels[$0].contains("hand.") || labels[$0].contains("hand_") }) {
                limb(side+"Arm",end)
            }
            for finger in ["Thumb","Index","Middle","Ring","Pinky"] {
                add(side+finger,ids.filter { labels[$0].contains(finger.lowercased()) })
            }
        }
        add("spine",labels.indices.filter { $0 != 0 && (labels[$0].contains("spine") || labels[$0].contains("chest")) })
        add("neck",labels.indices.filter { $0 != 0 && labels[$0].contains("neck") })
    }

    /// Enforce parent-before-child ordering and disjoint connected chains before FK.
    func resolved() throws -> [String:[Int]] {
        guard version == 1, (7...256).contains(joints.count), chains.count <= 128,
              Set(names).count == joints.count else { throw StudioError("Expected a v1 rig with 7–256 uniquely named joints.") }
        var index = [String:Int]()
        for (j,bone) in joints.enumerated() {
            guard !bone.name.isEmpty, bone.name.utf8.count <= 256, simd_length(bone.offset) < 100,
                  j == 0 ? bone.parent == -1 && bone.offset == .zero : (0..<j).contains(bone.parent) else {
                throw StudioError("Check rig joint names, offsets and parent order. The root offset must be zero.")
            }
            index[bone.name] = j
        }
        var used = Set<Int>(), result = [String:[Int]]()
        for role in chains.keys.sorted() {
            let group = chains[role]!
            guard !role.isEmpty, role.utf8.count <= 128, !group.isEmpty else { throw StudioError("Empty rig chain.") }
            var ids = [Int]()
            for label in group {
                guard let id = index[label], id > 0, used.insert(id).inserted,
                      ids.isEmpty || joints[id].parent == ids.last else {
                    throw StudioError("Chain \(role) has a missing, shared or disconnected joint: \(label).")
                }
                ids.append(id)
            }
            result[role] = ids
        }
        for side in ["left","right"] {
            guard let leg = result[side+"Leg"], leg.count == 3,
                  leg.dropFirst().allSatisfy({ simd_length(joints[$0].offset) > 1e-5 }) else {
                throw StudioError("Each leg needs a hip, knee and ankle with nonzero bone lengths.")
            }
        }
        let legs = Set(result["leftLeg"]! + result["rightLeg"]!)
        let arms = Set((result["leftArm"] ?? []) + (result["rightArm"] ?? []))
        for role in ["leftLeg","rightLeg","leftArm","rightArm"] {
            guard let chain = result[role] else { continue }
            var id = joints[chain[0]].parent
            while id > 0 {
                guard !legs.contains(id), !arms.contains(id) else { throw StudioError("Limb chains must be independent.") }
                id = joints[id].parent
            }
        }
        return result
    }
}

struct RetargetBinding: Codable, Equatable, Sendable {
    let filename: String
    let bytes: Data
    let sha256: String

    static func hash(_ bytes: Data) -> String {
        SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    }
    func decode() throws -> RetargetRig {
        guard bytes.count <= 256*1024, !filename.isEmpty, filename.utf8.count <= 256,
              !filename.contains("/"), sha256 == Self.hash(bytes) else {
            throw StudioError("Invalid target rig name, size or SHA-256.")
        }
        let rig = try JSONDecoder().decode(RetargetRig.self,from:bytes)
        _ = try rig.resolved()
        return rig
    }
}

extension Project {
    public func rigTemplate() throws -> Data {
        if let retarget { return retarget.bytes }
        let rig = try RetargetRig(Clip.load(self))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return try encoder.encode(rig)
    }
    public var targetName: String? { retarget?.filename }
    public var preservePlants: Bool {
        get { (values["retargetPlants"] ?? 1) > 0.5 }
        set { values["retargetPlants"] = newValue ? nil : 0 }
    }
    public mutating func removeTarget() {
        retarget = nil
        values["retargetPlants"] = nil
        values["retargetHands"] = nil
    }
    public mutating func setTarget(_ data: Data, filename: String) throws {
        guard data.count <= 256*1024 else { throw StudioError("Target rigs are limited to 256 KiB.") }
        let binding = RetargetBinding(filename:filename,bytes:data,sha256:RetargetBinding.hash(data))
        _ = try binding.decode()
        retarget = binding
    }
}

public struct RetargetReport: Codable, Sendable {
    public let sourceNames: [String]
    public let sourceFeet: [Int]
    public let targetJoints: Int
    public let mappedChains: [String]
    public let dropped: [String]
    public let atRest: [String]
    public let legScale: Float
    public let frames: Int
    public let plants: FootCleanupReport?
    public let constrainedHands: Int
    public let handP95Meters: Float?
    public let unreachableHands: Int
}

/// Interpolate the accumulated bend at each target rest distance. Taking successive
/// differences distributes rotations while preserving the complete chain product.
struct ChainTransfer {
    let source, target: [Int]
    let samples: [(Int,Float)]
    init(_ from: [Int],_ to: [Int],_ sourceOffsets: [V3],_ targetOffsets: [V3]) {
        source = from
        target = to
        func knots(_ ids: [Int],_ offsets: [V3]) -> [Float] {
            var cumulative: Float = 0
            let lengths = ids.map { i in cumulative += max(1e-7,simd_length(offsets[i])); return cumulative }
            return lengths.map { $0/cumulative }
        }
        let a = knots(from,sourceOffsets), b = knots(to,targetOffsets)
        samples = b.map { fraction in
            let end = a.firstIndex { $0 >= fraction } ?? a.count-1
            let start = end == 0 ? 0 : a[end-1]
            return (end,(fraction-start)/max(Float.leastNormalMagnitude,a[end]-start))
        }
    }

    func apply(_ rotations: [Q], to result: inout [Q]) {
        if source.count == target.count {
            for (a,b) in zip(source,target) { result[b] = rotations[a] }
            return
        }
        var accumulated = [identityQ]
        for j in source { accumulated.append(accumulated.last!*rotations[j]) }
        var previous = identityQ
        for (i,j) in target.enumerated() {
            let (index,t) = samples[i]
            let next = i == target.count-1 ? accumulated.last! : simd_slerp(accumulated[index],accumulated[index+1],t)
            result[j] = previous.inverse*next
            previous = next
        }
    }
}

enum Retarget {
    static func apply(_ clip: Clip, to target: RetargetRig, project: Project, mask: [[Float]]) throws -> (Clip,RetargetReport) {
        var source = try RetargetRig(clip)
        if let overrides = target.sourceChains {
            for (role,labels) in overrides { source.chains[role] = labels.isEmpty ? nil : labels }
        }
        let a = try source.resolved(), b = try target.resolved()
        let names = target.names, parents = target.parents
        guard names.count*clip.poses.count < 2_000_000 else { throw StudioError("Trim the clip for this target rig.") }
        let offsets = source.joints.map(\.offset), rest = target.joints.map(\.offset)
        let roles = a.keys.filter { b[$0] != nil }.sorted()
        let maps = roles.map { ChainTransfer(a[$0]!,b[$0]!,offsets,rest) }
        var mapped = Set(maps.flatMap(\.source)+[0]), placed = Set(maps.flatMap(\.target)+[0])
        var copies = [(0,0)]
        let sourceIndex = Dictionary(uniqueKeysWithValues:clip.names.enumerated().map { ($0.element,$0.offset) })
        let assigned = Set(a.values.flatMap { $0 }), reserved = Set(b.values.flatMap { $0 })
        for j in names.indices where j > 0 && !reserved.contains(j) {
            if let i = sourceIndex[names[j]], i > 0 && !assigned.contains(i) {
                copies.append((i,j)); mapped.insert(i); placed.insert(j)
            }
        }
        let legs = ["leftLeg","rightLeg"]
        func length(_ keys: [String:[Int]],_ t: [V3]) -> Float {
            legs.reduce(Float.zero) { $0 + keys[$1]!.dropFirst().reduce(Float.zero) { $0+simd_length(t[$1]) } }
        }
        let scale = length(b,rest)/length(a,offsets)
        guard (0.1...10).contains(scale) else { throw StudioError("Check the target leg lengths and source units.") }
        for (side,key) in legs.enumerated() {
            guard a[key]!.last == clip.feet[side] else {
                throw StudioError("The source leg chains must end at the assigned feet.")
            }
        }
        // Bind-axis conversion needs an explicit bind pose. Reject incompatible limb
        // directions instead of treating a different basis as the same joint frame.
        for role in ["leftLeg","rightLeg","leftArm","rightArm"] {
            guard let from = a[role], let to = b[role], from.count == to.count else { continue }
            for (i,j) in zip(from.dropFirst(),to.dropFirst()) {
                let u = offsets[i], v = rest[j]
                guard simd_length(u) > 1e-5, simd_length(v) > 1e-5,
                      simd_dot(simd_normalize(u),simd_normalize(v)) >= 0.95 else {
                    throw StudioError("Use aligned nonzero limb offsets on both rigs.")
                }
            }
        }
        var poses = [Pose]()
        poses.reserveCapacity(clip.poses.count)
        for (i,pose) in clip.poses.enumerated() {
            if i.isMultiple(of:64) { try Task.checkCancellation() }
            for j in offsets.indices.dropFirst() where simd_distance(offsets[j],pose.t[j]) > 1e-4 {
                throw StudioError("Retargeting requires fixed non-root joint offsets.")
            }
            var next = Pose(t:rest,q:Array(repeating:identityQ,count:names.count))
            next.t[0] = pose.t[0]*scale
            for (s,d) in copies { next.q[d] = pose.q[s] }
            for map in maps { map.apply(pose.q,to:&next.q) }
            poses.append(next)
        }
        var rig = try Clip(names:names,parents:parents,poses:poses,segments:clip.segments)
        rig = rig.assigningFeet(legs.map { b[$0]!.last! })
        var plants: FootCleanupReport?
        if project.preservePlants {
            let result = try FootCleanup.apply(rig,world:poses.map { $0.world(parents) },mask:mask)
            rig = result.clip; plants = result.report
        }
        var errors = [Float]()
        if project["retargetHands"] > 0.5 {
            var constrained = rig.poses
            for side in ["left","right"] {
                let marks = project.marks.filter { $0.valid && $0.tag.lowercased() == "hand."+side && $0.first < poses.count }
                if marks.isEmpty { continue }
                let key = side+"Arm"
                guard let from = a[key], let to = b[key], from.count == 3, to.count == 3 else {
                    throw StudioError("Tagged hands require a shoulder, elbow and wrist on both rigs.")
                }
                var active = IndexSet()
                for mark in marks { active.insert(integersIn:mark.first...min(poses.count-1,mark.last)) }
                for i in active {
                    if i.isMultiple(of:64) { try Task.checkCancellation() }
                    let old = clip.poses[i].world(clip.parents)
                    let goal = constrained[i].t[0]+(old.t[from[2]]-old.t[0])
                    try FootCleanup.reach(rig,joint:to[2],goal:goal,pose:&constrained[i])
                    errors.append(simd_distance(constrained[i].world(parents).t[to[2]],goal))
                }
            }
            rig = try rig.replacingPoses(constrained)
        }
        errors.sort()
        let report = RetargetReport(sourceNames:clip.names,sourceFeet:clip.feet,targetJoints:names.count,
            mappedChains:roles,dropped:clip.names.indices.filter { !mapped.contains($0) }.map { clip.names[$0] },
            atRest:names.indices.filter { !placed.contains($0) }.map { names[$0] },legScale:scale,
            frames:poses.count,plants:plants,constrainedHands:errors.count,
            handP95Meters:errors.isEmpty ? nil : errors[(errors.count-1)*95/100],unreachableHands:errors.filter { $0 > 0.0001 }.count)
        return (rig,report)
    }
}
