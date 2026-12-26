import CryptoKit
import Foundation
import simd

/// Joint frames in a reference pose: the stance in which two rigs correspond.
/// `world` accumulates the local reference rotations. The root keeps the world frame.
struct ReferenceFrames: Sendable {
    let parents: [Int]
    let world: [Q]

    /// All-identity rotations need no conversion and return nil.
    init?(parents: [Int], local: [Q?]) {
        guard local.contains(where: { $0 != nil }) else { return nil }
        var frames = [Q]()
        for (j,q) in local.enumerated() {
            let own = q ?? identityQ
            frames.append(j == 0 ? own : (frames[parents[j]]*own).normalized)
        }
        self.parents = parents
        world = frames
    }

    /// The source poses and offsets have already been reflected and swapped.
    /// Use those same frames even when the two sides differ within the mirror tolerance.
    init(reflecting source: ReferenceFrames, partner: [Int]) throws {
        parents = source.parents
        world = try partner.enumerated().map { j,other in
            let reflected = Q(vector:source.world[other].vector*SIMD4<Float>(1,-1,-1,1))
            guard abs(simd_dot(reflected.vector,source.world[j].vector)) >= 1-1e-5 else {
                throw StudioError("Mirroring needs mirror-symmetric source joint frames. Turn Mirror off or bake the source axes first.")
            }
            return reflected
        }
    }

    /// Offsets as they point in the reference pose, in world axes.
    func aligned(offsets: [V3]) -> [V3] {
        offsets.indices.map { $0 == 0 ? offsets[0] : world[parents[$0]].act(offsets[$0]) }
    }

    /// Local rotations of the equivalent rig whose reference pose is all identity.
    func aligned(_ q: [Q]) -> [Q] {
        q.indices.map { $0 == 0 ? q[0]*world[0].inverse : world[parents[$0]]*q[$0]*world[$0].inverse }
    }

    /// The inverse of `aligned`: express world-aligned local rotations in the rig's own joint frames.
    func native(_ q: [Q]) -> [Q] {
        q.indices.map { $0 == 0 ? q[0]*world[0] : world[parents[$0]].inverse*q[$0]*world[$0] }
    }
}

/// A portable target describes neutral offsets in metres. Version 1 shares the source rig's
/// local axes. Version 2 may add the local rotation of each joint in the reference pose.
struct RetargetRig: Codable, Sendable {
    struct Joint: Codable, Sendable {
        var name: String
        var parent: Int
        var offset: V3
        /// XYZW local rotation in the reference pose. Absent means identity.
        var rotation: SIMD4<Float>?
    }
    var version = 1
    var joints: [Joint]
    var chains: [String:[String]]
    var sourceChains: [String:[String]]?
    /// XYZW local rotations of named source joints in the same reference pose.
    var sourceRotations: [String:SIMD4<Float>]?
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
        guard version == 1 || version == 2, (7...256).contains(joints.count), chains.count <= 128,
              Set(names).count == joints.count else { throw StudioError("Expected a v1 or v2 rig with 7–256 uniquely named joints.") }
        let rotations = joints.compactMap(\.rotation) + (sourceRotations.map { Array($0.values) } ?? [])
        guard version == 2 || (rotations.isEmpty && sourceRotations == nil) else {
            throw StudioError("Reference rotations require rig version 2.")
        }
        guard (sourceRotations?.count ?? 0) <= 256, rotations.allSatisfy({ Self.unit($0) != nil }),
              joints[0].rotation.map({ Self.isWorldRoot($0) }) ?? true else {
            throw StudioError("Use unit XYZW reference rotations. The root joint keeps the world axes.")
        }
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

extension RetargetRig {
    static func unit(_ v: SIMD4<Float>) -> Q? {
        let length = simd_length(v)
        guard length.isFinite, abs(length-1) <= 1e-3 else { return nil }
        return Q(vector:v/length)
    }

    /// Keep the existing tolerance for accepting a root as the world frame.
    static func isWorldRoot(_ v: SIMD4<Float>) -> Bool {
        guard let q = unit(v) else { return false }
        return abs(q.real) >= 1-1e-6
    }

