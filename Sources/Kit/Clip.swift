import Foundation
import simd

typealias V3 = SIMD3<Float>
typealias Q = simd_quatf
let identityQ = Q(real: 1, imag: .zero)

struct Pose: Sendable {
    var t: [V3]
    var q: [Q]

    func world(_ parents: [Int]) -> Pose {
        var result = self
        for (i, p) in parents.enumerated() where p >= 0 {
            result.t[i] = result.t[p] + result.q[p].act(t[i])
            result.q[i] = result.q[p] * q[i]
        }
        return result
    }

    func mix(_ other: Pose, _ amount: Float) -> Pose {
        Pose(t: zip(t, other.t).map { $0 + ($1 - $0) * amount },
             q: zip(q, other.q).map { simd_slerp($0, $1, amount) })
    }

    var vector: [Float] {
        var values: [Float] = []
        for (p, r) in zip(t, q) {
            let v = r.vector
            values += [p.x, p.y, p.z, v.x, v.y, v.z, v.w]
        }
        return values
    }

    static func from(_ values: [Float]) -> Pose {
        var pose = Pose(t: [], q: [])
        for i in stride(from: 0, to: values.count, by: 7) {
            pose.t.append(V3(values[i], values[i+1], values[i+2]))
            let r = SIMD4<Float>(values[i+3], values[i+4], values[i+5], values[i+6])
            pose.q.append(simd_length_squared(r) > 1e-8 ? Q(vector: simd_normalize(r)) : identityQ)
        }
        return pose
    }
}

public struct ClipInput: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public internal(set) var bytes: Data
    /// The glTF animation this take reads. Nil means the file's first, and is never written.
    let animation: Int?
    /// What an origin file beside the source said. Text to show, never something to act on.
    public internal(set) var origin: ClipOrigin?
    public init(name: String, bytes: Data) {
        self.init(id: UUID(), name: name, bytes: bytes)
    }
    init(id: UUID, name: String, bytes: Data, animation: Int? = nil, origin: ClipOrigin? = nil) {
        self.id = id; self.name = name; self.bytes = bytes; self.animation = animation; self.origin = origin
    }
    var isBVH: Bool { animation == nil && (name.lowercased().hasSuffix(".bvh") || bytes.starts(with: "HIERARCHY".utf8)) }
}

/// How a BVH joint combines its OFFSET with position channels.
public enum BVHOffsets: String, Codable, Sendable {
    /// The channel already holds the whole translation, as Blender writes it.
    case replace
    /// As `replace` below the root. The root adds its channel to OFFSET.
    case addRoot
    /// Every joint adds the channel to OFFSET. Projects without a stored reading keep this one.
    case add

    func replaces(_ joint: Int) -> Bool { self == .replace || (self == .addRoot && joint != 0) }
}

struct Clip: Sendable {
    let names: [String]
    let parents: [Int]
    let poses: [Pose]
    private(set) var feet: [Int]
    let starts, ends: [Int]
    let segments: [Int]
    var spans: [ClipSpan] = []
    /// Match may exclude get-ups, leaving several intervals from the same take.
    var sourceRows: [Int]?

    init(names: [String], parents: [Int], poses: [Pose], segments: [Int]? = nil) throws {
        let cuts = segments ?? [poses.count]
        var begins = [Int](), stops = [Int](), previous = 0
        for end in cuts {
            guard end > previous, end <= poses.count else { throw StudioError("Invalid clip boundary.") }
            begins += repeatElement(previous,count:end-previous)
            stops += repeatElement(end-1,count:end-previous)
            previous = end
        }
        guard previous == poses.count else { throw StudioError("Truncated clip sequence.") }
        self.starts = begins; self.ends = stops; self.segments = cuts
        guard poses.count >= 2, poses.count <= 72_000, (3...256).contains(names.count),
              poses.count * names.count < 2_000_000 else {
            throw StudioError("Expected a 3–256 joint rig and at least two frames. Split very long recordings into clips.")
        }
        self.names = names
        self.parents = parents
        self.poses = poses
        let world = poses[0].world(parents)
        let candidates = names.indices.filter { $0 != 0 }.sorted { world.t[$0].y < world.t[$1].y }
        func foot(_ side: String) -> Int? {
            for term in ["foot","ankle","toe"] {
                if let id = names.indices.first(where: {
                    let s = names[$0].lowercased()
                    return s.contains(term) && (s.contains(side) || s.hasPrefix(String(side.prefix(1))) || s.hasSuffix("_" + side.prefix(1)) || s.hasSuffix("." + side.prefix(1)))
                }) { return id }
            }
            return nil
        }
        let a = foot("left") ?? candidates[0]
        let b = foot("right") ?? candidates.first { $0 != a }!
        feet = [a, b == a ? candidates.first { $0 != a }! : b]
    }

