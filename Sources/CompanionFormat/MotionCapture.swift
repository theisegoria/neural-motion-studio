import Foundation
import simd

/// Turns raw frames into the files of a `.motioncapture` bundle.
public enum MotionCapture {
    public static let takeName = "take.bvh"
    public static let rigName = "arkit-rig.json"
    public static let visionRigName = "vision-rig.json"
    public static let rawName = "raw.bin"
    public static let videoName = "reference.mov"
    public static let skeletonName = "skeleton.json"

    public struct Options: Equatable, Sendable {
        /// Frames per second of the BVH.
        public var frameRate: Double
        public var filter: FilterSettings
        public var performer: String
        public var action: String?
        public var notes: String?
        /// Remove joints the source never tracked instead of keeping them at rest.
        public var dropUntracked: Bool
        /// The raw frames to write. Nil writes all of them.
        public var range: ClosedRange<Int>?
        public var estimatedScale: Double?
        public var part: Int?

        public init(frameRate: Double = 60, filter: FilterSettings = FilterSettings(), performer: String = "",
                    action: String? = nil, notes: String? = nil, dropUntracked: Bool = false,
                    range: ClosedRange<Int>? = nil, estimatedScale: Double? = nil, part: Int? = nil) {
            self.frameRate = frameRate
            self.filter = filter
            self.performer = performer
            self.action = action
            self.notes = notes
            self.dropUntracked = dropUntracked
            self.range = range
            self.estimatedScale = estimatedScale
            self.part = part
        }
    }

    public struct Output: Sendable {
        public var take: MotionTake
        public var bvh: Data
        public var rig: Data
        public var rigName: String
        public var studio: MotionStudio
        public var clock: CaptureManifest.Clock
        /// Names, parents and neutral pose of the joints in `raw.bin`, in its order.
        public var skeleton: MotionSkeleton
    }

    /// The processed take before any facing change, filter or joint removal.
    public static func take(_ raw: RawTake, skeleton: MotionSkeleton?, frameRate: Double,
                            range: ClosedRange<Int>? = nil) throws -> MotionTake {
        switch raw.source {
        case .arkit:
            guard let skeleton else { throw CaptureError("An ARKit take needs the skeleton definition.") }
            return try MotionTake(arkit: raw, skeleton: skeleton, frameRate: frameRate, range: range)
        case .vision:
            return try MotionTake(vision: raw, frameRate: frameRate, range: range)
        }
    }

    /// Prepare exactly the poses used by export, without encoding a BVH or rig for every preview.
    public static func preview(_ raw: RawTake, skeleton: MotionSkeleton?, options: Options) throws -> MotionTake {
        var take = try take(raw, skeleton: skeleton, frameRate: options.frameRate, range: options.range)
        let vision = raw.source == .vision
        try take.faceForward(leftHip: vision ? VisionBody.leftHip : ARKitBody.leftHip,
                             rightHip: vision ? VisionBody.rightHip : ARKitBody.rightHip)
        if options.dropUntracked { take = take.droppingUntracked() }
        if options.filter.enabled { take = take.filtered(options.filter) }
        take.estimatedScale = options.estimatedScale
        return take
    }

    /// Builds the BVH, the rig file and the studio block. `skeleton` is needed for ARKit takes.
    public static func build(_ raw: RawTake, skeleton: MotionSkeleton?, options: Options) throws -> Output {
        let take = try preview(raw, skeleton: skeleton, options: options)
        let vision = raw.source == .vision
        let studio = MotionStudio(
            source: raw.source.name, frameRate: take.frameRate, frameCount: take.frameCount,
            jointCount: take.names.count, estimatedScale: options.estimatedScale, filter: options.filter,
            performer: options.performer, action: options.action, twist: vision ? "unknown" : nil,
            untrackedJoints: options.dropUntracked ? "dropped" : "neutral",
            untrackedFrames: take.bodyTracked.filter { !$0 }.count,
            markers: take.markers.isEmpty ? nil : take.markers,
            rawRange: [take.rawRange.lowerBound, take.rawRange.upperBound], part: options.part)
        // The Vision rig has no definition of its own: its bones take the lengths of this take.
        let lengths = take.offsets.map { simd_length($0) }
        let described = vision ? VisionBody.skeleton(lengths: lengths) : skeleton ?? VisionBody.skeleton(lengths: lengths)
        return Output(take: take, bvh: try take.bvh(),
                      rig: try take.rig(chains: vision ? VisionBody.chains : ARKitBody.chains),
                      rigName: vision ? visionRigName : rigName, studio: studio,
                      clock: .init(source: "ARFrame.timestamp", unit: "s"), skeleton: described)
    }

