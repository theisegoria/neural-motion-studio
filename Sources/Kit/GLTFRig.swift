import Foundation
import simd

extension GLTF {
    // TRS decomposition in Blender can leave a few millionths of scale on an unscaled
    // bone. Actual scale cannot be represented by a rigid-pose runtime.
    static func isUnitScale(_ values: some Collection<Float>) -> Bool {
        values.allSatisfy { abs($0 - 1) <= 0.000005 }
    }

    /// One rig of TRS joints, parents before children, with its rest pose.
    struct Skeleton {
        let ids: [Int]
        let names: [String]
        let parents: [Int]
        /// Node translations and unit rest rotations, local to each parent.
        let rest: Pose
    }

    /// Morph weights animate the mesh, not a rigid transform. Keep a mesh node
    /// only when a skin, a transform channel or the joint hierarchy needs it.
    /// Takes that name their animation count the joints of every usable animation, so all takes
    /// of one file share names and parents. Others keep the layout of the first animation.
    func skeleton(everyAnimation: Bool = false) throws -> Skeleton {
        guard everyAnimation else { return try skeleton(animations:[0]) }
        if let whole = try? skeleton(animations:Array(animations.indices)) { return whole }
        let usable = usableAnimations()
        return try skeleton(animations:usable.isEmpty ? Array(animations.indices) : usable)
    }

    /// Animations that fit one rig together, in file order. One that moves a node outside it, such as
    /// a camera, is left out and the others stay. The result depends only on the file.
    func usableAnimations() -> [Int] {
        if (try? skeleton(animations:Array(animations.indices))) != nil { return Array(animations.indices) }
        return animations.indices.reduce(into:[Int]()) { kept,i in
            if (try? skeleton(animations:kept+[i])) != nil { kept.append(i) }
        }
    }

    private func skeleton(animations included: [Int]) throws -> Skeleton {
        let ids = try jointIDs(includingMorphTargets:false,animations:included)
        let slots = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        var rest = Pose(t: [],q: [])
        for id in ids {
            let node = nodes[id]
            guard node.matrix == nil, Self.isUnitScale(node.scale ?? [1,1,1]) else { throw StudioError("Bake scale and use TRS joints before importing.") }
            let t = node.translation ?? [0,0,0], q = node.rotation ?? [0,0,0,1]
            rest.t.append(V3(t[0], t[1], t[2]))
            let r = SIMD4<Float>(q[0],q[1],q[2],q[3])
            guard simd_length_squared(r) > 1e-8 else { throw StudioError("Invalid rest quaternion.") }
            rest.q.append(Q(vector: simd_normalize(r)))
        }
        return Skeleton(ids: ids, names: ids.map { nodes[$0].name ?? "Node \($0)" },
                        parents: ids.map { slots[parents[$0]] ?? -1 }, rest: rest)
    }

    /// Only legacy project migration needs the old ordering, which counted morph targets.
    fileprivate func jointIDs(includingMorphTargets: Bool, animations included: [Int] = [0]) throws -> [Int] {
        var animated = Set<Int>()
        for channel in included.filter(animations.indices.contains).flatMap({ animations[$0].channels }) {
            guard let id = channel.target.node, nodes.indices.contains(id) else { throw StudioError("Invalid animated node.") }
            if includingMorphTargets || channel.target.path != "weights" { animated.insert(id) }
        }
        var used = Set<Int>()
        for id in (skins.first?.joints ?? []) + Array(animated) {
            guard nodes.indices.contains(id) else { throw StudioError("Invalid animated node.") }
            var v = id
            while v >= 0, used.insert(v).inserted { v = parents[v] }
        }
        guard !used.isEmpty else { throw StudioError("This glTF has no skin or animation that names rig joints.") }
        var ids = order.filter(used.contains)
        guard ids.filter({ parents[$0] < 0 }).count == 1 else {
            throw StudioError("Select one animated rig with 3–256 bones.")
        }
        // A static identity armature object above a single skin root has no influence on
        // any position. Keeping it as joint zero loses locomotion on the moving hips.
        let joints = Set(skins.first?.joints ?? [])
        if let firstJoint = ids.firstIndex(where: joints.contains), firstJoint > 0 {
            let wrappers = ids.prefix(firstJoint)
            let neutral = wrappers.allSatisfy { id in
                let node = nodes[id]
                let q = node.rotation ?? [0,0,0,1]
                return !animated.contains(id) && node.matrix == nil && node.mesh == nil && node.skin == nil
                    && (node.translation ?? [0,0,0]) == [0,0,0] && Self.isUnitScale(node.scale ?? [1,1,1])
                    && q[0] == 0 && q[1] == 0 && q[2] == 0 && abs(q[3]) == 1
                    && (node.children ?? []).filter(used.contains).count == 1
            }
            if neutral { ids.removeFirst(firstJoint) }
        }
        guard (3...256).contains(ids.count) else {
            throw StudioError("Select one animated rig with 3–256 bones.")
        }
        return ids
    }