    func assigningFeet(_ joints: [Int]) -> Clip {
        var copy = self
        copy.feet = joints
        return copy
    }

    func replacingPoses(_ replacement: [Pose]) throws -> Clip {
        var copy = try Clip(names:names,parents:parents,poses:replacement,segments:segments)
        copy.feet = feet
        copy.spans = spans
        copy.sourceRows = sourceRows
        return copy
    }

    static func load(_ p: Project) throws -> Clip {
        var clip = try concatenate(p)
        let spans = try ClipSpan.layout(p, cuts: clip.segments)
        if p["up"] > 0.5 || spans.contains(where: \.isTrimmed) {
            var poses: [Pose] = [], cuts: [Int] = []
            var start = 0
            for span in spans {
                if span.count > 0 {
                    let first = start + span.first
                    poses.append(contentsOf: clip.poses[first..<(first + span.count)])
                    cuts.append(poses.count)
                }
                start += span.sourceFrames
            }
            if p["up"] > 0.5 {
                let change = Q(angle:-Float.pi/2,axis:V3(1,0,0))
                for i in poses.indices {
                    poses[i].t[0] = change.act(poses[i].t[0])
                    poses[i].q[0] = change*poses[i].q[0]
                }
            }
            clip = try Clip(names:clip.names,parents:clip.parents,poses:poses,segments:cuts)
        }
        if p["mirror"] > 0.5 {
            clip = try clip.mirrored(p.mirrorPairs ?? MirrorPair.discover(clip.names))
        }
        for (i,key) in ["leftFoot","rightFoot"].enumerated() {
            if let value = p.values[key] {
                guard (0..<Double(clip.names.count)).contains(value) else { throw StudioError("Invalid foot assignment.") }
                clip.feet[i] = Int(value)
            }
        }
        guard clip.feet[0] != clip.feet[1] else { throw StudioError("Assign a different joint to each foot.") }
        clip.spans = spans
        return clip
    }

    /// Check the capture clock before resampling loses the source frame count and time step.
    static func captureBVH(_ data: Data, scale: Float, frameCount: Int, frameRate: Double) throws -> Clip {
        var parser = try BVH(data: data)
        return try parser.read(scale: scale, capture: (frameCount, frameRate))
    }

    static func concatenate(_ p: Project) throws -> Clip {
        let inputs = p.clipInputs
        guard let first = inputs.first else { return try demo() }
        var scene: (bytes: Data, value: GLTF)?
        func parse(_ input: ClipInput) throws -> Clip {
            if input.isBVH {
                var parser = try BVH(data: input.bytes)
                return try parser.read(scale: Float(p["scale"]), offsets: p.bvhOffsets ?? .add)
            }
            // Read a file once for all of its takes.
            if scene?.bytes != input.bytes { scene = (input.bytes, try GLTF(input.bytes)) }
            return try gltf(scene!.value, animation: input.animation)
        }
        let primary = try parse(first)
        guard inputs.count > 1 else { return primary }
        var frames = primary.poses, cuts = [frames.count]
        for input in inputs.dropFirst() {
            try Task.checkCancellation()
            let next = try parse(input)
            guard next.names == primary.names, next.parents == primary.parents else {
                throw StudioError("\(input.name) does not match the first clip’s joint names and parent order.")
            }
            guard frames.count + next.poses.count <= 72_000, (frames.count+next.poses.count)*primary.names.count < 2_000_000 else {
                throw StudioError("Clip collection exceeds the project frame limit.")
            }
            frames += next.poses
            cuts.append(frames.count)
        }
        return try Clip(names:primary.names,parents:primary.parents,poses:frames,segments:cuts)
    }

