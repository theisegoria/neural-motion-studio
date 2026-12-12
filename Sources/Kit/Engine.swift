import Foundation
import simd

private final class MotionCache: @unchecked Sendable {
    private let lock = NSLock()
    private var saved: (Project,Database,MotionModel?)?
    func read(_ project: Project, train: Bool) throws -> (Database,MotionModel?) {
        try lock.withLock {
            var key = project
            for option in ["speed","turn","interval","trajectory","blend","learned"] { key[option] = 0 }
            let hit = saved?.0 == key
            let db = try hit ? saved!.1 : Database(Clip.load(project), threshold: Float(project["contact"]),annotations:project.marks)
            var model = hit ? saved!.2 : nil
            if train && model == nil { model = try MotionModel(db) }
            saved = (key,db,model)
            return (db,train ? model : nil)
        }
    }
}

public enum Engine {
    public static let controls: [Control] = [
        Control("speed","Speed · m/s",0...3,1.2,0.05),
        Control("turn","Turn · degrees",-100...100,28,1),
        Control("interval","Search · frames",1...30,10,1),
        Control("trajectory","Trajectory weight",0...4,0.9,0.1),
        Control("blend","Half-life · frames",0.1...10,2.5,0.1),
        Control("contact","Foot clearance · m",0.005...0.2,0.055,0.005),
        Control("scale","BVH units to m",0.001...1,0.01,0.001),
        Control("learned","Export learned",0...1,0,1)
    ]
    public static let modes = ["Classical","Learned","Both"]
    public static let inputExtensions = ["bvh","glb","gltf"]
    public static let outputExtension = "nmotion"
    public static let help = """
    import clip.bvh|clip.glb|clip.gltf --out scene.nmotionproject
    features project --out clip.nmotiondb
    match project [--frame N]
    train project --out clip.nmotion
    evaluate project
    """
    private static let cache = MotionCache()

    public static func preview(_ project: Project, mode: Int, time: Double) throws -> Preview {
        let (db,model) = try cache.read(project,train: mode != 0)
        let f = min(db.features.count-1, max(0,Int(time * Double(db.features.count))))
        let (pose,id) = db.match(frame: f,project: project,model: nil)
        let orange = V3(1,0.48,0.045), blue = V3(0.18,0.74,0.98)
        var mesh = Mesh()
        let original = pose.world(db.clip.parents).t
        let minY = original.map(\.y).min()!, maxY = original.map(\.y).max()!
        let scale = 1.62 / max(0.1,maxY-minY)
        func draw(_ p: Pose,_ offset: Float,_ color: V3) {
            let points = p.world(db.clip.parents).t.map { (V3($0.x,$0.y-minY,$0.z) * scale) + V3(offset,-0.8,0) }
            for j in points.indices {
                let parent = db.clip.parents[j]
                let head = db.clip.names[j].lowercased().hasSuffix("head")
                if parent >= 0 {
                    mesh.line(points[parent],points[j],color,width: j <= 3 ? 0.115:0.075)
                }
                mesh.sphere(points[j],radius: head ? 0.107 : 0.043,color: V3(0.88,0.91,0.96))
            }
            for (i,j) in db.clip.feet.enumerated() where db.contacts[i][id] > 0 {
                mesh.box(V3(points[j].x,-0.825,points[j].z),size: V3(0.15,0.018,0.26),color: color)
            }
        }
        if mode != 1 { draw(pose,mode == 2 ? -0.53 : 0,orange) }
        if let model { draw(db.match(frame: f,project: project,model: model).0,mode == 2 ? 0.53:0,blue) }
        let q = db.query(frame: f,project: project)
        var prev = V3(0,-0.86,0)
        for j in [15,17,19] {
            let x = q[j]/db.invSD[j]+db.mean[j], z = q[j+1]/db.invSD[j+1]+db.mean[j+1]
            let point = V3(x * 0.58,-0.86,z * 0.58)
            mesh.line(prev,point,orange,width: 0.013)
            mesh.sphere(point,radius: 0.025,color: orange)
            prev = point
        }
        return Preview(mesh: mesh,metrics: [("Source","\(db.features.count) frames"),("Skeleton","\(db.clip.names.count) joints"),("Match","Frame \(id)"),("Features","27 · 60 Hz")], curves: db.contacts, labels: ["Left foot","Right foot"],duration:Double(db.features.count) / 60)
    }

    public static func export(_ project: Project, to url: URL) throws {
        let (db,model) = try cache.read(project,train: project["learned"] > 0.5)
        try db.pack(model: model).write(to: url,options: .atomic)
    }

    public static func run(_ arguments: [String]) throws -> String {
        guard arguments.count >= 2 else { throw StudioError(help) }
        let source = URL(fileURLWithPath: arguments[1])
        func out() throws -> URL {
            guard arguments.count == 4, arguments[2] == "--out" else { throw StudioError(help) }
            return URL(fileURLWithPath: arguments[3])
        }
        if arguments[0] == "import" {
            var p = Project(); p.input = try Data(contentsOf: source); p.inputName = source.lastPathComponent
            let clip = try Clip.load(p)
            try p.encoded().write(to: out(), options: .atomic)
            return "Imported \(clip.poses.count) frames at 60 Hz."
        }
        let p = try Project.read(Data(contentsOf: source))
        let (db,model) = try cache.read(p,train: ["train","evaluate"].contains(arguments[0]))
        switch arguments[0] {
        case "features","train":
            let packed = db.pack(model: model)
            try packed.write(to: out(),options: .atomic)
            return "\(packed.count) bytes, \(db.features.count) frames"
        case "match":
            let f = arguments.count == 2 ? 0 : (arguments.count == 4 && arguments[2] == "--frame" ? Int(arguments[3]) : nil)
            guard let f, db.features.indices.contains(f) else { throw StudioError("Frame out of range.") }
            let (pose,id) = db.match(frame: f,project: p,model: nil)
            return String(decoding: try JSONEncoder().encode(["match":[Float(id)],"pose":pose.vector]),as: UTF8.self)
        case "evaluate":
            let ids = Array(stride(from: 6,to: db.features.count,by: 7))
            guard !ids.isEmpty, let model else { throw StudioError("Evaluation requires at least seven frames.") }
            var error: Float = 0
            let start = Date()
            for f in ids {
                let pose = model.predict(db.standardized[f],steps: 0).world(db.clip.parents)
                let target = Pose.from(db.vector(f)).world(db.clip.parents)
                for j in pose.t.indices { error += simd_distance(pose.t[j],target.t[j]) }
            }
            let elapsed = -start.timeIntervalSinceNow * 1e6 / Double(ids.count)
            let mean = error / Float(ids.count * db.clip.names.count)
            let result: [String:Double] = ["heldOutPoseMeanMeters":Double(mean),"evaluationMicrosecondsPerFrame":elapsed,"databaseBytes":Double(db.pack(model:nil).count),"learnedBytes":Double(db.pack(model:model).count),"frames":Double(ids.count)]
            return String(decoding: try JSONEncoder().encode(result),as: UTF8.self)
        default: throw StudioError(help)
        }
    }
}
