import Foundation
import CMotion
import simd

private typealias H = MotionHandoff
private typealias V = SIMD3<Float>
private typealias Q = simd_quatf

private func rotation(_ q: Q) -> V {
    let x = q.real < 0 ? -q.imag:q.imag
    let n = simd_length(x)
    return n < 1e-7 ? 2*x:x*(2*atan2(n,abs(q.real))/n)
}

private func errors(_ a: H,_ b: H) -> SIMD4<Float> {
    var result = SIMD4<Float>.zero
    for (x,y) in zip(a.joints,b.joints) {
        let delta = Q(vector:x.rotationXYZW)*Q(vector:y.rotationXYZW).inverse
        let v = SIMD4(simd_distance(x.position,y.position),simd_length(rotation(delta)),
                      simd_distance(x.linearVelocity,y.linearVelocity),simd_distance(x.angularVelocity,y.angularVelocity))
        result = simd_max(result,v)
    }
    return result
}

private func velocityErrors(_ a: H,_ b: H) -> SIMD2<Float> {
    var result = SIMD2<Float>.zero
    for (x,y) in zip(a.joints,b.joints) {
        let delta = Q(vector:y.rotationXYZW)*Q(vector:x.rotationXYZW).inverse
        result = simd_max(result,SIMD2(simd_distance((y.position-x.position)*60,x.linearVelocity),
                                      simd_distance(rotation(delta)*60,x.angularVelocity)))
    }
    return result
}

/// Independent SIMD FK on the known 19-joint demo, with no C feature helper or
/// stored scale, joint-role or distance table used to construct the reference.
private struct Oracle {
    let parents = [-1,0,1,2,3,0,5,6,7,0,9,10,11,2,13,14,2,16,17]
    var poses = [H]()
    var rows = [[Double]]()
    var means = [Double](), scales = [Double]()

    func features(_ h: H, floor: Float) -> [Double] {
        var positions = h.joints.map(\.position)
        var q = h.joints.map { Q(vector:$0.rotationXYZW).normalized }
        for i in 1..<19 {
            let p = parents[i]
            positions[i] = positions[p]+q[p].act(positions[i])
            q[i] = (q[p]*q[i]).normalized
        }
        let t = q[2].inverse
        var spin = h.joints[0].angularVelocity
        for i in 1...2 { spin += q[i-1].act(h.joints[i].angularVelocity) }
        func components(_ v: V) -> [Double] { [Double(v.x),Double(v.y),Double(v.z)] }
        var f = components(t.act(V(0,1,0))) + [Double(positions[0].y-floor)]
        for id in [15,18,7,11] { f += components(t.act(positions[id]-positions[2])) }
        return f + components(t.act(spin))
    }

    init(_ m: nmotion) {
        let r = m.recovery
        precondition(m.joints == 19 && r.count == 4 && r.frames == 384)
        let stride = 80+28*19
        func scalar(_ row: Int, _ offset: Int) -> Float {
            nmotion_f32(r.records.advanced(by:row*stride+offset))
        }
        for i in 0..<384 {
            var joints = [H.Joint]()
            let a = i%96 == 95 ? i-1:i
            for j in 0..<19 {
                let offset = 80+28*j
                func q(_ f: Int) -> Q { Q(ix:scalar(f,offset+12),iy:scalar(f,offset+16),iz:scalar(f,offset+20),r:scalar(f,offset+24)) }
                func p(_ f: Int) -> V { V(scalar(f,offset),scalar(f,offset+4),scalar(f,offset+8)) }
                joints.append(.init(position:p(i),rotationXYZW:q(i).vector,linearVelocity:(p(a+1)-p(a))*60,
                                    angularVelocity:rotation((q(a+1)*q(a).inverse).normalized)*60))
            }
            let pose = H(rigID:r.rig_id,tick:100,leftContact:false,rightContact:false,hasVelocity:true,joints:joints)
            poses.append(pose)
        }
        let raw = poses.map { features($0,floor:0) }
        for k in 0..<19 {
            let mean = raw.reduce(0) { $0+$1[k] }/384
            let variance = raw.reduce(0.0) { sum,v in let x = v[k]-mean; return sum+x*x }/384
            means.append(mean); scales.append(1/max(sqrt(variance),0.08))
        }
        var discrepancy = 0.0
        for (i,v) in raw.enumerated() {
            let x = normalise(v)
            for k in 0..<19 {
                discrepancy = max(discrepancy,abs(x[k]-Double(scalar(i,4*k))))
            }
            rows.append(x)
        }
        print("Maximum independent tensor discrepancy",discrepancy)
        precondition(discrepancy < 0.001)
    }
    func normalise(_ v: [Double]) -> [Double] { v.indices.map { (v[$0]-means[$0])*scales[$0] } }
    func nearest(_ pose: H, floor: Float) -> Int {
        let x = normalise(features(pose,floor:floor))
        var best = Double.infinity, match = -1
        for (i,row) in rows.enumerated() {
            var d = 0.0
            for k in 0..<19 { let z = x[k]-row[k]; d += z*z }
            if d < best { best = d; match = i }
        }
        return match
    }