    static func demo() throws -> Clip {
        let names = ["Hips","Spine","Chest","Neck","Head","LeftThigh","LeftShin","LeftFoot","LeftToe","RightThigh","RightShin","RightFoot","RightToe","LeftShoulder","LeftArm","LeftHand","RightShoulder","RightArm","RightHand"]
        let parents = [-1,0,1,2,3,0,5,6,7,0,9,10,11,2,13,14,2,16,17]
        let x = V3(1,0,0), y = V3(0,1,0), z = V3(0,0,1)
        var frames: [Pose] = []
        var position = V3.zero
        var phase: Float = 0
        for f in 0..<360 {
            let t = Float(f) / 60
            let yaw = 0.78 * sin(t * 1.0472)
            let speed: Float = 1.25 + 0.56 * sin(t * 2.0944)
            let heading = gaitRotation(angle: yaw, axis: y)
            phase += (4.2 + speed * 1.6) / 60
            position += heading.act(z) * (speed / 60)
            let hip = position + V3(0.025 * cos(phase), 0.95 - 0.025 * cos(2 * phase), 0)
            let offsets: [V3] = [hip, y*0.19, y*0.22, y*0.17, y*0.13,
                V3(-0.095,0,0), -y*0.46, -y*0.44, V3(0,-0.045,0.16),
                V3(0.095,0,0), -y*0.46, -y*0.44, V3(0,-0.045,0.16),
                -x*0.21, -y*0.29, -y*0.27, x*0.21, -y*0.29, -y*0.27]
            var q = [Q](repeating: identityQ, count: names.count)
            q[0] = heading
            q[1] = gaitRotation(angle: 0.09*sin(phase), axis: y)
            for (leg, arm, sign) in [(5,13,Float(1)), (9,16,Float(-1))] {
                let swing = (0.16 + speed * 0.16) * sin(phase) * sign
                let knee = 0.12 + 0.77 * max(0, sign * cos(phase))
                q[leg] = gaitRotation(angle: -swing - knee * 0.46, axis: x)
                q[leg+1] = gaitRotation(angle: knee, axis: x)
                q[leg+2] = gaitRotation(angle: swing - knee * 0.54, axis: x)
                q[arm] = gaitRotation(angle: -0.13 * sign, axis: z) * gaitRotation(angle: swing + 0.17, axis: x)
                q[arm+1] = gaitRotation(angle: -0.45, axis: x)
            }
            frames.append(Pose(t: offsets, q: q))
        }
        return try Clip(names: names, parents: parents, poses: frames)
    }
}

struct BVH {
    var tokens: [Substring]
    var i = 0
    var names = [String](), parents = [Int](), offsets = [V3]()
    var channels: [(Int, Int, Bool)] = []

