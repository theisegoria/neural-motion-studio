import Foundation
import simd
@testable import StudioKit

/// An original walk that follows the clip contract shared with Neural Biped Studio: GLB 2.0, metres,
/// +Y up, +Z forward, left on +X, 60 fps, identity rest rotations, one animation per scenario.
/// Steps are planted by construction, so the file needs no recording.
enum ContractClip {
    static let names = ["Hips","Spine","Chest","Neck","LeftUpperArm","LeftForearm","LeftHand","RightUpperArm","RightForearm","RightHand",
                        "LeftThigh","LeftShin","LeftFoot","LeftToe","RightThigh","RightShin","RightFoot","RightToe"]
    static let parents = [-1,0,1,2,2,4,5,2,7,8,0,10,11,12,0,14,15,16]
    static let offsets: [V3] = [V3(0,0.9,0),V3(0,0.14,0),V3(0,0.2,0),V3(0,0.24,0),
        V3(0.18,0.16,0),V3(0,-0.28,0),V3(0,-0.25,0),V3(-0.18,0.16,0),V3(0,-0.28,0),V3(0,-0.25,0),
        V3(0.1,0,0),V3(0,-0.45,0),V3(0,-0.43,0),V3(0,-0.05,0.14),V3(-0.1,0,0),V3(0,-0.45,0),V3(0,-0.43,0),V3(0,-0.05,0.14)]

    /// `turn` is the heading change to the left over the take, in radians.
    static func poses(frames: Int, turn: Float) -> [Pose] {
        let cycle: Float = 60, speed: Float = 0.9/60, y = V3(0,1,0), x = V3(1,0,0)
        func heading(_ f: Float) -> Float { turn*min(1,max(0,f/Float(frames-1))) }
        // The pelvis path, sampled finely enough for the footfalls on either side of the take.
        var path = [Int:V3](), p = V3.zero
        for f in 0...(frames+120) { path[f] = p; p += Q(angle:heading(Float(f)),axis:y).act(V3(0,0,speed)) }
        p = .zero
        for f in stride(from:-1,through:-120,by:-1) { p -= Q(angle:heading(Float(f)),axis:y).act(V3(0,0,speed)); path[f] = p }
        func plant(_ side: Int,_ step: Int) -> (V3,Q) {
            let middle = step*Int(cycle) + (side == 0 ? 0 : Int(cycle)/2)
            let q = Q(angle:heading(Float(middle)),axis:y)
            return ((path[max(-120,min(frames+120,middle))] ?? .zero) + q.act(V3(side == 0 ? 0.1 : -0.1,0.05,0)),q)
        }
        return (0..<frames).map { f in
            var q = [Q](repeating:identityQ,count:names.count), t = offsets
            q[0] = Q(angle:heading(Float(f)),axis:y)
            t[0] = path[f]! + V3(0,0.88,0)
            let phase = Float(f)/cycle*2*Float.pi
            q[4] = Q(angle:0.35*cos(phase),axis:x); q[7] = Q(angle:-0.35*cos(phase),axis:x)
            q[5] = Q(angle:-0.35,axis:x); q[8] = q[5]
            for side in 0...1 {
                // Planted for 0.6 of the cycle around the middle of each step, then swung to the next.
                let u = Float(f)/cycle - (side == 0 ? 0 : 0.5), step = Int(u.rounded()), local = u-Float(step)
                var (foot,facing) = plant(side,step)
                if abs(local) > 0.3 {
                    let from = local > 0 ? step : step-1
                    let s = local > 0 ? (local-0.3)/0.4 : (local+0.7)/0.4, e = s*s*(3-2*s)
                    let a = plant(side,from), b = plant(side,from+1)
                    foot = a.0 + (b.0-a.0)*e + V3(0,0.1*sin(s * .pi),0)
                    facing = simd_slerp(a.1,b.1,e)
                }
                let thigh = side == 0 ? 10 : 14, forward = q[0].act(V3(0,0,1))
                let hip = t[0]+q[0].act(offsets[thigh]), line = foot-hip, length = min(0.8799,simd_length(line)), axis = simd_normalize(line)
                let along = (0.45*0.45-0.43*0.43+length*length)/(2*length)
                let pole = simd_normalize(forward-axis*simd_dot(forward,axis))
                let knee = hip+axis*along+pole*sqrt(max(0,0.45*0.45-along*along))
                func bone(_ from: V3,_ to: V3) -> Q {
                    let up = simd_normalize(from-to), side = simd_normalize(simd_cross(up,forward))
                    return Q(simd_float3x3(side,up,simd_cross(side,up)))
                }
                let upper = bone(hip,knee), lower = bone(knee,foot)
                q[thigh] = q[0].inverse*upper
                q[thigh+1] = upper.inverse*lower
                q[thigh+2] = lower.inverse*facing
            }
            return Pose(t:t,q:q)
        }
    }

