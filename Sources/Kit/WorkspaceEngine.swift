import Foundation
import simd

/// A shared coordinate transform for a take. Deriving it from each pose
/// separately makes jumps disappear and stretches the actor during a crouch.
struct StagePlacement {
    let scale: Float
    let origin: V3
    let floor: Float = -0.73
    let ankleRest: Float

    init(_ clip: Clip, frame: Int) {
        let start = clip.starts[frame]
        let first = clip.poses[start].world(clip.parents).t
        let bottom = first.map(\.y).min() ?? 0
        scale = 1.48 / max(0.12, (first.map(\.y).max() ?? 1) - bottom)
        origin = V3(0,-0.68-bottom*scale,0)
        // Use the lower foot for both sides. A take may start in single support.
        ankleRest = clip.feet.map { first[$0].y }.min() ?? bottom
    }

    func marker(landing: V3) -> Float {
        floor + 0.018 + (landing.x-ankleRest)*scale
    }
}

/// Playback requests use the same 60 Hz advance in the old facing frame as
/// plantPose. The sum of the arc is independent of seek order and clip length.
struct StageTravel {
    let distance, turn: Double

    init(_ project: Project) {
        distance = project["speed"] / 60
        turn = project["turn"] * .pi / (180 * 60)
    }

    func at(_ ticks: Int) -> (point: V3, yaw: Float) {
        let n = Double(ticks), half = turn / 2
        let radius = distance * (abs(half) < 1e-10 ? n : sin(n*half) / sin(half))
        let bearing = (n-1) * half
        return (V3(Float(radius*sin(bearing)), 0, Float(radius*cos(bearing))), Float(n * turn))
    }
}

/// A take has measured landing points, not a complete terrain scan. Keep small
/// separate pads under those locations and leave unsampled space open.
struct StageSupports: Sendable {
    struct Landing: Sendable {
        let start, end: Int
        let point: V3
    }
    var pads: [Landing] = []
    var low = Float.infinity, high = -Float.infinity

    static func measure(_ clip: Clip, _ joints: [Pose], _ starts: [[Int]],
                        _ landings: [[V3]]) -> [Int: Self] {
        var takes = [Int: Self]()
        for f in joints.indices {
            for (side, foot) in clip.feet.enumerated() where starts[side][f] == f {
                let end = min(clip.ends[f], f + Int(landings[side][f].z))
                var point = joints[(f + end) / 2].t[foot]
                point.y = landings[side][f].x
                takes[clip.starts[f], default: Self()].add(Landing(start: f, end: end, point: point))
            }
        }
        return takes
    }

    private mutating func add(_ landing: Landing) {
        low = min(low, landing.point.y)
        high = max(high, landing.point.y)
        pads.append(landing)
    }

    /// The same reference plane and landing locations for both comparison panes.
    struct Pad {
        let center: V3
        let yaw: Float
    }

    func layout(_ clip: Clip, _ frame: Int, _ placement: StagePlacement, travel: StageTravel? = nil) ->
        (floor: Float, transform: SIMD4<Float>, pads: [Pad]) {
        let start = clip.starts[frame], root = clip.poses[frame].t[0]
        func sourceYaw(_ index: Int) -> Float {
            let forward = clip.poses[index].q[0].act(V3(0,0,1))
            return atan2(forward.x, forward.z)
        }
        let host = travel?.at(frame - start)
        let delta = (host?.point ?? (root - clip.poses[start].t[0])) * placement.scale
        let yaw = host?.yaw ?? sourceYaw(frame)
        let grid = SIMD4(delta.x, delta.z, sin(yaw), cos(yaw))
        guard !pads.isEmpty else { return (placement.floor, grid, []) }
        let level = placement.floor + min(0, (low - placement.ankleRest) * placement.scale)
        guard (high - low) * placement.scale > 0.026 else { return (level, grid, []) }
        let inverse = Q(angle: -yaw, axis: V3(0,1,0))
        var result = [Pad]()
        // Bound the lookup and drawing cost for long takes with dense or noisy contact marks.
        var left = 0, right = pads.count
        while left < right {
            let mid = (left + right) / 2
            if pads[mid].start <= frame + 60 { left = mid + 1 } else { right = mid }
        }
        for landing in pads[..<left].suffix(12) where landing.end >= frame - 60 {
            let middle = (landing.start + landing.end) / 2
            let facing = sourceYaw(middle)
            var relative = landing.point - root
            var angle = facing
            if let travel, let host {
                // Keep the recorded lateral offset and elevation, then place the
                // support on the requested path at the middle of this stance.
                let target = travel.at(middle - start)
                let offset = landing.point - clip.poses[middle].t[0]
                relative = target.point - host.point + Q(angle:target.yaw-facing, axis:V3(0,1,0)).act(offset)
                angle = target.yaw
            }
            var p = inverse.act(relative) * placement.scale
            p.y = placement.floor + (landing.point.y - placement.ankleRest) * placement.scale
            if abs(p.x) < 2 && abs(p.z) < 2 { result.append(Pad(center:p, yaw:angle-yaw)) }
        }
        return (level, grid, result)
    }
}