    init(data: Data) throws {
        guard data.count < 64 * 1024 * 1024, let text = String(data: data, encoding: .utf8) else { throw StudioError("Invalid or oversized BVH text.") }
        tokens = text.split { $0.isWhitespace }.map { token in
            token == "Frames:" || token == "Time:" ? token.dropLast() : token
        }
    }
    mutating func next() throws -> String {
        guard i < tokens.count else { throw StudioError("Truncated BVH file.") }
        defer { i += 1 }
        return String(tokens[i])
    }
    mutating func expect(_ value: String) throws {
        guard try next() == value else { throw StudioError("Expected \(value) at token \(i).") }
    }
    mutating func number() throws -> Float {
        guard let n = Float(try next()), n.isFinite, abs(n) <= 1_000_000 else { throw StudioError("Invalid BVH number.") }
        return n
    }
    mutating func joint(_ parent: Int) throws {
        guard names.count < 256 else { throw StudioError("Too many BVH joints.") }
        let index = names.count
        names.append(try next()); parents.append(parent)
        try expect("{"); try expect("OFFSET")
        offsets.append(try V3(number(), number(), number()))
        try expect("CHANNELS")
        guard let n = Int(try next()), (0...6).contains(n) else { throw StudioError("Invalid BVH channel count.") }
        for _ in 0..<n {
            let c = try next().lowercased()
            guard let axis = ["x","y","z"].firstIndex(of: String(c.prefix(1))), ["position","rotation"].contains(String(c.dropFirst())) else { throw StudioError("Unknown BVH channel \(c).") }
            channels.append((index, axis, c.hasSuffix("rotation")))
        }
        while true {
            switch try next() {
            case "JOINT": try joint(index)
            case "End":
                try expect("Site"); try expect("{"); try expect("OFFSET")
                for _ in 0..<3 { _ = try number() }
                try expect("}")
            case "}": return
            default: throw StudioError("Unexpected BVH hierarchy token.")
            }
        }
    }
    /// Joints with a nonzero OFFSET and a nonzero position channel on the same axis.
    mutating func offsetConflicts() throws -> Set<Int> {
        try expect("HIERARCHY"); try expect("ROOT"); try joint(-1)
        let moving = channels.enumerated().filter { !$1.2 && offsets[$1.0][$1.1] != 0 }
        guard !moving.isEmpty else { return [] }
        try expect("MOTION"); try expect("Frames")
        guard let count = Int(try next()), (2...72_000).contains(count) else { throw StudioError("Invalid BVH frame count.") }
        try expect("Frame"); try expect("Time"); _ = try number()
        guard tokens.count - i >= count * channels.count else { throw StudioError("Truncated BVH file.") }
        var found = Set<Int>()
        for (column, channel) in moving where !found.contains(channel.0) {
            for f in 0..<count where Float(tokens[i + f * channels.count + column]) ?? 0 != 0 {
                found.insert(channel.0)
                break
            }
        }
        return found
    }

    /// The file's own poses and time step, before import resamples them.
    mutating func keys(scale: Float, offsets reading: BVHOffsets = .add, capture: (count: Int, rate: Double)? = nil) throws -> (poses: [Pose], step: Float) {
        try expect("HIERARCHY"); try expect("ROOT"); try joint(-1)
        try expect("MOTION"); try expect("Frames")
        guard let count = Int(try next()), (2...72_000).contains(count), count * names.count < 2_000_000 else { throw StudioError("Invalid BVH frame count.") }
        try expect("Frame"); try expect("Time")
        let dt = try number()
        if let capture {
            guard count == capture.count, abs(Double(dt) * capture.rate - 1) <= 1e-5 else {
                throw StudioError("The BVH frame count or time step does not match the capture manifest.")
            }
        }
        let duration = Float(count-1) * dt
        guard dt > 0, duration <= 1200, duration * 60 * Float(names.count) < 1_999_000, scale > 0, scale <= 10 else { throw StudioError("Invalid BVH scale, duration or time step.") }
        var poses = [Pose]()
        for _ in 0..<count {
            var t = offsets, q = [Q](repeating: identityQ, count: names.count)
            for (j, axis, rot) in channels {
                let v = try number()
                if rot {
                    var a = V3.zero; a[axis] = 1
                    q[j] = q[j] * Q(angle: v * .pi / 180, axis: a)
                } else if reading.replaces(j) { t[j][axis] = v }
                else { t[j][axis] += v }
            }
            poses.append(Pose(t: t.map { $0 * scale }, q: q))
        }
        if capture != nil && i != tokens.count {
            throw StudioError("Unexpected data after the last capture frame.")
        }
        return (poses, dt)
    }

    mutating func read(scale: Float, offsets reading: BVHOffsets = .add, capture: (count: Int, rate: Double)? = nil) throws -> Clip {
        let (poses, dt) = try keys(scale: scale, offsets: reading, capture: capture)
        return try clip(poses, step: dt)
    }

    func clip(_ poses: [Pose], step dt: Float) throws -> Clip {
        let count = poses.count, duration = Float(count-1) * dt
        // Preserve the 60 Hz tick count and interior samples. The nearest
        // final tick can precede the last authored frame (e.g. 25 Hz BVH).
        let lastTick = Int((duration * 60).rounded())
        var output = [Pose]()
        output.reserveCapacity(lastTick + 1)
        for f in 0..<lastTick {
            let u = min(Float(count-1), Float(f) / (60 * dt)), a = min(count-2, Int(u))
            output.append(poses[a].mix(poses[a+1], u - Float(a)))
        }
        output.append(poses[count - 1])
        return try Clip(names: names, parents: parents, poses: output)
    }
}

