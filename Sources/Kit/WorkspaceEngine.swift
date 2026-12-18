import Foundation
import simd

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
    public static func train(_ p: Project, source: URL? = nil, progress: @escaping TrainingProgress) throws -> [String:Double] {
        let (db,model) = try cache.read(p,train:true,progress:progress,derived:source.map(DerivedStore.directory),refresh:true)
        guard let model else { throw StudioError("No trained model.") }
        try progress(0.86,"Comparing steering and contacts",nil)
        let result = try db.compare(p,model)
        try progress(1,"Evaluation complete",nil)
        return try JSONDecoder().decode([String:Double].self,from:Data(result.utf8))
    }

    public static func exportChoice(_ p: Project, name: String, to url: URL, source: URL? = nil) throws {
        let (db,model) = try cache.read(p,train:name == "Networks" || (name == "Model" && p["learned"] > 0.5),
                                        derived:source.map(DerivedStore.directory),refresh:true)
        switch name {
        case "FootClock":
            guard source?.standardizedFileURL.resolvingSymlinksInPath() != url.standardizedFileURL.resolvingSymlinksInPath() else {
                throw StudioError("Choose a foot clock file separate from the project.")
            }
            try db.clockFile().write(to:url,options:.atomic)
        case "StanceGuide":
            guard source?.standardizedFileURL.resolvingSymlinksInPath() != url.standardizedFileURL.resolvingSymlinksInPath() else {
                throw StudioError("Choose a stance guide file separate from the project.")
            }
            try db.guideFile().write(to:url,options:.atomic)
        case "Networks":
            guard let model else { throw StudioError("No model.") }
            try db.exportNetworks(model,directory:url)
        case "Biped":
            guard source?.standardizedFileURL.resolvingSymlinksInPath() != url.standardizedFileURL.resolvingSymlinksInPath() else {
                throw StudioError("Choose a reference file separate from the project.")
            }
            try db.biped(p,to:url)
        case "Cloth": try db.cloth(url)
        default: try db.pack(model:model).write(to:url,options:.atomic)
        }
    }

    public static func stage(_ p: Project, page: Int, mode: Int, time: Double, source: URL? = nil) throws -> StageFrame {
        let isMatch = page == 2
        let (db,model) = try cache.read(isMatch ? p:p.sourceTimeline,train:isMatch && mode != 0,
                                        derived:source.map(DerivedStore.directory),refresh:true)
        if isMatch, p["recoveryPreview"] > 0, p.hasGetups {
            return try RecoveryPreview.shared.stage(p,db:db,model:model,mode:mode,time:time)
        }
        // An untitled document has no store, whatever an earlier document left in the cache.
        let derived = source == nil ? nil : db.store
        let n = db.features.count
        let f = min(n-1,max(0,Int(time * Double(n))))
        let source = db.clip
        let classical = isMatch ? try db.match(frame:f,project:p,model:nil) : (Pose.from(db.vector(f)),f)
        let id = classical.1
        let current = isMatch ? id : f
        let sourceFrame = source.sourceRows?[current] ?? current
        let file = source.spans.first { $0.contains(sourceFrame) }?.name ?? p.inputName ?? p.name
        let target = db.query(frame:f,project:p)

        func geometry(_ pose: Pose) -> Mesh {
            let articulated = pose.world(source.parents)
            let world = articulated.t
            let bottom = world.map(\.y).min() ?? 0
            let height = max(0.12,(world.map(\.y).max() ?? 1)-bottom)
            let scale = 1.48/height
            let origin = V3(0,-0.68-bottom*scale,0)
            let color = V3(0.93,0.94,0.99), amber = V3(1,0.46,0.035)
            var mesh = Mesh()
            let floor: Float = -0.73
            for k in -12...12 {
                let t = Float(k)*0.25
                let tint = k == 0 ? V3(0.14,0.17,0.22) : V3(0.055,0.066,0.095)
                mesh.line(V3(-3,floor,t),V3(3,floor,t),tint,width:0.006)
                mesh.line(V3(t,floor,-3),V3(t,floor,3),tint,width:0.006)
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
            if isMatch {
                let reference = Pose.from(db.vector(id)).world(source.parents)
                bones(reference.t,V3(0,0,-0.14),V3(0.38,0.21,0.075),ghost:true)
            }
            let start = mesh.vertices.count
            bones(world,.zero,color,ghost:false)
            mesh.mannequin = MannequinFrame(names: source.names, parents: source.parents,
                pose: Pose(t: world.map { $0*scale+origin }, q: articulated.q),
                gridEnd: gridEnd, skeleton: start..<mesh.vertices.count, floor: floor)
            let contactFrame = isMatch && (p.lockControllerFeet || p.guideStance) ? f : current
            for (j,foot) in source.feet.enumerated() where db.contacts[j][contactFrame] > 0 {
                let q = world[foot]*scale+origin
                mesh.box(V3(q.x,floor+0.018,q.z),size:V3(0.14,0.018,0.21),color:amber)
            }
            var last = V3(0.19,floor+0.012,0)
            for i in 1...36 {
                let a = Float(i)*Float.pi/18
                let next = V3(0.19*cos(a),floor+0.012,0.19*sin(a))
                mesh.line(last,next,amber,width:0.012); last = next
            }
            if isMatch {
                let root = source.poses[f].t[0]
                let forward = source.poses[f].q[0].act(V3(0,0,1))
                let inv = Q(angle:-atan2(forward.x,forward.z),axis:V3(0,1,0))
                for j in stride(from:max(source.starts[f],f-60),to:f,by:5) {
                    let d = inv.act(source.poses[j].t[0]-root)
                    mesh.sphere(V3(d.x,floor+0.023,d.z),radius:0.016,color:V3(0.38,0.43,0.51))
                }
                var prev = V3(0,floor+0.024,0)
                func value(_ i: Int) -> Float { target[i]/db.invSD[i]+db.mean[i] }
                for i in [15,17,19] {
                    let point = V3(value(i),floor+0.024,value(i+1))*V3(0.78,1,0.78)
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
            meshes.append(geometry(classical.0))
            let clipTitle = db.retarget != nil ? "Retargeted clip" : (p.cleanFeet ? "Cleaned clip" : "Source clip")
            titles.append(isMatch ? "Classical controller" : (page == 0 ? "Skeleton" : clipTitle))
        }
        if let model {
            meshes.append(geometry(try db.match(frame:f,project:p,model:model).0))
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