extension Engine {
    public static let weighting = [
        Control("footPosition","Foot positions",0...4,1,0.05),
        Control("footVelocity","Foot velocities",0...4,1,0.05),
        Control("hipVelocity","Hip velocity",0...4,1,0.05),
        Control("trajectory","Trajectory positions",0...4,0.9,0.05),
        Control("facing","Trajectory facing",0...4,0.9,0.05)
    ]

    static func weights(_ project: Project) -> [Float] {
        zip(weighting,[6,6,3,6,6]).flatMap { control,count -> [Float] in
            let value = Float(project.values[control.key] ?? control.initial)
            return [Float](repeating:min(4,max(0,value)),count:count)
        }
    }

    /// `source` is the saved project file of an open document. The derived store beside it
    /// supplies cleaned and retargeted poses when current and is written after a computation.
    public static func train(_ p: Project, source: URL? = nil, session: MotionCache? = nil,
                             progress: @escaping TrainingProgress) throws -> [String:Double] {
        try train(p,source:source,session:session ?? cache,results:.current,progress:progress)
    }

    static func train(_ p: Project, source: URL? = nil, session: MotionCache, results: TrainedResults?,
                      progress: @escaping TrainingProgress) throws -> [String:Double] {
        let start = ContinuousClock.now
        let (db,model) = try session.read(p,train:true,progress:progress,derived:source.map(DerivedStore.directory),refresh:true)
        guard let model else { throw StudioError("No trained model.") }
        // Before the comparison below, which can still be cancelled.
        if let results {
            try results.store(model.payload(),key:p.trainingKey(),name:p.name,seconds:(ContinuousClock.now-start) / .seconds(1))
        }
        try progress(0.86,"Comparing steering and contacts",nil)
        let result = try db.compare(p,model)
        try progress(1,"Evaluation complete",nil)
        return try JSONDecoder().decode([String:Double].self,from:Data(result.utf8))
    }

    public static func exportChoice(_ p: Project, name: String, to url: URL, source: URL? = nil,
                                    session: MotionCache? = nil) throws {
        try checkExportDestination(url, project: source)
        let (db,model) = try (session ?? cache).read(p,train:name == "Networks" || (name == "Model" && p["learned"] > 0.5),
                                        derived:source.map(DerivedStore.directory),refresh:true)
        try Task.checkCancellation()
        switch name {
        case "FootClock":
            try db.clockFile().write(to:url,options:.atomic)
        case "StanceGuide":
            try db.guideFile().write(to:url,options:.atomic)
        case "Networks":
            guard let model else { throw StudioError("No model.") }
            try db.exportNetworks(model,directory:url)
        case "Biped":
            try db.biped(p,to:url)
        case "Cloth": try db.cloth(url)
        case "Database", "Model": try db.pack(model:model).write(to:url,options:.atomic)
        default: throw StudioError("Unknown export type.")
        }
    }

    public static func stage(_ p: Project, page: Int, mode: Int, time: Double, source: URL? = nil,
                             session: MotionCache? = nil) throws -> StageFrame {
        try stage(p, page: page, mode: mode, time: time, source: source, session: session, asset: .bundled)
    }