    func perturb(_ seed: Int) -> (H,Float) {
        var bits = UInt64(seed+1)
        func noise() -> Float {
            bits = bits &* 6364136223846793005 &+ 1442695040888963407
            return Float(bits>>40)/8388608-1
        }
        func v() -> V { V(noise(),noise(),noise()) }
        let row = 96*(seed%4)+(seed/4)%9
        var p = poses[row]
        for i in p.joints.indices {
            let q = Q(angle:0.055*noise(),axis:simd_normalize(v()))
            p.joints[i].rotationXYZW = (q*Q(vector:p.joints[i].rotationXYZW)).normalized.vector
            p.joints[i].linearVelocity += 0.08*v()
            p.joints[i].angularVelocity += 0.12*v()
        }
        let yaw = Q(angle:Float.pi*noise(),axis:V(0,1,0)), floor = noise()
        p.joints[0].position = yaw.act(p.joints[0].position)+V(2*noise(),floor+0.02*noise(),2*noise())
        p.joints[0].rotationXYZW = (yaw*Q(vector:p.joints[0].rotationXYZW)).normalized.vector
        p.joints[0].linearVelocity = yaw.act(p.joints[0].linearVelocity)
        p.joints[0].angularVelocity = yaw.act(p.joints[0].angularVelocity)
        return (p,floor)
    }
}