    /// Writes a bundle. `rawData` is stored as `raw.bin` byte for byte, whatever range the BVH covers.
    @discardableResult
    public static func write(raw: RawTake, rawData: Data, skeleton: MotionSkeleton?, options: Options,
                             captureId: UUID, createdAt: Date, app: CaptureManifest.App,
                             device: CaptureManifest.Device, video: URL? = nil, to url: URL,
                             protect: Bool = false) throws -> CaptureBundle {
        let output = try build(raw, skeleton: skeleton, options: options)
        let manifest = CaptureManifest(captureId: captureId, createdAt: createdAt, app: app, device: device,
                                       clock: output.clock, notes: options.notes, studio: output.studio)
        var payloads = [
            CaptureBundle.Payload(path: takeName, role: "motion", source: .data(output.bvh)),
            CaptureBundle.Payload(path: output.rigName, role: "rig", source: .data(output.rig)),
            CaptureBundle.Payload(path: rawName, role: "raw", source: .data(rawData)),
            CaptureBundle.Payload(path: skeletonName, role: "skeleton", source: .data(try output.skeleton.encoded()))
        ]
        if let video { payloads.append(.init(path: videoName, role: "video", source: .file(video))) }
        return try CaptureBundle.write(manifest, payloads: payloads, to: url, protect: protect)
    }

    /// Estimate the ranges for uniformly spaced samples. The recorder uses the actual
    /// timestamps below since the frame rate can fall during a take.
    public static func parts(frameCount: Int, jointCount: Int, frameRate: Double, captureRate: Double) -> [ClosedRange<Int>] {
        guard (2...1_000_000).contains(frameCount), captureRate.isFinite, captureRate > 0 else { return [] }
        return (try? parts(timestamps: (0..<frameCount).map { Double($0) / captureRate },
                           jointCount: jointCount, frameRate: frameRate)) ?? []
    }

    /// Partition by resampled duration. Each raw sample belongs to exactly one part.
    /// Reserve enough samples for two output poses at the tail, including when the
    /// capture rate is faster than the export rate.
    public static func parts(timestamps: [Double], jointCount: Int, frameRate: Double) throws -> [ClosedRange<Int>] {
        guard (2...1_000_000).contains(timestamps.count), (3...256).contains(jointCount),
              (1...240).contains(frameRate), timestamps.allSatisfy(\.isFinite),
              zip(timestamps, timestamps.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw CaptureError("A recording needs a valid rate and at least two increasing frame times.")
        }
        let limit = MotionTake.maximumFrames(jointCount: jointCount, frameRate: frameRate)
        let last = timestamps.count - 1
        func samples(_ start: Int, _ end: Int) -> Double {
            (timestamps[end] - timestamps[start]) * frameRate + 1e-3
        }
        var result = [ClosedRange<Int>](), start = 0
        while start < last {
            var end = start
            while end < last, samples(start, end + 1) < Double(limit) { end += 1 }
            if end < last {
                while end > start, samples(end + 1, last) < 1 { end -= 1 }
            }
            guard end > start, samples(start, end) >= 1 else {
                throw CaptureError("Frame times leave too few poses for a part. Choose a different export rate.")
            }
            result.append(start...end)
            start = end + 1
        }
        guard start == timestamps.count else { throw CaptureError("A recording ended with an incomplete part.") }
        return result
    }
}