    // The command-line test host has no app resources. It can supply the same
    // decoded panels without changing the production bundle lookup.
    static func stage(_ p: Project, page: Int, mode: Int, time: Double, source: URL? = nil,
                      session: MotionCache? = nil, asset: MannequinAsset?) throws -> StageFrame {
        try Task.checkCancellation()
        let isMatch = page == 2
        let (db,model) = try (session ?? cache).read(isMatch ? p:p.sourceTimeline,train:isMatch && mode != 0,
                                        derived:source.map(DerivedStore.directory),refresh:true)
        try Task.checkCancellation()
        if isMatch, p["recoveryPreview"] > 0, p.hasGetups {
            return try RecoveryPreview.shared.stage(p,db:db,model:model,mode:mode,time:time)
        }
        // An untitled document has no store, whatever an earlier document left in the cache.
        let derived = source == nil ? nil : db.store
        let n = db.features.count
        let f = ClipTimeline.frame(at: time, count: n)
        let source = db.clip
        let classical = isMatch ? try db.match(frame:f,project:p,model:nil) : (Pose.from(db.vector(f)),f)
        let id = classical.1
        let current = isMatch ? id : f
        let sourceFrame = source.sourceRows?[current] ?? current
        let file = source.spans.first { $0.contains(sourceFrame) }?.name ?? p.inputName ?? p.name
        let target = db.query(frame:f,project:p)

        let placement = StagePlacement(source,frame:f)
        let scale = placement.scale, origin = placement.origin
        let travel = isMatch ? StageTravel(p) : nil
        let support = (db.stageSupports[source.starts[f]] ?? StageSupports()).layout(source, f, placement, travel: travel)
        // The playhead drives the query. Both panes compare against the raw
        // database row selected by the classical search, before blending or IK.
        let reference = isMatch ? Pose.from(db.vector(current)).world(source.parents) : nil
        func geometry(_ pose: Pose, row: Int) -> Mesh {
            let articulated = pose.world(source.parents)
            let world = articulated.t
            let color = V3(0.93,0.94,0.99), amber = V3(1,0.46,0.035)
            var mesh = Mesh()
            let floor = support.floor
            // Keep the skeleton fallback on the same world grid as the Metal floor.
            let grid = support.transform, spacing = 0.25 * scale
            func local(_ x: Float, _ z: Float) -> V3 {
                V3(grid.w*x - grid.z*z, floor, grid.z*x + grid.w*z)
            }
            let extent = max(3, 12 * spacing)
            for k in -12...12 {
                func line(_ center: Float) -> (Float, V3) {
                    let id = (center / spacing).rounded() + Float(k)
                    let major = id.truncatingRemainder(dividingBy:4) == 0
                    return (id * spacing - center, major ? V3(0.14,0.17,0.22) : V3(0.055,0.066,0.095))
                }
                let (x, tx) = line(grid.x), (z, tz) = line(grid.y)
                mesh.line(local(-extent,z),local(extent,z),tz,width:0.006)
                mesh.line(local(x,-extent),local(x,extent),tx,width:0.006)
            }
            let gridEnd = mesh.vertices.count
            func bones(_ points: [V3], _ offset: V3, _ tint: V3, ghost: Bool) {
                for i in points.indices {
                    let point = points[i]*scale+origin+offset
                    let parent = source.parents[i]
                    let head = source.names[i].lowercased().hasSuffix("head")
                    if parent >= 0 {
                        mesh.line(points[parent]*scale+origin+offset,point,tint,width:ghost ? 0.021:0.065)
                    }
                    if points.count < 65 || head {
                        mesh.sphere(point,radius:ghost ? (head ? 0.036:0.015) : (head ? 0.088:0.033),color:tint)
                    }
                }
            }
            if let reference {
                bones(reference.t,V3(0,0,-0.14),V3(0.38,0.21,0.075),ghost:true)
            }
            let start = mesh.vertices.count
            bones(world,.zero,color,ghost:false)
            mesh.mannequin = MannequinFrame(names: source.names, parents: source.parents,
                pose: Pose(t: world.map { $0*scale+origin }, q: articulated.q),
                gridEnd: gridEnd, skeleton: start..<mesh.vertices.count, floor: floor,
                groundTransform: support.transform, metresPerUnit: 1/scale, asset: asset)
            for anchor in support.pads {
                // The top face stays exactly at measured support height. Small
                // insets on the edge distinguish it from the live contact marker.
                let rotation = Q(angle: anchor.yaw, axis: V3(0,1,0))
                let at = anchor.center + rotation.act(V3(0, 0, 0.05))
                mesh.box(at - V3(0, 0.02, 0), size: V3(0.21,0.04,0.34), color: V3(0.096,0.155,0.207), rotation: rotation)
                mesh.box(at + rotation.act(V3(0, 0.001, -0.151)), size: V3(0.18,0.002,0.009),
                         color: V3(0.65,0.50,0.28), rotation: rotation)
            }
            let contactFrame = isMatch && (p.lockControllerFeet || p.guideStance) ? f : row
            for (j,foot) in source.feet.enumerated() where db.contacts[j][contactFrame] > 0 {
                let q = world[foot]*scale+origin
                let y = placement.marker(landing:db.landings[j][contactFrame])
                mesh.box(V3(q.x,y,q.z),size:V3(0.14,0.018,0.21),color:amber)
            }
            var last = V3(0.19,floor+0.012,0)
            for i in 1...36 {
                let a = Float(i)*Float.pi/18
                let next = V3(0.19*cos(a),floor+0.012,0.19*sin(a))
                mesh.line(last,next,amber,width:0.012); last = next
            }
            if let travel {
                let host = travel.at(f - source.starts[f])
                let inv = Q(angle:-host.yaw,axis:V3(0,1,0))
                for j in stride(from:max(source.starts[f],f-60),to:f,by:5) {
                    let d = inv.act(travel.at(j - source.starts[f]).point - host.point)
                    mesh.sphere(V3(d.x*scale,floor+0.023+(source.poses[j].t[0].y-source.poses[source.starts[f]].t[0].y)*scale,d.z*scale),radius:0.016,color:V3(0.38,0.43,0.51))
                }
                var prev = V3(0,floor+0.024,0)
                func value(_ i: Int) -> Float { target[i]/db.invSD[i]+db.mean[i] }
                for i in [15,17,19] {
                    let point = V3(value(i)*scale,floor+0.024,value(i+1)*scale)
                    let heading = V3(value(i+6),0,value(i+7))
                    let tangent = V3(heading.z,0,-heading.x)
                    mesh.line(prev,point,amber,width:0.016)
                    mesh.sphere(point,radius:0.035,color:amber)
                    let arrow = point+heading*0.15
                    mesh.line(point,arrow,amber,width:0.018)
                    for sign in [-1,1] { mesh.line(arrow,arrow-heading*0.05+tangent*Float(sign)*0.035,amber,width:0.013) }
                    prev = point
                }
            }
            return mesh
        }
        var meshes = [Mesh](), titles = [String]()
        if !isMatch || mode != 1 {
            meshes.append(geometry(classical.0,row:current))
            let clipTitle = db.retarget != nil ? "Retargeted clip" : (p.cleanFeet ? "Cleaned clip" : "Source clip")
            titles.append(isMatch ? "Classical controller" : (page == 0 ? "Skeleton" : clipTitle))
        }
        if let model {
            let learned = try db.match(frame:f,project:p,model:model)
            meshes.append(geometry(learned.0,row:learned.1))
            titles.append("Learned controller")
        }
        var metrics = [("Features","27"),("Rate","60 Hz")]
        if isMatch && p.guideStance {
            metrics.append(("Stance intervals",String(db.stanceGuide.spans.reduce(0,+))))
        }
        return StageFrame(panes:meshes,titles:titles,curves:db.contacts,labels:["L contact","R contact"],
                          duration:Double(n)/60,count:n,current:current,clip:file,joints:source.names,
                          feet:source.feet,cuts:source.segments,clips:source.spans,sourceFrame:sourceFrame,
                          timelineTags:source.timelineTags(p.marks),
                          cleanup:db.cleanup,retarget:db.retarget,
                          derived:derived,metrics:metrics)
    }
}