private func survey(_ file: String,_ output: String) throws {
    let data = try Data(contentsOf:URL(fileURLWithPath:file))
    let bridge = try MotionRecovery(data:data)
    try data.withUnsafeBytes { buffer in
        var m = nmotion()
        precondition(nmotion_open(&m,buffer.baseAddress,buffer.count) == 1)
        let reference = Oracle(m)
        let query = (0..<27).map { nmotion_f32(m.center.advanced(by:$0*4)) }
        var csv = "seed,source,expected,matched,tagTicks,secondsUntilNormal,entryLinearMps,entryAngularRadps,exitLinearMps,exitAngularRadps\n"
        var start = SIMD4<Float>.zero, entry = SIMD2<Float>.zero, exit = entry, restart = entry
        var agreement = 0, exactKinds = 0
        var durations = [[Int]](repeating:[],count:4)
        for seed in 0..<200 {
            let (p,floor) = reference.perturb(seed)
            let expected = reference.nearest(p,floor:floor)
            var input = try p.native(), s = nmotion_recovery(), duplicate = nmotion_recovery()
            precondition(nmotion_controller_recover(&m,&input,floor,18,&s)==1)
            precondition(nmotion_controller_recover(&m,&input,floor,18,&duplicate)==1)
            start = simd_max(start,errors(p,try H(native:s.visible)))
            if expected == Int(s.match) { agreement += 1 }
            else { print("Mismatch",seed,expected,s.match) }
            if Int(s.range) == seed%4 { exactKinds += 1 }
            let ticks = Int(s.end-s.match)
            durations[seed%4].append(ticks+1)
            var first = SIMD2<Float>.zero, last = first
            for tick in 1...(ticks+30) {
                let phase = tick <= ticks ? 1:2
                let prior = tick == ticks+1 ? try H(native:s.visible):p
                precondition(nmotion_recovery_tick(&m,&s,query,0.9,10,2.5,0)==phase)
                precondition(nmotion_recovery_tick(&m,&duplicate,query,0.9,10,2.5,0)==phase)
                precondition(s.visible.tick == 100+tick && s.visible.flags == duplicate.visible.flags)
                precondition(withUnsafeBytes(of:&s.visible.values) { a in
                    withUnsafeBytes(of:&duplicate.visible.values) { b in
                        memcmp(a.baseAddress!,b.baseAddress!,52*19)==0
                    }
                })
                if tick == 1 { first = velocityErrors(p,try H(native:s.visible)) }
                if tick == ticks+1 { last = velocityErrors(prior,try H(native:s.visible)) }
                if tick == 7 {
                    let mid = try H(native:s.visible)
                    var restarted = s
                    precondition(nmotion_controller_recover(&m,&s.visible,floor,18,&restarted)==1)
                    let now = try H(native:restarted.visible)
                    precondition(now == mid && restarted.normal_ticks == 0)
                    precondition(nmotion_recovery_tick(&m,&restarted,query,0.9,10,2.5,0)==1)
                    restart = simd_max(restart,velocityErrors(mid,try H(native:restarted.visible)))
                }
                if tick == ticks+18 {
                    var ordinary = nmotion_handoff()
                    precondition(withUnsafeBytes(of:&s.world) { world in
                        nmotion_controller_handoff_out(&m,&s.actor,world.bindMemory(to:Float.self).baseAddress,
                                                       s.visible.rig_id,s.visible.tick,0,nil,&ordinary)==1
                    })
                    let b = errors(try H(native:s.visible),try H(native:ordinary))
                    precondition(b.x < 1e-6 && b.y < 1e-6)
                }
            }
            precondition(s.normal_ticks == 30 && s.actor.initialized != 0)
            if seed < 4 {
                try bridge.recover(from:p,floorY:floor)
                precondition(bridge.matchedRow == Int(s.match) && !bridge.normalControl)
                for _ in 0..<(ticks+30) { try bridge.step(query:query) }
                let final = try bridge.visible
                let c = try H(native:s.visible)
                precondition(bridge.normalControl && final == c)
            }
            entry = simd_max(first,entry); exit = simd_max(last,exit)
            csv += "\(seed),\(seed%4),\(expected),\(s.match),\(ticks),\(Double(ticks+1)/60),\(first.x),\(first.y),\(last.x),\(last.y)\n"
        }
        try csv.write(toFile:output,atomically:true,encoding:.utf8)
        print(m.learned == 1 ? "Learned":"Database","nearest",agreement,"/ 200, same source kind",exactKinds,"/ 200")
        print("Entry [m, rad, m/s, rad/s]",start,"first step",entry,"resume",exit,"restart",restart)
        for (label,a) in zip(["prone","supine","left","right"],durations) {
            let b = a.sorted()
            print(label,"time to first normal tick (min/median/max seconds)",Double(b[0])/60,Double(b[24]+b[25])/120,Double(b[49])/60)
        }
        precondition(agreement == 200 && start.max() < 1e-5 && entry.max() < 1e-4 && exit.max() < 1e-4 && restart.max() < 1e-4)
    }
}

@main struct RecoverySurvey {
    static func main() throws {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--compare" {
            let a = try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
            let b = try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[3]))
            let bytes = 32+52*19
            precondition(a.count == 127*bytes && a.count == b.count && a.prefix(bytes) == b.prefix(bytes))
            var peak = SIMD4<Float>.zero
            for i in stride(from:0,to:a.count,by:bytes) {
                let left = try H(data:a[i..<(i+bytes)]), right = try H(data:b[i..<(i+bytes)])
                precondition(left.tick == right.tick && left.rigID == right.rigID && left.leftContact == right.leftContact &&
                             left.rightContact == right.rightContact && left.hasVelocity == right.hasVelocity)
                let encoded = try left.encoded()
                precondition(encoded == a[i..<(i+bytes)])
                peak = simd_max(peak,errors(left,right))
            }
            print("C host vs Swift CLI [m, rad, m/s, rad/s]",peak)
            precondition(peak.x < 1e-5 && peak.y < 1e-5 && peak.z < 1e-3 && peak.w < 1e-3)
            return
        }
        guard CommandLine.arguments.count == 3 else { exit(2) }
        try survey(CommandLine.arguments[1],CommandLine.arguments[2])
    }
}