    /// Compare unit quaternions directly, with q and -q denoting the same rotation.
    /// Near identity a Float dot product loses the small angles that add up along a chain.
    static func sameReference(_ a: Q, _ b: Q) -> Bool {
        let delta = simd_dot(a.vector,b.vector) < 0 ? a.vector + b.vector : a.vector - b.vector
        return simd_length_squared(delta) <= 1e-12
    }

    /// The target's reference frames, or nil when every joint uses the shared axes.
    func frames() -> ReferenceFrames? {
        ReferenceFrames(parents:parents,local:joints.enumerated().map { j,joint in
            guard j > 0, let value = joint.rotation, let q = Self.unit(value) else { return nil }
            return Self.sameReference(q,identityQ) ? nil : q
        })
    }

    /// The source's reference frames from `sourceRotations`, matched by joint name.
    func sourceFrames(_ clip: Clip) throws -> ReferenceFrames? {
        guard let sourceRotations, !sourceRotations.isEmpty else { return nil }
        var local = [Q?](repeating:nil,count:clip.names.count)
        for (name,value) in sourceRotations {
            guard let j = clip.names.firstIndex(of:name), let q = Self.unit(value),
                  j > 0 || Self.isWorldRoot(value) else {
                throw StudioError("sourceRotations names a missing source joint or rotates the root: \(name).")
            }
            if j > 0, !Self.sameReference(q,identityQ) { local[j] = q }
        }
        return ReferenceFrames(parents:clip.parents,local:local)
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
    /// Accepts rig JSON, or a glTF skeleton that is read as a version 2 rig. A version 2
    /// rig without `sourceRotations` receives the rest rotations of a glTF source.
    public mutating func setTarget(_ data: Data, filename: String) throws {
        var data = data, filename = filename
        if RetargetRig.isGLTF(data,filename:filename) {
            guard data.count <= 64*1024*1024 else { throw StudioError("glTF rigs are limited to 64 MiB.") }
            data = try RetargetRig(gltf:GLTF(data)).encoded()
            filename = URL(fileURLWithPath:filename).deletingPathExtension().lastPathComponent+".rig.json"
        }
        guard data.count <= 256*1024 else { throw StudioError("Target rigs are limited to 256 KiB.") }
        if let filled = try RetargetRig.addingSourceRotations(data,source:self) { data = filled }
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
        // Compare and transfer in world-aligned reference frames. With no reference
        // rotations both conversions are absent and the original arithmetic is untouched.
        var sourceFrames = try target.sourceFrames(clip)
        if let original = sourceFrames, project["mirror"] > 0.5 {
            var partner = Array(clip.names.indices)
            for pair in project.mirrorPairs ?? MirrorPair.discover(clip.names)
            where clip.names.indices.contains(pair.left) && clip.names.indices.contains(pair.right) {
                partner[pair.left] = pair.right; partner[pair.right] = pair.left
            }
            sourceFrames = try ReferenceFrames(reflecting:original,partner:partner)
        }
        let targetFrames = target.frames()
        let sourceAxes = sourceFrames?.aligned(offsets:offsets) ?? offsets
        let targetAxes = targetFrames?.aligned(offsets:rest) ?? rest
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
        // Limb directions must agree in the reference pose. Version 2 rigs state that pose
        // with reference rotations. Otherwise a different basis is rejected here
        // instead of being treated as the same joint frame.
        for role in ["leftLeg","rightLeg","leftArm","rightArm"] {
            guard let from = a[role], let to = b[role], from.count == to.count else { continue }
            for (i,j) in zip(from.dropFirst(),to.dropFirst()) {
                let u = sourceAxes[i], v = targetAxes[j]
                guard simd_length(u) > 1e-5, simd_length(v) > 1e-5,
                      simd_dot(simd_normalize(u),simd_normalize(v)) >= 0.95 else {
                    throw StudioError("Use aligned nonzero limb offsets on both rigs, or give reference rotations in a version 2 rig.")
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
            let local = sourceFrames?.aligned(pose.q) ?? pose.q
            for (s,d) in copies { next.q[d] = local[s] }
            for map in maps { map.apply(local,to:&next.q) }
            // Unmapped joints stay at identity in aligned frames, which is the reference pose.
            if let targetFrames { next.q = targetFrames.native(next.q) }
            poses.append(next)
        }
        var rig = try Clip(names:names,parents:parents,poses:poses,segments:clip.segments)
        rig.spans = clip.spans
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
