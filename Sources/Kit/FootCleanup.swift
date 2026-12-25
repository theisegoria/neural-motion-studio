import Foundation
import simd

extension Project {
    /// The original embedded clips and their annotations remain authoritative.
    public var cleanFeet: Bool {
        get { values["cleanFeet"] == 1 }
        set { values["cleanFeet"] = newValue ? 1 : nil }
    }
}

public struct FootCleanupReport: Codable, Sendable {
    public let intervals: Int
    public let contactPairs: Int
    public let beforeMetersPerSecond: Double?
    public let afterMetersPerSecond: Double?
    public let afterSpatialMetersPerSecond: Double?
    public let maximumSupportAdjustmentMeters: Double
    public let maximumPlantResidualMeters: Double
    public let maximumRootDropMeters: Double
    public let unreachableFrames: [Int]
}

enum FootCleanup {
    static let easeFrames = 6
    static let dropLimit: Float = 0.03

    private struct Leg {
        let hip, knee, foot: Int
        init(_ clip: Clip,_ joint: Int) throws {
            foot = joint
            knee = clip.parents[foot]
            guard knee > 0, clip.parents[knee] > 0 else {
                throw StudioError("Assign each foot to the end of a hip, knee and ankle chain.")
            }
            hip = clip.parents[knee]
        }
    }

    /// Each binary plant contributes one unit of weight. Average relative to the first point
    /// to avoid losing precision when the capture origin is far from the character.
    private static func offsets(_ world: [Pose],_ leg: Leg,_ mask: [Float],_ clip: Clip) -> ([V3],Int,Float) {
        let points = world.map { $0.t[leg.foot] }
        var adjustment: Float = 0
        var result = Array(repeating:V3.zero,count:points.count)
        var intervals = 0
        var start = 0
        for end in clip.segments {
            var i = start
            while i < end {
                guard mask[i] > 0 else { i += 1; continue }
                let first = i
                var delta = V3.zero
                var ground = points[i].y
                while i < end && mask[i] > 0 {
                    ground = min(ground,points[i].y)
                    delta += points[i] - points[first]
                    i += 1
                }
                intervals += 1
                var target = points[first] + delta / Float(i-first)
                // A joint centre is above the sole. A single low observation can
                // put the rest of the stance out of reach. Intersect the per-frame
                // reach spheres at the fixed mean XZ, allowing the hip descent.
                // Never raise a plant above its least-squares ankle height.
                let averageY = target.y
                var feasible = ground
                for f in first..<i {
                    let p = world[f].t
                    let length = simd_distance(p[leg.hip],p[leg.knee]) + simd_distance(p[leg.knee],p[leg.foot])
                    let d = p[leg.hip]-target
                    let vertical = sqrt(max(0,length*length-d.x*d.x-d.z*d.z))
                    feasible = max(feasible,p[leg.hip].y-dropLimit-vertical)
                }
                target.y = min(averageY,feasible)
                adjustment = max(adjustment,target.y-ground)
                for f in first..<i { result[f] = target-points[f] }
            }
            // Ease the boundary offsets through adjacent swing frames. If a gap is short,
            // crossfade the two offsets instead of extending either across the next plant.
            i = start
            while i < end {
                guard mask[i] == 0 else { i += 1; continue }
                let a = i
                while i < end && mask[i] == 0 { i += 1 }
                let width = min(easeFrames+1,i-a+1)
                func weight(_ distance: Int) -> Float {
                    let u = Float(max(0,width-distance)) / Float(width)
                    return u*u*(3-2*u)
                }
                for f in a..<i {
                    if a > start { result[f] += result[a-1] * weight(f-a+1) }
                    if i < end { result[f] += result[i] * weight(i-f) }
                }
            }
            start = end
        }
        return (result,intervals,adjustment)
    }

