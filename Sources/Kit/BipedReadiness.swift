import Foundation
import simd

/// A reference that cannot supply a training stride may still replay correctly.
public struct BipedReadiness: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case ready, noContacts, missingLeftPair, missingRightSupport, outsideDuration, limitedMotion, rapidMotion

        public var detail: String {
            switch self {
            case .ready: "This cycle passes the stride checks. Confirm the target body in Neural Biped Studio."
            case .noContacts: "No foot contacts were found in this selection."
            case .missingLeftPair: "Choose a take with two left landings. A step already in progress at a cut does not count."
            case .missingRightSupport: "The right foot must land between the two left landings. If planted, it must lift and land again."
            case .outsideDuration: "Choose two consecutive left landings 18 to 150 frames apart in one take."
            case .limitedMotion: "Check the leg mapping. The hips must reach different angles and the legs must move within the joint limits."
            case .rapidMotion: "A hip or knee turns too quickly in this cycle. Check the rig and the motion for sudden jumps."
            }
        }
    }

    public struct Cycle: Codable, Sendable, Equatable {
        public let clip, first, next: Int
        public let sourceFirst, sourceNext: Int?
        public let peakHipDifferenceRadians, peakJointRadiansPerSecond: Double
    }

    public let frames, clips, leftContactFrames, rightContactFrames, leftLandings: Int
    public let cycle: Cycle?
    public let status: Status
    public let detail: String
    public let guidance: String?
    public var summary: String {
        if status == .ready, let cycle {
            return "Stride available in clip \(cycle.clip) between left landings at frames \(cycle.first) and \(cycle.next)."
        }
        return "Replay only. " + detail + (guidance.map { " " + $0 } ?? "")
    }

    static let contactAdvice = "Compare Prefer steady feet on and off. In Clips, use Set start, Plant and Add range to mark actual contacts."

    static func command(_ arguments: [String], source: URL) throws -> String {
        guard arguments.count == 2 || (arguments.count == 3 && arguments.last == "--require-stride") else {
            throw StudioError(Engine.help)
        }
        let result: Self
        if source.pathExtension.lowercased() == "nbref" {
            let data = try Data(contentsOf:source, options:.mappedIfSafe)
            try BipedReference.checkSize(data.count)
            result = try JSONDecoder().decode(BipedReference.self,from:data).readiness()
        } else {
            let project = try Project.read(Data(contentsOf:source))
            result = try Engine.bipedReadiness(project,source:source)
        }
        if arguments.count == 3, result.status != .ready { throw StudioError(result.summary) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return String(decoding:try encoder.encode(result),as:UTF8.self)
    }
}

extension Engine {
    static func bipedReadiness(_ project: Project, source: URL? = nil) throws -> BipedReadiness {
        try bipedPreview(project,source:source).report
    }

    /// The Clips playhead uses the full source timeline. Centre the cursor on the first
    /// chosen landing, or on the first retained source row if there is no candidate.
    public static func bipedPreview(_ project: Project, source: URL? = nil) throws -> (report: BipedReadiness, time: Double) {
        let (db,_) = try cache.read(project,train:false,derived:source.flatMap(DerivedStore.sidecar))
        let report = try db.bipedReference(project).readiness(sourceRows:db.clip.sourceRows)
        let first = report.cycle?.first ?? 0
        let row = db.clip.sourceRows?[first] ?? first
        let total = db.clip.spans.last?.end ?? report.frames
        return (report,(Double(row) + 0.5) / Double(total))
    }
}

extension BipedReference {
    static func checkSize(_ bytes: Int) throws {
        guard bytes <= 256 * 1024 * 1024 else { throw StudioError("Split the motion reference into smaller takes.") }
    }