    /// A self-contained binary glTF of one rig: TRS rest pose, one skin and, when
    /// `poses` is not empty, 60 Hz linear curves for every joint rotation, the root translation
    /// and each other translation that changes. A constant one belongs in `rest`.
    /// `take` names the animation and adds inverse bind matrices for the rest pose.
    static func encode(names: [String], parents: [Int], rest: Pose, poses: [Pose] = [], take: String? = nil) throws -> Data {
        guard names.count == parents.count, rest.t.count == names.count, rest.q.count == names.count,
              poses.allSatisfy({ $0.q.count == names.count && $0.t.count == names.count }) else {
            throw StudioError("Invalid rig for glTF output.")
        }
        func numbers(_ v: [Float]) -> [Double] { v.map(Double.init) }
        var nodes = [[String:Any]]()
        for j in names.indices {
            let t = rest.t[j], q = rest.q[j].vector
            var node: [String:Any] = ["name":names[j],"translation":numbers([t.x,t.y,t.z]),
                                      "rotation":numbers([q.x,q.y,q.z,q.w])]
            let children = parents.indices.filter { parents[$0] == j }
            if !children.isEmpty { node["children"] = children }
            nodes.append(node)
        }
        var binary = Data(), views = [[String:Any]](), accessors = [[String:Any]]()
        func add(_ values: [Float],_ type: String,_ width: Int) -> Int {
            views.append(["buffer":0,"byteOffset":binary.count,"byteLength":values.count*4])
            accessors.append(["bufferView":views.count-1,"componentType":5126,"count":values.count/width,"type":type])
            binary.floats(values)
            return accessors.count-1
        }
        var skin: [String:Any] = ["joints":Array(names.indices)]
        if take != nil {
            let world = rest.world(parents)
            skin["inverseBindMatrices"] = add(names.indices.flatMap { j -> [Float] in
                let q = world.q[j].normalized.inverse, m = simd_float3x3(q), t = -q.act(world.t[j])
                return [m[0].x,m[0].y,m[0].z,0,m[1].x,m[1].y,m[1].z,0,m[2].x,m[2].y,m[2].z,0,t.x,t.y,t.z,1]
            },"MAT4",16)
        }
        var json: [String:Any] = ["asset":["version":"2.0"],"nodes":nodes,"skins":[skin],
                                  "scenes":[["nodes":parents.indices.filter { parents[$0] < 0 }]],"scene":0]
        if !poses.isEmpty {
            let times = add(poses.indices.map { Float($0)/60 },"SCALAR",1)
            // glTF requires the range of an animation input.
            accessors[times]["min"] = [0.0]
            accessors[times]["max"] = [Double(Float(poses.count-1)/60)]
            var samplers = [[String:Any]](), channels = [[String:Any]]()
            func curve(_ joint: Int,_ path: String,_ output: Int) {
                samplers.append(["input":times,"output":output,"interpolation":"LINEAR"])
                channels.append(["sampler":samplers.count-1,"target":["node":joint,"path":path]])
            }
            for j in names.indices where j == 0 || poses.contains(where:{ $0.t[j] != poses[0].t[j] }) {
                curve(j,"translation",add(poses.flatMap { [$0.t[j].x,$0.t[j].y,$0.t[j].z] },"VEC3",3))
            }
            for j in names.indices {
                curve(j,"rotation",add(poses.flatMap { pose -> [Float] in
                    let q = pose.q[j].vector
                    return [q.x,q.y,q.z,q.w]
                },"VEC4",4))
            }
            var animation: [String:Any] = ["samplers":samplers,"channels":channels]
            if let take { animation["name"] = take }
            json["animations"] = [animation]
        }
        if binary.isEmpty { binary.floats([0]) }
        json["buffers"] = [["byteLength":binary.count]]
        json["bufferViews"] = views
        json["accessors"] = accessors
        var text = try JSONSerialization.data(withJSONObject:json,options:[.sortedKeys])
        while text.count % 4 != 0 { text.append(0x20) }
        var result = Data("glTF".utf8)
        func word(_ value: Int) { withUnsafeBytes(of:UInt32(value).littleEndian) { result.append(contentsOf:$0) } }
        word(2); word(28+text.count+binary.count)
        word(text.count); word(0x4E4F534A); result.append(text)
        word(binary.count); word(0x004E4942); result.append(binary)
        return result
    }
}

extension GLTF.Skeleton {
    /// Rest rotations that differ from identity, by joint. The root keeps the world axes.
    func referenceRotations(_ role: String) throws -> [Q?] {
        guard RetargetRig.isWorldRoot(rest.q[0].vector) else {
            throw StudioError("The \(role) glTF root joint \(names[0]) is rotated in its rest pose. Apply that rotation to the scene before export, or state the reference rotations in the rig JSON.")
        }
        return rest.q.enumerated().map { j,q in j == 0 || RetargetRig.sameReference(q,identityQ) ? nil : q }
    }
}

