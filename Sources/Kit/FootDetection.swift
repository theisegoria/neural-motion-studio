import Foundation
import simd

extension Project {
    /// Stored only when enabled. Older projects retain their original masks.
    public var steadyFeet: Bool {
        get { values["steadyFeet"] == 1 }
        set { values["steadyFeet"] = newValue ? 1 : nil }
    }
}

enum FootDetection {
    /// Included in the key and operation journal for steady-contact projects.
    static let supportRevision = 3

    /// Offline contact hints for *stationary* support. Use the same world-space
    /// ankle path as cleanup, with time measured at the normalized 60 Hz rate.
    /// No samples on either side of a clip boundary may contribute.
    static func steady(_ clip: Clip, world: [Pose], clearance: Float) -> [[Float]] {
        var result = [[Float]](repeating: [Float](repeating: 0, count: world.count), count: 2)
        var first = 0
        for end in clip.segments {
            defer { first = end }
            let n = end - first
            guard n >= 3 else { continue }
            for (side, foot) in clip.feet.enumerated() {
                let p = (first..<end).map { world[$0].t[foot] }
                // Estimate a typical extended leg independently for each side.
                // Rigs with a ground-level root may have no positive drop.
                let drop = (0..<n).map { world[first + $0].t[0].y - p[$0].y }
                let sorted = drop.sorted()
                let q = (n - 1) * 9
                let a = q / 10
                let extended = sorted[a] + (sorted[min(a+1,n-1)] - sorted[a]) * Float(q % 10) / 10
                var filtered = p
                for i in 1..<(n-1) {
                    filtered[i] += ((p[i-1] - p[i]) + (p[i+1] - p[i])) * 0.25
                }
                // Alternating samples cancel exactly under the smoothing kernel.
                // If the raw ankle is a full tick of travel away from its estimate,
                // it cannot establish support or a local floor for adjacent frames.
                let speedLimit: Float = 0.65
                let inlier = p.indices.map { simd_distance(p[$0], filtered[$0]) * 60 < speedLimit }
                let speed = (1..<n).map { simd_distance(filtered[$0], filtered[$0-1]) * 60 }
                var start = 0
                var hasRest = false
                for i in 0...n {
                    if i < n, inlier[i] {
                        // Average the magnitudes so a direction reversal does not
                        // masquerade as zero motion. Look +/- 200 ms for this
                        // foot's local floor, independent of the opposite foot.
                        let v = (speed[max(0,i-1)] + speed[min(i,n-2)]) * 0.5
                        var low = p[i].y
                        // A different tread must not suppress contact on this one.
                        // Ignore the other side of an intervening swing.
                        for direction in [-1,1] {
                            for distance in 1...12 {
                                let j = i + direction*distance
                                guard j >= 0, j < n, inlier[j], speed[min(j,j-direction)] < speedLimit else { break }
                                low = min(low,p[j].y)
                            }
                        }
                        if v < speedLimit, p[i].y - low <= clearance,
                           extended < 0.1 || drop[i] > 0.6 * extended {
                            hasRest = hasRest || v <= 0.35
                            continue
                        }
                    }
                    if hasRest && i - start >= 3 {
                        for j in start..<i { result[side][first + j] = 1 }
                    }
                    start = i + 1
                    hasRest = false
                }
            }
        }
        return result
    }

    struct Interval: Encodable {
        let clip: Int
        let foot: String
        let first, last: Int
        let horizontalMetersPerSecond: Double?
    }

    struct Report: Encodable {
        let format = "nmotion.contacts"
        let version = 1
        let mode: String
        let frames, contactPairs: Int
        let horizontalMetersPerSecond: Double?
        let intervals: [Interval]

        init(_ project: Project) throws {
            let clip = try Clip.load(project)
            let world = clip.poses.map { $0.world(clip.parents) }
            let mask = Database.contactMask(clip, world, Float(project["contact"]), project.marks,
                                            steady: project.steadyFeet)
            mode = project.steadyFeet ? "steady" : "height"
            frames = world.count
            var rows = [Interval](), pairs = 0, total = 0.0, first = 0
            for (index, end) in clip.segments.enumerated() {
                for (side, foot) in clip.feet.enumerated() {
                    var i = first
                    while i < end {
                        guard mask[side][i] > 0 else { i += 1; continue }
                        let start = i
                        var travel = 0.0
                        while i < end && mask[side][i] > 0 {
                            if i > start {
                                let d = world[i].t[foot] - world[i-1].t[foot]
                                travel += hypot(Double(d.x), Double(d.z))
                            }
                            i += 1
                        }
                        let count = i - start - 1
                        pairs += count
                        total += travel
                        rows.append(.init(clip: index+1, foot: side == 0 ? "left" : "right", first: start, last: i-1,
                                          horizontalMetersPerSecond: count > 0 ? travel * 60 / Double(count) : nil))
                    }
                }
                first = end
            }
            contactPairs = pairs
            horizontalMetersPerSecond = pairs > 0 ? total * 60 / Double(pairs) : nil
            intervals = rows
        }
    }

    static func command(_ args: [String], source: URL) throws -> String {
        let edit = args.count == 6
        guard args.count == 2 || (edit && args[2] == "--mode" && ["height","steady"].contains(args[3]) && args[4] == "--out")
        else { throw StudioError(Engine.help) }
        var history = try HistoryTimeline(data: HistoryTimeline.file(source), tool: Studio.cli)
        guard !edit || history.warnings.isEmpty else { throw StudioError("Verify the project history before editing contacts.") }
        let original = try Project.read(history.current)
        var project = original
        if edit { project.steadyFeet = args[3] == "steady" }
        let report = try Report(project)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let result = try encoder.encode(report)
        if edit {
            let destination = URL(fileURLWithPath: args[5]).standardizedFileURL
            guard destination.pathExtension == Studio.projectExtension,
                  !history.enrolled || destination.deletingLastPathComponent() == source.deletingLastPathComponent().standardizedFileURL
            else { throw StudioError("Choose a new .nmotionproject beside the original to keep relative history references valid.") }
            if original != project {
                try history.record(project.encoded(), op: "Detect Foot Contacts", params: ["mode": report.mode])
            }
            try history.encoded().write(to: destination, options: .withoutOverwriting)
        }
        return String(decoding: result, as: UTF8.self)
    }
}