    static let straightFrames = 241, turnFrames = 241

    /// One straight take and one that turns 90° to the left.
    static func glb() -> Data {
        var binary = Data(), views = [[String:Any]](), accessors = [[String:Any]](), animations = [[String:Any]]()
        func add(_ values: [Float],_ type: String,_ width: Int) -> Int {
            views.append(["buffer":0,"byteOffset":binary.count,"byteLength":values.count*4])
            accessors.append(["bufferView":views.count-1,"componentType":5126,"count":values.count/width,"type":type])
            for v in values { withUnsafeBytes(of:v.bitPattern.littleEndian) { binary.append(contentsOf:$0) } }
            return accessors.count-1
        }
        for (name,frames,turn) in [("Straight",straightFrames,Float(0)),("Turn left",turnFrames,Float.pi/2)] {
            let poses = poses(frames:frames,turn:turn)
            let times = add(poses.indices.map { Float($0)/60 },"SCALAR",1)
            accessors[times]["min"] = [0.0]; accessors[times]["max"] = [Double(Float(frames-1)/60)]
            var samplers = [[String:Any]](), channels = [[String:Any]]()
            func curve(_ joint: Int,_ path: String,_ output: Int) {
                samplers.append(["input":times,"output":output,"interpolation":"LINEAR"])
                channels.append(["sampler":samplers.count-1,"target":["node":joint,"path":path]])
            }
            curve(0,"translation",add(poses.flatMap { [$0.t[0].x,$0.t[0].y,$0.t[0].z] },"VEC3",3))
            for j in names.indices {
                curve(j,"rotation",add(poses.flatMap { let q = $0.q[j].vector; return [q.x,q.y,q.z,q.w] },"VEC4",4))
            }
            animations.append(["name":name,"samplers":samplers,"channels":channels])
        }
        let nodes: [[String:Any]] = names.indices.map { j in
            var node: [String:Any] = ["name":names[j],"translation":[offsets[j].x,offsets[j].y,offsets[j].z].map(Double.init)]
            let children = parents.indices.filter { parents[$0] == j }
            if !children.isEmpty { node["children"] = children }
            return node
        }
        let json: [String:Any] = ["asset":["version":"2.0"],"nodes":nodes,"skins":[["joints":Array(names.indices)]],"scenes":[["nodes":[0]]],"scene":0,
            "buffers":[["byteLength":binary.count]],"bufferViews":views,"accessors":accessors,"animations":animations]
        var text = try! JSONSerialization.data(withJSONObject:json,options:.sortedKeys)
        while text.count % 4 != 0 { text.append(0x20) }
        var result = Data("glTF".utf8)
        func word(_ value: Int) { withUnsafeBytes(of:UInt32(value).littleEndian) { result.append(contentsOf:$0) } }
        word(2); word(28+text.count+binary.count); word(text.count); word(0x4E4F534A); result.append(text)
        word(binary.count); word(0x004E4942); result.append(binary)
        return result
    }

    static func origin(_ motion: String,_ data: Data) -> Data {
        Data(#"{"format":"neural-biped.origin","motion":"\#(motion)","sha256":"\#(RetargetBinding.hash(data))"}"#.utf8)
    }
}