extension Project {
    /// Numeric selections refer to the first source's joint order. Use the
    /// original node IDs, even if two joints have similar or generated names.
    mutating func resolveLegacyJointSlots() throws {
        guard rigidJointSlots != true, hasJointSlots, let input, inputAnimation == nil,
              inputName?.lowercased().hasSuffix(".bvh") != true, !input.starts(with:"HIERARCHY".utf8) else { return }
        let scene = try GLTF(input)
        guard scene.animations.first?.channels.contains(where: { $0.target.path == "weights" }) == true else { return }
        let old = try scene.jointIDs(includingMorphTargets:true)
        let current = try scene.jointIDs(includingMorphTargets:false)
        func slot(_ index: Int) throws -> Int {
            guard old.indices.contains(index), let mapped = current.firstIndex(of:old[index]) else {
                throw StudioError("A saved foot or mirror assignment refers to a removed mesh or wrapper. Assign a skeleton joint in the original project.")
            }
            return mapped
        }
        for key in ["leftFoot","rightFoot"] {
            if let value = values[key] {
                guard value >= 0 else { throw StudioError("Invalid foot assignment.") }
                values[key] = Double(try slot(Int(value)))
            }
        }
        mirrorPairs = try mirrorPairs?.map { try MirrorPair(slot($0.left),slot($0.right)) }
    }
}

extension RetargetRig {
    static func isGLTF(_ data: Data, filename: String) -> Bool {
        let name = filename.lowercased()
        return name.hasSuffix(".glb") || name.hasSuffix(".gltf") || data.starts(with:"glTF".utf8)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return try encoder.encode(self)
    }

    /// A version 2 target from a glTF skeleton. Node translations become the offsets and
    /// rest rotations become the reference rotations. Chains come from the joint names.
    init(gltf scene: GLTF) throws {
        let skeleton = try scene.skeleton()
        guard Set(skeleton.names).count == skeleton.names.count else {
            throw StudioError("Give every glTF joint a unique name before reading it as a rig.")
        }
        let local = try skeleton.referenceRotations("target")
        try self.init(Clip(names:skeleton.names,parents:skeleton.parents,poses:[skeleton.rest,skeleton.rest]))
        version = 2
        for j in joints.indices { joints[j].rotation = local[j]?.vector }
    }

    /// Fill `sourceRotations` of a version 2 rig that does not state them from the rest
    /// pose of the project's glTF clips. Returns nil when there is nothing to add.
    static func addingSourceRotations(_ data: Data, source project: Project) throws -> Data? {
        guard var rig = try? JSONDecoder().decode(RetargetRig.self,from:data),
              rig.version == 2, rig.sourceRotations == nil else { return nil }
        let rest = try Clip.restRotations(project)
        guard !rest.isEmpty else { return nil }
        rig.sourceRotations = rest
        return try rig.encoded()
    }
}

extension Clip {
    /// Non-identity rest rotations of the project's source joints by name. BVH and the
    /// built-in sample rest at identity. Every clip must share one rest pose.
    static func restRotations(_ p: Project) throws -> [String:SIMD4<Float>] {
        let inputs = p.clipInputs
        guard let primary = inputs.first else { return [:] }
        func read(_ input: ClipInput) throws -> ([String],[Q?])? {
            if input.isBVH { return nil }
            let skeleton = try GLTF(input.bytes).skeleton(everyAnimation:input.animation != nil)
            return (skeleton.names,try skeleton.referenceRotations("source"))
        }
        let first = try read(primary)
        for (previous,input) in zip(inputs,inputs.dropFirst()) {
            // Takes of one file share its rest pose.
            if input.animation != nil, previous.animation != nil, input.bytes == previous.bytes { continue }
            let next = try read(input)
            let a = first?.1 ?? [], b = next?.1 ?? []
            let same = (0..<max(a.count,b.count)).allSatisfy { j in
                let u = j < a.count ? a[j] ?? identityQ : identityQ, v = j < b.count ? b[j] ?? identityQ : identityQ
                return RetargetRig.sameReference(u,v)
            }
            guard same, first.map(\.0) == next.map(\.0) || first == nil || next == nil else {
                throw StudioError("\(input.name) rests in a different pose from the first clip. State sourceRotations in the rig JSON.")
            }
        }
        guard let (names,local) = first else { return [:] }
        var result = [String:SIMD4<Float>]()
        for (name,q) in zip(names,local) {
            guard let q else { continue }
            guard result.updateValue(q.vector,forKey:name) == nil else {
                throw StudioError("Give every rotated glTF joint a unique name: \(name).")
            }
        }
        return result
    }
}
