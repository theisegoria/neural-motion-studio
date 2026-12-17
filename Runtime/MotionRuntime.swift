import Foundation
import CMotion

/// A Swift interface to the allocation-free C pose sampler. Add Runtime to the
/// Swift import search paths, then include this source alongside your game.
public struct MotionRuntime: Sendable {
    public enum Error: Swift.Error { case invalidModel, invalidRequest }
    public let jointCount: Int
    public let learned: Bool
    private let bytes: Data

    /// An optional profile built from the same prepared take as the model.
    /// Sample the raw host query before handing it to pose(query:) or the controller.
    public struct StanceGuide: Sendable {
        fileprivate let guide: nmotion_stance_guide

        public func guiding(_ query: [Float], contacts: UInt32, age: UInt32, ticks: UInt32) throws -> [Float] {
            guard query.count == 27 else { throw Error.invalidRequest }
            var result = query
            let status = withUnsafePointer(to:guide) { nmotion_stance_query($0,&result,contacts,age,ticks) }
            guard status != 0 else { throw Error.invalidRequest }
            return result
        }
    }

    public func stanceGuide(data: Data) throws -> StanceGuide {
        var profile = nmotion_stance_guide()
        try bytes.withUnsafeBytes { raw in
            var model = nmotion()
            guard nmotion_open(&model,raw.baseAddress,raw.count) == 1,
                  data.withUnsafeBytes({ nmotion_stance_open(&profile,&model,$0.baseAddress,$0.count) }) == 1 else {
                throw Error.invalidModel
            }
        }
        return StanceGuide(guide:profile)
    }

    /// Immutable, random-access timing for the model's ordinary 60 Hz frames.
    /// No cursor needs resetting when the host jumps or plays backwards.
    public struct FootClock: Sendable {
        fileprivate let clock: nmotion_clock
        fileprivate let bytes: Data
        fileprivate let guide: StanceGuide?
        public var frames: Int { Int(clock.frames) }

        public struct Foot: Sendable, Equatable {
            public let age, ticks, ticksUntil: Int
            public var planted: Bool { ticks > 0 && ticksUntil == 0 }
            fileprivate init(_ time: nmotion_foot_time) {
                age = Int(time.age)
                ticks = Int(time.ticks)
                ticksUntil = Int(time.until)
            }
        }

        public struct Sample: Sendable, Equatable {
            public let mask: UInt32
            public let left, right: Foot
        }

        private func sample(_ frame: Int) throws -> nmotion_support_time {
            guard (0..<frames).contains(frame) else { throw Error.invalidRequest }
            var time = nmotion_support_time()
            let ok = withUnsafePointer(to:clock) { index in
                bytes.withUnsafeBytes { nmotion_clock_at(index,$0.baseAddress,$0.count,UInt32(frame),&time) }
            }
            guard ok == 1 else { throw Error.invalidModel }
            return time
        }
        public func at(_ frame: Int) throws -> Sample {
            let time = try sample(frame)
            return Sample(mask:time.mask,left:Foot(time.left),right:Foot(time.right))
        }

        /// Requires the matching guide at load time. Preserves the final 12
        /// steering inputs and leaves flight and double support unchanged.
        public func guiding(_ query: [Float], at frame: Int) throws -> [Float] {
            guard let guide, query.count == 27 else { throw Error.invalidRequest }
            var time = try sample(frame), result = query
            let code = withUnsafePointer(to:guide.guide) { nmotion_clock_guide($0,&result,&time) }
            guard code != 0 else { throw Error.invalidRequest }
            return result
        }
    }

    public func footClock(data: Data, guide: Data? = nil) throws -> FootClock {
        var index = nmotion_clock()
        try bytes.withUnsafeBytes { raw in
            var model = nmotion()
            guard nmotion_open(&model,raw.baseAddress,raw.count) == 1,
                  data.withUnsafeBytes({ nmotion_clock_open(&index,&model,$0.baseAddress,$0.count) }) == 1 else {
                throw Error.invalidModel
            }
        }
        var profile: StanceGuide?
        if let guide {
            profile = try stanceGuide(data:guide)
            guard guide.withUnsafeBytes({ nmotion_clock_matches(&index,$0.baseAddress,$0.count) }) == 1 else {
                throw Error.invalidModel
            }
        }
        return FootClock(clock:index,bytes:data,guide:profile)
    }

    public init(data: Data) throws {
        var model = nmotion()
        guard data.withUnsafeBytes({ nmotion_open(&model,$0.baseAddress,$0.count) }) != 0 else { throw Error.invalidModel }
        bytes = data
        jointCount = Int(model.joints)
        learned = model.learned != 0
    }

    /// Input features use metres, seconds, and XZ trajectory directions.
    /// The output stores joint-local XYZ and unit quaternion XYZW in parent-first order.
    public func pose(query: [Float], trajectoryWeight: Float = 1, steps: Int = 0) throws -> [Float] {
        guard query.count == 27, query.allSatisfy({$0.isFinite}), (0...120).contains(steps),
              learned || steps == 0 else { throw Error.invalidRequest }
        return try bytes.withUnsafeBytes { raw -> [Float] in
            var m = nmotion()
            guard nmotion_open(&m,raw.baseAddress,raw.count) != 0 else { throw Error.invalidModel }
            var x = [Float](repeating:0,count:27)
            var out = [Float](repeating:0,count:jointCount*7)
            nmotion_normalize(&m,query,&x)
            if learned {
                guard nmotion_predict(&m,x,UInt32(steps),&out) == 1 else { throw Error.invalidRequest }
            } else {
                guard nmotion_nearest(&m,x,trajectoryWeight,&out,nil) >= 0 else { throw Error.invalidRequest }
            }
            return out
        }
    }
}