    /// Minimum hip descent from the horizontal projection of the reach sphere.
    /// A max envelope of critically damped releases retains the required descent on the plant.
    private static func drops(_ clip: Clip,_ legs: [Leg],_ world: [Pose],
                              _ corrections: [[V3]],_ mask: [[Float]]) throws -> [Float] {
        var result = Array(repeating:Float.zero,count:world.count)
        for f in world.indices {
            if f.isMultiple(of:128) { try Task.checkCancellation() }
            let p = world[f].t
            var required: Float = 0
            for (side,leg) in legs.enumerated() where mask[side][f] > 0 {
                let upper = simd_distance(p[leg.hip],p[leg.knee])
                let lower = simd_distance(p[leg.knee],p[leg.foot])
                guard min(upper,lower) > 1e-6 else { throw StudioError("Leg bones must have nonzero length.") }
                if simd_length_squared(corrections[side][f]) < 1e-14 { continue }
                let d = p[leg.hip] - (p[leg.foot] + corrections[side][f])
                let length = upper+lower
                let availableY = sqrt(max(0,length*length-d.x*d.x-d.z*d.z))
                required = max(required,min(dropLimit,d.y-availableY))
            }
            if required > 0 {
                for n in max(clip.starts[f],f-easeFrames)...min(clip.ends[f],f+easeFrames) {
                    let t = Float(abs(f-n))
                    result[n] = max(result[n],required*(1+t)*exp(-t))
                }
            }
        }
        return result
    }

    private static func perpendicular(_ direction: V3) -> V3 {
        let axis: V3 = abs(direction.z) < 0.9 ? V3(0,0,1) : V3(1,0,0)
        return simd_normalize(axis-direction*simd_dot(direction,axis))
    }

    /// A straight leg has no measurable bend plane. Carry the nearest reliable
    /// plane through the character's turn, never across a cut. For an entirely
    /// straight stance, prefer the character's forward axis over a room axis.
    private static func straightKneePole(_ axis: V3,_ leg: Leg,_ frame: Int,
                                         _ clip: Clip,_ world: [Pose]) -> V3 {
        let root = world[frame].q[0]
        for distance in 1...easeFrames {
            for side in 0...1 {
                let neighbour = side == 0 ? frame-distance : frame+distance
                guard neighbour >= clip.starts[frame], neighbour <= clip.ends[frame] else { continue }
                let other = world[neighbour]
                let upper = other.t[leg.knee]-other.t[leg.hip]
                let lower = other.t[leg.foot]-other.t[leg.knee]
                let normal = (root * other.q[0].inverse).act(simd_cross(upper,lower))
                let pole = simd_cross(axis,normal)
                // Avoid magnifying roundoff near full extension or an edge-on plane.
                if simd_length_squared(pole) > 1e-8 * simd_length_squared(upper) * simd_length_squared(lower) {
                    return simd_normalize(pole)
                }
            }
        }
        // Z-up import rotates the root about X, leaving local +X as the
        // character's right axis. Local +Z can point straight up. Construct
        // the bend plane from the actual output root, including on a target
        // whose reference pose uses different local limb axes.
        let right = root.act(V3(1,0,0))
        let pole = simd_cross(axis,right)
        if simd_length_squared(pole) > 1e-8 { return simd_normalize(pole) }
        // A sideways split has no unique bend in that plane. Prefer a level
        // heading when the right axis is not itself vertical.
        let heading = simd_cross(right,V3(0,1,0))
        let projected = heading-axis*simd_dot(heading,axis)
        return simd_length_squared(projected) > 1e-8 ? simd_normalize(projected) : perpendicular(axis)
    }

    private static func rotation(_ from: V3,_ to: V3) -> Q {
        let a = simd_normalize(from), b = simd_normalize(to)
        let q = Q(real:1+simd_dot(a,b),imag:simd_cross(a,b))
        guard simd_length_squared(q.vector) > 1e-12 else { return Q(real:0,imag:perpendicular(a)) }
        return Q(vector:simd_normalize(q.vector))
    }