enum GLTFInterpolation: String {
    case step = "STEP"
    case linear = "LINEAR"
    case cubic = "CUBICSPLINE"

    func isRigidScale(_ values: [Float]) -> Bool {
        guard self == .cubic else { return GLTF.isUnitScale(values) }
        // Unit key values alone don't rule out stretching between keys.
        // The first incoming and final outgoing derivatives are unused.
        for i in stride(from: 0, to: values.count, by: 9) {
            guard GLTF.isUnitScale(values[(i+3)..<(i+6)]) else { return false }
            if i > 0 && values[i..<(i+3)].contains(where: { $0 != 0 }) { return false }
            if i+9 < values.count && values[(i+6)..<(i+9)].contains(where: { $0 != 0 }) { return false }
        }
        return true
    }

    /// Each glTF cubic key stores an incoming derivative, value and outgoing
    /// derivative. Tangents are per second, even for nonuniformly spaced keys.
    static func hermite(_ values: [Float], width: Int, key: Int, u: Float, seconds: Float) -> SIMD4<Float> {
        func vector(_ i: Int) -> SIMD4<Float> {
            SIMD4(values[i], values[i+1], values[i+2], width == 4 ? values[i+3] : 0)
        }
        let base = (3 * key + 1) * width
        let start = vector(base)
        guard u > 0 else { return start } // Includes the hold after the final key.
        let end = vector(base + 3 * width)
        let outgoing = vector(base + width)
        let incoming = vector(base + 2 * width)
        let v = 1 - u
        let firstWeight = v * v * (1 + 2*u)
        let lastWeight = u * u * (1 + 2*v)
        let position = start * firstWeight + end * lastWeight
        return position + (outgoing * v - incoming * u) * (seconds * u * v)
    }
}

extension Clip {
    /// `index` nil reads the first animation with the joints that it and the skin name.
    static func gltf(_ g: GLTF, animation index: Int? = nil) throws -> Clip {
        try GLTFCurves(g, animation: index).clip()
    }
}

/// The validated translation and rotation curves of one animation, as authored.
struct GLTFCurves {
    struct Track {
        let joint: Int, rotation: Bool
        let interpolation: GLTFInterpolation
        let times, values: [Float]

        /// One authored key, without the tangents of a cubic curve.
        func key(_ i: Int) -> SIMD4<Float> {
            let width = rotation ? 4 : 3
            let base = interpolation == .cubic ? (3*i + 1)*width : i*width
            return SIMD4(values[base],values[base+1],values[base+2],rotation ? values[base+3] : 0)
        }
    }
    let skeleton: GLTF.Skeleton
    let tracks: [Track]
    let duration: Float

