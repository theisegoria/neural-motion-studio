import Foundation
import CMotion

/// NHOF v1 event. Joint zero is in world space. All other joints are parent-local.
/// Velocities are in metres and radians per second, relative to the same frame.
public struct MotionHandoff: Sendable, Equatable {
    public struct Joint: Sendable, Equatable {
        public var position, linearVelocity, angularVelocity: SIMD3<Float>
        public var rotationXYZW: SIMD4<Float>

        public init(position: SIMD3<Float>, rotationXYZW: SIMD4<Float>,
                    linearVelocity: SIMD3<Float>, angularVelocity: SIMD3<Float>) {
            self.position = position
            self.rotationXYZW = rotationXYZW
            self.linearVelocity = linearVelocity
            self.angularVelocity = angularVelocity
        }
    }

    public enum Failure: Error { case invalidHandoff, invalidTransition }
    public let rigID: UInt64
    public var tick: UInt64
    public var leftContact, rightContact, hasVelocity: Bool
    public var joints: [Joint]

    public init(rigID: UInt64,tick: UInt64,leftContact: Bool,rightContact: Bool,hasVelocity: Bool,joints: [Joint]) {
        self.rigID = rigID
        self.tick = tick
        self.leftContact = leftContact
        self.rightContact = rightContact
        self.hasVelocity = hasVelocity
        self.joints = joints
    }

    /// Read through the shared C validator, then decode each field independently.
    public init(data: Data) throws {
        var checked = nmotion_handoff()
        guard data.withUnsafeBytes({ nmotion_handoff_decode(&checked,$0.baseAddress,$0.count) }) == 1 else {
            throw Failure.invalidHandoff
        }
        func word<T: FixedWidthInteger>(_ byte: Int) -> T {
            data.withUnsafeBytes { T(littleEndian:$0.loadUnaligned(fromByteOffset:byte,as:T.self)) }
        }
        let flags: UInt32 = word(12)
        let count: UInt32 = word(8)
        self.init(rigID:word(24),tick:word(16),leftContact:flags&1 != 0,rightContact:flags&2 != 0,
                  hasVelocity:flags&4 != 0,joints:[])
        for i in 0..<Int(count) {
            func f(_ k: Int) -> Float { Float(bitPattern:word(32+52*i+4*k)) }
            func v(_ k: Int) -> SIMD3<Float> { SIMD3(f(k),f(k+1),f(k+2)) }
            joints.append(Joint(position:v(0),rotationXYZW:SIMD4(v(3),f(6)),linearVelocity:v(7),angularVelocity:v(10)))
        }
    }

    public init(native: nmotion_handoff) throws {
        var value = native
        var data = Data(count:Int(NMOTION_HANDOFF_MAX_BYTES))
        let n = data.withUnsafeMutableBytes { nmotion_handoff_encode(&value,$0.baseAddress,$0.count) }
        guard n > 0 else { throw Failure.invalidHandoff }
        data.count = n
        try self.init(data:data)
    }

    public func encoded() throws -> Data {
        guard (3...Int(NMOTION_MAX_JOINTS)).contains(joints.count) else { throw Failure.invalidHandoff }
        var data = Data("NHOF".utf8)
        func put<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of:n.littleEndian) { data.append(contentsOf:$0) }
        }
        func put3(_ v: SIMD3<Float>) { put(v.x.bitPattern); put(v.y.bitPattern); put(v.z.bitPattern) }
        put(UInt32(1)); put(UInt32(joints.count))
        put(UInt32((leftContact ? 1:0) | (rightContact ? 2:0) | (hasVelocity ? 4:0)))
        put(tick); put(rigID)
        for j in joints {
            put3(j.position)
            for k in 0..<4 { put(j.rotationXYZW[k].bitPattern) }
            put3(j.linearVelocity); put3(j.angularVelocity)
        }
        var checked = nmotion_handoff()
        guard data.withUnsafeBytes({ nmotion_handoff_decode(&checked,$0.baseAddress,$0.count) }) == 1 else {
            throw Failure.invalidHandoff
        }
        return data
    }

    public func native() throws -> nmotion_handoff {
        let data = try encoded()
        var state = nmotion_handoff()
        guard data.withUnsafeBytes({ nmotion_handoff_decode(&state,$0.baseAddress,$0.count) }) == 1 else {
            throw Failure.invalidHandoff
        }
        return state
    }
}

/// Use an evolving target on the host's 60 Hz clock. Create a new transition from
/// the displayed pose to interrupt the previous one. Does not reset the matcher.
public struct MotionInertialTransition {
    private var plan = nmotion_inertial()

    public init(from source: MotionHandoff,to target: MotionHandoff,frames: UInt32) throws {
        var a = try source.native(), b = try target.native()
        guard nmotion_inertial_begin(&plan,&a,&b,frames) == 1 else { throw MotionHandoff.Failure.invalidTransition }
    }

    /// Discrete version. Supply the actual target one tick after the last displayed host pose.
    public init(lastDisplayed source: MotionHandoff,next target: MotionHandoff,frames: UInt32) throws {
        var a = try source.native(), b = try target.native()
        guard nmotion_inertial_begin_next(&plan,&a,&b,frames) == 1 else { throw MotionHandoff.Failure.invalidTransition }
    }

    public func sample(target: MotionHandoff,phase: Float = 0) throws -> MotionHandoff {
        var input = try target.native(), output = nmotion_handoff()
        let ok = withUnsafePointer(to:plan) { nmotion_inertial_sample($0,&input,phase,&output) }
        guard ok == 1 else { throw MotionHandoff.Failure.invalidTransition }
        return try MotionHandoff(native:output)
    }
}
