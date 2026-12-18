import Foundation
import simd

/// Cache one scrub sequence per controller. Mesh construction stays on demand.
final class RecoveryPreview: @unchecked Sendable {
    static let shared = RecoveryPreview()
    private let lock = NSLock()
    private var cached: [Bool:(Project, RecoveryRun)] = [:]

    private func run(_ project: Project, db: Database, model: MotionModel?) throws -> RecoveryRun {
        try lock.withLock {
            let learned = model != nil
            if let old = cached[learned], old.0 == project { return old.1 }
            let choice = Int(project["recoveryPreview"])
            let start: RecoveryRun.Start
            if choice <= 4 { start = .pose(choice) }
            else {
                let tags = project.getupTags, i = choice-5
                guard tags.indices.contains(i) else { throw StudioError("Choose an available getup range.") }
                start = .row(tags.prefix(i).reduce(0) { $0+$1.last-$1.first+1 })
            }
            let x = db.query(frame:0,project:project)
            let steering = x.indices.map { x[$0]/db.invSD[$0]+db.mean[$0] }
            let replay = try RecoveryRun.execute(db.pack(model:model),start:start,steering:steering,project:project)
            cached[learned] = (project,replay)
            return replay
        }
    }

    func stage(_ project: Project, db: Database, model: MotionModel?, mode: Int, time: Double) throws -> StageFrame {
        let run = try run(project,db:db,model:model)
        let n = run.report.frames, f = min(n-1,max(0,Int(time*Double(n))))
        let clip = db.clip
        func draw(_ sample: RecoveryRun) -> Mesh {
            let values: [Float] = sample.frames.withUnsafeBytes { raw in
                let base = f*sample.report.packetBytes+32
                return (0..<clip.names.count).flatMap { j in
                    (0..<7).map { k in raw.loadUnaligned(fromByteOffset:base+52*j+4*k,as:Float.self) }
                }
            }
            let pose = Pose.from(values).world(clip.parents)
            var mesh = Mesh()
            let axis = V3(0.08,0.1,0.14), floor = V3(0,-0.68,0)
            for j in -8...8 {
                let t = Float(j)*0.25
                mesh.line(floor+V3(t,0,-2),floor+V3(t,0,2),axis,width:0.006)
                mesh.line(floor+V3(-2,0,t),floor+V3(2,0,t),axis,width:0.006)
            }
            let transform = clip.poses[0].world(clip.parents).t
            let length = max(0.5,(transform.map(\.y).max() ?? 1)-(transform.map(\.y).min() ?? 0))
            let origin = V3(pose.t[0].x,0,pose.t[0].z)
            let points = pose.t.map { floor+($0-origin)*(1.38/length) }
            let gridEnd = mesh.vertices.count
            let color = f < run.report.normalAtTick ? V3(1,0.51,0.09):V3(0.25,0.77,1)
            for (j,p) in points.enumerated() {
                let parent = clip.parents[j]
                if parent >= 0 { mesh.line(points[parent],p,color,width:0.058) }
                if points.count < 65 {
                    mesh.sphere(p,radius:clip.names[j].lowercased().hasSuffix("head") ? 0.083:0.03,color:V3(0.9,0.93,1))
                }
            }
            mesh.mannequin = MannequinFrame(names: clip.names, parents: clip.parents,
                pose: Pose(t: points, q: pose.q), gridEnd: gridEnd,
                skeleton: gridEnd..<mesh.vertices.count, floor: floor.y)
            return mesh
        }
        var meshes = [Mesh](), labels = [String]()
        if mode != 1 {
            let classical = model == nil ? run:try self.run(project,db:db,model:nil)
            meshes.append(draw(classical)); labels.append("Classical controller")
        }
        if model != nil { meshes.append(draw(run)); labels.append("Learned controller") }
        return StageFrame(panes:meshes,titles:labels,duration:Double(n)/60,count:n,current:f,
                          clip:run.report.matchedSource,joints:clip.names,feet:clip.feet,
                          cuts:[run.report.normalAtTick,n],metrics:[("Recovery row",String(run.report.matchedRow))])
    }
}