    // Keep these bounds aligned with Biped's neural-motion.reference/1 reader. A malformed
    // reference must fail before any contact range or mapped joint is indexed.
    private func validateReplay() throws {
        guard schema == "neural-motion.reference/1", fps == 60, units == "m", up == "+Y", forward == "+Z",
              (7...256).contains(names.count), names.count == Set(names).count,
              names.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }), parents.count == names.count,
              parents[0] == -1, parents.indices.dropFirst().allSatisfy({ (0..<$0).contains(parents[$0]) }),
              (2...72_000).contains(poses.count), names.count * poses.count < 2_000_000,
              contacts.count == poses.count, contacts.allSatisfy({ (0...3).contains($0) }),
              clipEndExclusive.last == poses.count,
              zip([0] + clipEndExclusive,clipEndExclusive).allSatisfy({ $0 < $1 }) else {
            throw StudioError("Check the reference format, size, skeleton, contacts and take boundaries.")
        }
        var used = Set<Int>()
        for chain in chains.values {
            guard !chain.isEmpty,
                  chain.allSatisfy({ names.indices.contains($0) && $0 > 0 && used.insert($0).inserted }),
                  zip(chain,chain.dropFirst()).allSatisfy({ parents[$1] == $0 }) else {
                throw StudioError("Check the reference skeleton for overlapping or disconnected chains.")
            }
        }
        func check(_ row: [Float]) throws {
            guard row.count == 7 * names.count, row.allSatisfy({ $0.isFinite && abs($0) < 1e6 }),
                  names.indices.allSatisfy({ abs(simd_length_squared(rotation(row,$0).vector) - 1) < 0.001 }) else {
                throw StudioError("Check the reference for missing transforms or invalid rotations.")
            }
        }
        try check(rest)
        for i in poses.indices {
            if i.isMultiple(of:128) { try Task.checkCancellation() }
            try check(poses[i])
        }
    }

    private func rotation(_ row: [Float], _ joint: Int) -> simd_quatd {
        let i = 7 * joint + 3
        return simd_quatd(ix:Double(row[i]), iy:Double(row[i+1]), iz:Double(row[i+2]), r:Double(row[i+3]))
    }

    /// Biped's bundled bodies share the same hip limits and have two knee ranges.
    /// Mirror HumanoidSkeleton's defaults here. Biped checks the actual target at import.
    private static let nativeLimits: [[ClosedRange<Double>]] = [-3.0, 0.0].map { kneeExtension in
        let hip = (-30 * Double.pi / 180)...(120 * Double.pi / 180)
        let knee = (kneeExtension * Double.pi / 180)...(145 * Double.pi / 180)
        return [hip, knee, hip, knee]
    }

    private static func motionStatus(_ samples: [(angles: SIMD4<Double>, speeds: SIMD4<Double>)],
                                     cycle: BipedReadiness.Cycle) -> BipedReadiness.Status {
        if cycle.peakJointRadiansPerSecond > 60 { return .rapidMotion }
        if cycle.peakHipDifferenceRadians <= 0.1 { return .limitedMotion }
        for limits in nativeLimits {
            var first = SIMD4<Double>.zero
            var separated = false, moving = false
            for (index, sample) in samples.enumerated() {
                var angles = sample.angles
                for j in 0..<4 {
                    let limit = limits[j]
                    let next = min(limit.upperBound, max(limit.lowerBound, angles[j] + sample.speeds[j] / 60))
                    angles[j] = min(limit.upperBound, max(limit.lowerBound, angles[j]))
                    if abs((next - angles[j]) * 60) > 60 { return .rapidMotion }
                    if index == 0 { first[j] = angles[j] }
                    if abs(angles[j] - first[j]) > Double(Float.ulpOfOne) { moving = true }
                }
                if abs(angles.x - angles.z) > 0.1 { separated = true }
            }
            if !moving || !separated { return .limitedMotion }
        }
        return .ready
    }

    /// A take begins with unknown support history. Count only new touchdowns inside it.
    func readiness(sourceRows: [Int]? = nil) throws -> BipedReadiness {
        try validateReplay()
        guard let left = chains["leftLeg"], let right = chains["rightLeg"], left.count == 3, right.count == 3 else {
            throw StudioError("Biped export requires a hip, knee and ankle on each side.")
        }
        if let sourceRows, sourceRows.count != poses.count { throw StudioError("Check the motion selection.") }
        // Rest-space deltas use the parent's rest rotation. Humanoid flexion is the
        // transformed quaternion's y component, equal to the source delta's x component.
        var restWorld = [simd_quatd]()
        let identity = simd_quatd(real:1,imag:.zero)
        for j in parents.indices {
            let parent = j == 0 ? identity : restWorld[parents[j]]
            restWorld.append((parent * rotation(rest,j)).normalized)
        }
        func angles(_ frame: Int) -> SIMD4<Double> {
            func flex(_ joint: Int) -> Double {
                let delta = (restWorld[parents[joint]] * rotation(poses[frame],joint) * restWorld[joint].inverse).normalized
                let angle = 2 * atan2(delta.imag.x, delta.real)
                return atan2(sin(angle),cos(angle))
            }
            return SIMD4(-flex(left[0]),flex(left[1]),-flex(right[0]),flex(right[1]))
        }

        func touchdown(_ i: Int, _ foot: Int) -> Bool {
            contacts[i] & foot != 0 && contacts[i-1] & foot == 0
        }
        var selected: (status: BipedReadiness.Status, cycle: BipedReadiness.Cycle)?
        var pair = false, duration = false, starts = 0, start = 0
        for (clip,end) in clipEndExclusive.enumerated() {
            var previous: Int?
            for i in (start + 1)..<end where touchdown(i,1) {
                starts += 1
                defer { previous = i }
                guard selected?.status != .ready, let first = previous else { continue }
                pair = true
                guard (18...150).contains(i-first) else { continue }
                duration = true
                guard ((first + 1)..<i).contains(where: { touchdown($0,2) }) else { continue }
                try Task.checkCancellation()
                var samples = [(angles: SIMD4<Double>, speeds: SIMD4<Double>)]()
                var peakHip = 0.0, peakSpeed = 0.0
                // Keep the same 16 guide phases, but Biped can seed its training
                // resets from other frames. Check every step into the next landing.
                var a = angles(first)
                for frame in first..<i {
                    let b = angles(frame+1)
                    var speeds = SIMD4<Double>.zero
                    for j in 0..<4 {
                        let d = b[j]-a[j]
                        speeds[j] = atan2(sin(d),cos(d)) * 60
                        peakSpeed = max(peakSpeed,abs(speeds[j]))
                        // Only a wrap across ±π can make a clamped hinge move
                        // farther than the shortest source rotation.
                        if abs(d) > .pi {
                            for limits in Self.nativeLimits {
                                let limit = limits[j]
                                let start = min(limit.upperBound,max(limit.lowerBound,a[j]))
                                let end = min(limit.upperBound,max(limit.lowerBound,b[j]))
                                peakSpeed = max(peakSpeed,abs((end-start) * 60))
                            }
                        }
                    }
                    if frame == first + samples.count * (i-first) / 16 {
                        peakHip = max(peakHip,abs(a.x-a.z))
                        samples.append((a,speeds))
                    }
                    a = b
                }
                let cycle = BipedReadiness.Cycle(clip:clip+1,first:first,next:i,
                    sourceFirst:sourceRows?[first],sourceNext:sourceRows?[i],
                    peakHipDifferenceRadians:peakHip,peakJointRadiansPerSecond:peakSpeed)
                // Like Biped, retain the last rejection for diagnosis until a valid cycle wins.
                selected = (Self.motionStatus(samples,cycle:cycle),cycle)
            }
            start = end
        }
        let leftFrames = contacts.count(where:{ $0 & 1 != 0 })
        let rightFrames = contacts.count(where:{ $0 & 2 != 0 })
        func report(_ status: BipedReadiness.Status, _ cycle: BipedReadiness.Cycle? = nil) -> BipedReadiness {
            BipedReadiness(frames:poses.count,clips:clipEndExclusive.count,leftContactFrames:leftFrames,
                           rightContactFrames:rightFrames,leftLandings:starts,cycle:cycle,status:status,
                           detail:status.detail,guidance:cycle == nil ? BipedReadiness.contactAdvice : nil)
        }
        if let selected { return report(selected.status,selected.cycle) }
        if leftFrames + rightFrames == 0 { return report(.noContacts) }
        if !pair { return report(.missingLeftPair) }
        return report(duration ? .missingRightSupport : .outsideDuration)
    }
}
