import CMotion
import Foundation
import simd

// Independent quaternion differences. The test never evaluates the header's
// Jacobian or its derivative helpers to construct a reference.
private typealias V = SIMD3<Float>
private typealias Q = simd_quatf
private typealias State = MotionHandoff
private func vector(_ q: Q) -> V {
    let sign: Float = q.real < 0 ? -1:1
    let v = q.imag*sign, n = simd_length(v)
    return n < 1e-7 ? 2*v : v*(2*atan2(n,abs(q.real))/n)
}
private func difference(_ a: State.Joint,_ b: State.Joint) -> V {
    vector(Q(vector:a.rotationXYZW)*Q(vector:b.rotationXYZW).inverse)
}
private func rejected(_ block: () throws -> Void) {
    do { try block(); fatalError("Accepted invalid handoff") } catch {}
}

@main struct HandoffChecks {
    static func main() throws {
        for file in CommandLine.arguments.dropFirst() {
            let bytes = try Data(contentsOf:URL(fileURLWithPath:file))
            let swift = try State(data:bytes)
            let round = try State(native:swift.native())
            let encoded = try round.encoded()
            precondition(encoded == bytes && swift == round && swift.hasVelocity)
            precondition(swift.rigID == 0xabcde43210000001 && swift.tick == 19 && swift.leftContact && !swift.rightContact)
            precondition(abs(swift.joints[0].linearVelocity.x-0.24)<0.0001)
            precondition(abs(swift.joints[0].linearVelocity.z-1.08)<0.0001)
            for i in [0,4,8,12] {
                var broken = bytes
                broken[i] = 255
                rejected { _ = try State(data:broken) }
            }
            rejected { _ = try State(data:bytes.dropLast()) }
            rejected { _ = try State(data:bytes+Data([0])) }
            var bad = swift
            bad.joints[2].angularVelocity.x = .nan
            rejected { _ = try bad.encoded() }
            bad = swift
            bad.joints[1].rotationXYZW = .zero
            rejected { _ = try bad.encoded() }
            bad = swift
            bad.tick += 1
            rejected { _ = try MotionInertialTransition(from:swift,to:bad,frames:18) }
            let restarted = try MotionInertialTransition(lastDisplayed:swift,next:bad,frames:18)
            let first = try restarted.sample(target:bad)
            for (a,b) in zip(first.joints,swift.joints) {
                precondition(simd_distance(a.position,b.position+b.linearVelocity/60)<1e-5)
                precondition(simd_distance(difference(a,b)*60,b.angularVelocity)<1e-4)
            }
            print("C → Swift → C → Swift identical ·",swift.joints.count,"joints ·",bytes.count,"bytes")
        }

        var seed: UInt64 = 70585
        func scalar() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Float(seed >> 40)/8388608-1
        }
        func v() -> V { V(scalar(),scalar(),scalar()) }
        func joint() -> State.Joint {
            .init(position:v(),rotationXYZW:Q(angle:scalar()*Float.pi,axis:simd_normalize(v())).vector,
                  linearVelocity:v(),angularVelocity:3*v())
        }
        var entry = SIMD4<Float>.zero
        var derivative = SIMD2<Float>.zero
        var repeatError: Float = 0
        for trial in 0..<200 {
            var s = State(rigID:7,tick:1000,leftContact:true,rightContact:false,hasVelocity:true,joints:[joint(),joint(),joint()])
            let target = State(rigID:7,tick:1000,leftContact:false,rightContact:true,hasVelocity:true,joints:[joint(),joint(),joint()])
            if trial == 0 { s.joints[1].rotationXYZW = -target.joints[1].rotationXYZW }
            if trial == 1 {
                let q = Q(angle:.pi-0.00001,axis:simd_normalize(V(1,2,3)))
                s.joints[2].rotationXYZW = (q*Q(vector:target.joints[2].rotationXYZW)).vector
            }
            let plan = try MotionInertialTransition(from:s,to:target,frames:18)
            func moving(_ age: Float) -> State {
                var next = target
                next.tick += UInt64(age)
                for (j,b) in target.joints.enumerated() {
                    let speed = simd_length(b.angularVelocity)
                    next.joints[j].position += b.linearVelocity*(age/60)
                    let q = Q(angle:speed*(age/60),axis:b.angularVelocity/speed)
                    next.joints[j].rotationXYZW = (q*Q(vector:b.rotationXYZW)).vector
                }
                return next
            }
            func sample(_ age: Float) throws -> State {
                try plan.sample(target:moving(age),phase:age.rounded(.towardZero) == age ? 0:age-age.rounded(.down))
            }
            let begin = try sample(0), end = try sample(18)
            precondition(end == moving(18))
            for (a,b) in zip(begin.joints,s.joints) {
                let errors = SIMD4(simd_distance(a.position,b.position),simd_length(difference(a,b)),
                                   simd_distance(a.linearVelocity,b.linearVelocity),simd_distance(a.angularVelocity,b.angularVelocity))
                entry = simd_max(entry,errors)
            }
            // Second-order one-sided endpoint differences and a centred interior check.
            let h: Float = 0.10
            for tick: Float in [0,9,18] {
                let p = try sample(tick), sign: Float = tick == 18 ? -1:1
                let a = try sample(tick+sign*h), b = try sample(tick+(tick == 9 ? -h:sign*2*h))
                for i in p.joints.indices {
                    let j=p.joints[i], k=a.joints[i], l=b.joints[i]
                    let x=k.position-j.position, y=l.position-j.position
                    let r=difference(k,j), q=difference(l,j)
                    let velocity = (tick==9 ? x-y:4*x-y)*(sign*30/h)
                    let omega = (tick==9 ? r-q:4*r-q)*(sign*30/h)
                    derivative = simd_max(derivative,SIMD2(simd_distance(velocity,j.linearVelocity),
                                                           simd_distance(omega,j.angularVelocity)))
                }
            }
            let mid = try sample(9)
            let restart = try MotionInertialTransition(from:mid,to:moving(9),frames:12)
            let observed = try restart.sample(target:moving(9))
            for (a,b) in zip(observed.joints,mid.joints) {
                repeatError = max(repeatError,simd_length(difference(a,b)),
                                  simd_distance(a.angularVelocity,b.angularVelocity))
            }
        }
        print("200 synthetic pairs · maximum entry errors [m, rad, m/s, rad/s]",entry)
        print("Independent finite differences [m/s, rad/s]",derivative,"restart angular maximum",repeatError)
        precondition(entry.max()<1e-4 && derivative.max()<0.01 && repeatError<1e-4)
    }
}