    /// Rotate both segments in world space, then compensate at the ankle so toes retain
    /// their source orientation. Local translations below the root are never edited.
    private static func solve(_ leg: Leg,_ parents: [Int],_ world: Pose,_ delta: V3,
                              _ pose: inout Pose, straightPole: (V3) -> V3) throws {
        if simd_length_squared(delta) < 1e-14 { return }
        let upper = world.t[leg.knee]-world.t[leg.hip]
        let lower = world.t[leg.foot]-world.t[leg.knee]
        let a = simd_length(upper), b = simd_length(lower)
        guard min(a,b) > 1e-6 else { throw StudioError("Leg bones must have nonzero length.") }
        let goal = upper+lower+delta
        let distance = simd_length(goal)
        let axis = distance > 1e-7 ? goal / distance : simd_normalize(upper)
        let span = min(a+b,max(distance,abs(a-b),1e-7))
        let along = min(a,max(-a,(a*a-b*b+span*span)/(2*span)))
        let height = sqrt(max(0,a*a-along*along))
        let source = upper+lower
        let oldAxis = simd_length_squared(source) > 1e-12 ? simd_normalize(source) : axis
        let bend = upper-oldAxis*simd_dot(upper,oldAxis)
        let pole = simd_length_squared(bend) > 1e-12
            ? rotation(oldAxis,axis).act(simd_normalize(bend)) : straightPole(axis)
        let first = axis*along + pole*height
        let second = axis*span-first
        let hip = rotation(upper,first)*world.q[leg.hip]
        let knee = rotation(lower,second)*world.q[leg.knee]
        pose.q[leg.hip] = world.q[parents[leg.hip]].inverse*hip
        pose.q[leg.knee] = hip.inverse*knee
        pose.q[leg.foot] = knee.inverse*world.q[leg.foot]
    }

    static func reach(_ clip: Clip,joint: Int,goal: V3,pose: inout Pose) throws {
        let world = pose.world(clip.parents)
        try solve(Leg(clip,joint),clip.parents,world,goal-world.t[joint],&pose,straightPole:perpendicular)
    }

    static func apply(_ source: Clip, world: [Pose], mask: [[Float]]) throws -> (clip: Clip, report: FootCleanupReport) {
        let legs = try source.feet.map { try Leg(source,$0) }
        guard Set(legs.flatMap { [$0.hip,$0.knee,$0.foot] }).count == 6 else {
            throw StudioError("Choose separate left and right leg chains.")
        }
        var changes = [[V3]](), intervals = 0
        var adjustment: Float = 0, residual: Float = 0
        for (side,leg) in legs.enumerated() {
            let (offset,count,rise) = offsets(world,leg,mask[side],source)
            changes.append(offset)
            intervals += count
            adjustment = max(adjustment,rise)
        }
        let drop = try drops(source,legs,world,changes,mask)
        var output = source.poses
        var before = 0.0, after = 0.0, spatial = 0.0, pairs = 0, missed = [Int]()
        var previous = world[0]
        for f in world.indices {
            if f.isMultiple(of:64) { try Task.checkCancellation() }
            let descent = V3(0,drop[f],0)
            output[f].t[0] -= descent
            for (side,leg) in legs.enumerated() {
                let compensation = mask[side][f] > 0 ? descent : .zero
                try solve(leg,source.parents,world[f],changes[side][f]+compensation,&output[f]) { axis in
                    straightKneePole(axis,leg,f,source,world)
                }
            }
            let corrected = output[f].world(source.parents)
            var unresolved = false
            for (side,j) in source.feet.enumerated() where mask[side][f] > 0 {
                let target = world[f].t[j] + changes[side][f]
                let error = simd_distance(corrected.t[j],target)
                residual = max(residual,error)
                if error > 0.0001 { unresolved = true }
                guard f > source.starts[f], mask[side][f-1] > 0 else { continue }
                let original = world[f].t[j]-world[f-1].t[j]
                let adjusted = corrected.t[j]-previous.t[j]
                before += Double(hypot(original.x,original.z))*60
                after += Double(hypot(adjusted.x,adjusted.z))*60
                spatial += Double(simd_length(adjusted))*60
                pairs += 1
            }
            if unresolved { missed.append(f) }
            previous = corrected
        }
        let report = FootCleanupReport(intervals:intervals,contactPairs:pairs,
            beforeMetersPerSecond:pairs == 0 ? nil : before / Double(pairs),
            afterMetersPerSecond:pairs == 0 ? nil : after / Double(pairs),
            afterSpatialMetersPerSecond:pairs == 0 ? nil : spatial / Double(pairs),
            maximumSupportAdjustmentMeters:Double(adjustment),maximumPlantResidualMeters:Double(residual),
            maximumRootDropMeters:Double(drop.max() ?? 0),unreachableFrames:missed)
        return (try source.replacingPoses(output),report)
    }
}
