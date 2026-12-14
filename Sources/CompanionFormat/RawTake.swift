import Foundation
import simd

/// `raw.bin`: every frame as captured, before resampling, facing or filtering.
///
/// Little-endian. Header: ASCII `MCAP`, `u32` version 1, `u32` frame count, `u32` joint count,
/// `u8` source (0 ARKit, 1 Vision). Each record: `f64` timestamp in seconds, `u32` flags,
/// the root 4×4 as sixteen `float32` in column-major order, then per joint a local 4×4 in
/// the same layout and a `u8` tracked flag.
public struct RawTake: Equatable, Sendable {
    public enum Source: UInt8, Sendable {
        case arkit = 0
        case vision = 1
        public var name: String { self == .arkit ? "arkit" : "vision" }
    }

    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        /// A body was tracked in this frame. Without it the joint data repeats the last pose.
        public static let bodyTracked = Flags(rawValue: 1)
        /// The camera's world tracking state was normal.
        public static let cameraTracking = Flags(rawValue: 2)
        /// The clap marker button was pressed during this frame.
        public static let marker = Flags(rawValue: 4)
        /// Vision measured the body height with depth instead of using its reference height.
        public static let measuredHeight = Flags(rawValue: 8)
    }

    public struct Frame: Equatable, Sendable {
        public var timestamp: Double
        public var flags: Flags
        /// ARKit: `ARBodyAnchor.transform`. Vision: the root joint in world space.
        public var root: simd_float4x4
        /// One transform per joint, relative to its parent.
        public var local: [simd_float4x4]
        public var tracked: [Bool]

        public init(timestamp: Double, flags: Flags, root: simd_float4x4, local: [simd_float4x4], tracked: [Bool]) {
            self.timestamp = timestamp
            self.flags = flags
            self.root = root
            self.local = local
            self.tracked = tracked
        }
    }

    public static let headerBytes = 17
    public var source: Source
    public var jointCount: Int
    public var frames: [Frame]

    public init(source: Source, jointCount: Int, frames: [Frame] = []) {
        self.source = source
        self.jointCount = jointCount
        self.frames = frames
    }

    public static func recordBytes(jointCount: Int) -> Int { 8 + 4 + 64 + jointCount * 65 }

    public func encoded() throws -> Data {
        guard (3...256).contains(jointCount), frames.count <= 1_000_000,
              frames.allSatisfy({ $0.local.count == jointCount && $0.tracked.count == jointCount }) else {
            throw CaptureError("Every raw frame needs one transform and one flag per joint.")
        }
        var data = Data(capacity: Self.headerBytes + frames.count * Self.recordBytes(jointCount: jointCount))
        data.append(contentsOf: Array("MCAP".utf8))
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func put(_ matrix: simd_float4x4) { for value in matrix.flat { put(value.bitPattern) } }
        put(UInt32(1)); put(UInt32(frames.count)); put(UInt32(jointCount))
        data.append(source.rawValue)
        for frame in frames {
            put(frame.timestamp.bitPattern); put(frame.flags.rawValue); put(frame.root)
            for j in 0..<jointCount {
                put(frame.local[j])
                data.append(frame.tracked[j] ? 1 : 0)
            }
        }
        return data
    }

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.headerBytes, bytes.starts(with: Array("MCAP".utf8)) else {
            throw CaptureError("raw.bin does not start with MCAP.")
        }
        var cursor = 4
        func take<T: FixedWidthInteger>(_ type: T.Type) -> T {
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes[cursor..<cursor + MemoryLayout<T>.size]) }
            cursor += MemoryLayout<T>.size
            return T(littleEndian: value)
        }
        let version = take(UInt32.self), count = Int(take(UInt32.self)), joints = Int(take(UInt32.self))
        guard version == 1 else { throw CaptureError("raw.bin has version \(version). This reader knows version 1.") }
        guard let source = Source(rawValue: bytes[cursor]), (3...256).contains(joints), count <= 1_000_000,
              bytes.count == Self.headerBytes + count * Self.recordBytes(jointCount: joints) else {
            throw CaptureError("raw.bin has an invalid header or length.")
        }
        cursor += 1
        func matrix() -> simd_float4x4 {
            simd_float4x4(flat: (0..<16).map { _ in Float(bitPattern: take(UInt32.self)) })
        }
        var frames = [Frame]()
        frames.reserveCapacity(count)
        for _ in 0..<count {
            let time = Double(bitPattern: take(UInt64.self)), flags = Flags(rawValue: take(UInt32.self))
            let root = matrix()
            var local = [simd_float4x4](), tracked = [Bool]()
            local.reserveCapacity(joints)
            for _ in 0..<joints {
                local.append(matrix())
                tracked.append(bytes[cursor] != 0)
                cursor += 1
            }
            guard time.isFinite else { throw CaptureError("raw.bin has a frame without a finite timestamp.") }
            frames.append(Frame(timestamp: time, flags: flags, root: root, local: local, tracked: tracked))
        }
        self.init(source: source, jointCount: joints, frames: frames)
    }

    /// Reads only the per-frame timestamps and flags, for reports on long takes.
    public static func index(_ data: Data) throws -> (source: Source, jointCount: Int, timestamps: [Double], flags: [Flags]) {
        guard data.count >= headerBytes, data.starts(with: Array("MCAP".utf8)) else {
            throw CaptureError("raw.bin does not start with MCAP.")
        }
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func u32(_ offset: Int) -> UInt32 {
                UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            let count = Int(u32(8)), joints = Int(u32(12))
            guard u32(4) == 1, let source = Source(rawValue: bytes[16]), (3...256).contains(joints),
                  count <= 1_000_000, bytes.count == headerBytes + count * recordBytes(jointCount: joints) else {
                throw CaptureError("raw.bin has an invalid header or length.")
            }
            var times = [Double](), flags = [Flags]()
            times.reserveCapacity(count)
            flags.reserveCapacity(count)
            for f in 0..<count {
                let at = headerBytes + f * recordBytes(jointCount: joints)
                let bits = bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self)
                let time = Double(bitPattern: UInt64(littleEndian: bits))
                guard time.isFinite, times.last.map({ time > $0 }) ?? true else {
                    throw CaptureError("raw.bin frame times must be finite and strictly increasing.")
                }
                times.append(time)
                flags.append(Flags(rawValue: u32(at + 8)))
            }
            return (source, joints, times, flags)
        }
    }

    /// Keep only the selected time samples and one accumulator per bone, even when a
    /// short edit refers to a longer recording. Offsets here use the MCAP v1 layout.
    public struct Measurements: Sendable {
        public let timestamps: [Double]
        public let tracked: [Bool]
        public let variance: [String: Double]
    }

    public static func measure(_ data: Data, skeleton: MotionSkeleton, studio: MotionStudio,
                               includeVariance: Bool = true) throws -> Measurements {
        try skeleton.validate()
        let raw = try index(data)
        guard raw.source.name == studio.source, raw.jointCount == skeleton.names.count,
              raw.source != .vision || (skeleton.names == VisionBody.names && skeleton.parents == VisionBody.parents) else {
            throw CaptureError("The raw frame source or skeleton does not match this capture.")
        }
        let trim = studio.rawRange ?? [0, raw.timestamps.count - 1]
        guard trim.count == 2, trim[0] >= 0, trim[0] < trim[1], trim[1] < raw.timestamps.count else {
            throw CaptureError("The capture trim is outside raw.bin.")
        }
        let frames = trim[0]...trim[1]
        let times = Array(raw.timestamps[frames])
        let span = raw.timestamps[trim[1]] - raw.timestamps[trim[0]]
        guard span.isFinite, span <= 1200, (1...240).contains(studio.frameRate),
              Int((span * studio.frameRate + 1e-3).rounded(.down)) + 1 == studio.frameCount else {
            throw CaptureError("The raw recording duration does not match the capture frame count.")
        }
        let tracked = raw.flags[frames].map { $0.contains(.bodyTracked) }
        guard includeVariance else { return Measurements(timestamps: times, tracked: tracked, variance: [:]) }
        var counts = [Int](repeating: 0, count: raw.jointCount)
        var means = [Double](repeating: 0, count: raw.jointCount), m2 = means
        let stride = recordBytes(jointCount: raw.jointCount)
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func component(_ at: Int) -> Double {
                let bits = bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)
                return Double(Float(bitPattern: UInt32(littleEndian: bits)))
            }
            for frame in frames where raw.flags[frame].contains(.bodyTracked) {
                // Timestamp, flags and body matrix, then one matrix and tracking flag per joint.
                let joints = headerBytes + frame * stride + 8 + 4 + 64
                for j in skeleton.names.indices where skeleton.parents[j] >= 0 {
                    let start = joints + j * 65
                    guard bytes[start + 64] != 0 else { continue }
                    let x = component(start + 48), y = component(start + 52), z = component(start + 56)
                    let length = (x*x + y*y + z*z).squareRoot()
                    guard length.isFinite else { throw CaptureError("A tracked bone has no finite length.") }
                    counts[j] += 1
                    let delta = length - means[j]
                    means[j] += delta / Double(counts[j])
                    m2[j] += delta * (length - means[j])
                }
            }
        }
        var variance = [String: Double]()
        for j in skeleton.names.indices where counts[j] > 1 {
            variance[skeleton.names[j]] = max(0, m2[j] / Double(counts[j]))
        }
        return Measurements(timestamps: times, tracked: tracked, variance: variance)
    }
}