    init(_ g: GLTF, animation index: Int?) throws {
        guard !g.animations.isEmpty else { throw StudioError("This glTF has no animation.") }
        guard g.animations.indices.contains(index ?? 0) else { throw StudioError("This glTF has no animation \((index ?? 0) + 1).") }
        let animation = g.animations[index ?? 0]
        let skeleton = try g.skeleton(everyAnimation: index != nil)
        let ids = skeleton.ids
        let slots = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        var tracks = [Track]()
        var properties = Set<String>()
        var duration: Float = 0
        var total = 0
        for channel in animation.channels {
            try Task.checkCancellation()
            guard let id = channel.target.node, g.nodes.indices.contains(id),
                  animation.samplers.indices.contains(channel.sampler) else { throw StudioError("Invalid animation channel.") }
            if channel.target.path == "weights" { continue }
            guard let j = slots[id] else { throw StudioError("Invalid animation channel.") }
            let sampler = animation.samplers[channel.sampler]
            let rotation = channel.target.path == "rotation"
            let scale = channel.target.path == "scale"
            guard rotation || channel.target.path == "translation" || scale,
                  let interpolation = GLTFInterpolation(rawValue:sampler.interpolation ?? "LINEAR") else {
                throw StudioError("Use LINEAR, STEP or CUBICSPLINE translation and rotation curves.")
            }
            guard properties.insert("\(id).\(channel.target.path)").inserted else {
                throw StudioError("A glTF node has more than one curve for the same property.")
            }
            let times = try g.read(sampler.input, .time)
            let values = try g.read(sampler.output, rotation ? .rotation : .vector)
            total += values.count
            let width = rotation ? 4 : 3
            let cubic = interpolation == .cubic
            guard times[0] >= 0, times.last! <= 1200, zip(times,times.dropFirst()).allSatisfy({$0 < $1}),
                  !cubic || times.count >= 2,
                  values.count == times.count * width * (cubic ? 3 : 1), total < 16_000_000,
                  values.allSatisfy({abs($0) < 100_000}) else { throw StudioError("Invalid glTF curve data.") }
            duration = max(duration, times.last!)
            if scale {
                guard interpolation.isRigidScale(values) else {
                    throw StudioError("Bake animated scale before importing \(skeleton.names[j]).")
                }
                continue
            }
            if rotation {
                // Validate even those keys that fall between two output ticks.
                for i in stride(from: cubic ? 4 : 0, to: values.count, by: cubic ? 12 : 4) {
                    if (i / 4).isMultiple(of: 4096) { try Task.checkCancellation() }
                    let key = SIMD4<Float>(values[i],values[i+1],values[i+2],values[i+3])
                    guard simd_length_squared(key) > 1e-8 else { throw StudioError("Invalid rotation key.") }
                }
            }
            tracks.append(Track(joint:j,rotation:rotation,interpolation:interpolation,times:times,values:values))
        }
        self.skeleton = skeleton
        self.tracks = tracks
        self.duration = duration
    }

    func clip() throws -> Clip {
        let ids = skeleton.ids, rest = skeleton.rest
        let count = Int((duration*60).rounded()) + 1
        guard count >= 2, !tracks.isEmpty, count * ids.count < 2_000_000, tracks.count <= ids.count * 2 else { throw StudioError("Invalid or oversized animation.") }
        var poses = Array(repeating: rest, count: count)
        for track in tracks {
            let j = track.joint, rotation = track.rotation, interpolation = track.interpolation
            let times = track.times, values = track.values
            var a = 0
            for f in 0..<count {
                if f.isMultiple(of: 1024) { try Task.checkCancellation() }
                // Sample the end of the take on its last tick. Otherwise a
                // STEP key just after the rounded tick never appears at all.
                let time = f == count - 1 ? duration : Float(f) / 60
                while a+1 < times.count && times[a+1] <= time { a += 1 }
                let b = min(a+1, times.count-1)
                let seconds = times[b] - times[a]
                let u: Float = interpolation == .step || a == b ? 0 : max(0, (time-times[a])/seconds)
                if interpolation == .cubic {
                    let value = GLTFInterpolation.hermite(values, width:rotation ? 4 : 3, key:a, u:u, seconds:seconds)
                    if rotation {
                        // Preserve authored quaternion signs and normalize after
                        // component interpolation, without shortest-path flips.
                        guard simd_length_squared(value) > 1e-8 else { throw StudioError("Invalid cubic rotation.") }
                        poses[f].q[j] = Q(vector:simd_normalize(value))
                    } else {
                        guard abs(value.x) < 100_000, abs(value.y) < 100_000, abs(value.z) < 100_000 else {
                            throw StudioError("Invalid cubic translation.")
                        }
                        poses[f].t[j] = V3(value.x,value.y,value.z)
                    }
                } else if rotation {
                    func quat(_ i: Int) -> Q {
                        let r = SIMD4<Float>(values[i*4],values[i*4+1],values[i*4+2],values[i*4+3])
                        return Q(vector: simd_normalize(r))
                    }
                    poses[f].q[j] = simd_slerp(quat(a),quat(b),u)
                } else {
                    for k in 0..<3 { poses[f].t[j][k] = values[3*a+k] + u * (values[3*b+k]-values[3*a+k]) }
                }
            }
        }
        return try Clip(names: skeleton.names, parents: skeleton.parents, poses: poses)
    }
}
