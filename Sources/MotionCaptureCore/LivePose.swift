import CompanionFormat
import Foundation
import simd

/// The events of the live preview: the phone streams joint positions to the studio while it records.
///
/// Each event is one JSON object of at most 64 KiB on a CompanionLink live connection.
/// `skeleton` comes first and again whenever the source changes; `pose` follows per frame.
public enum LivePose: Equatable, Sendable {
    public static let format = "io.github.theisegoria.motioncapture.live"

    case skeleton(source: String, names: [String], parents: [Int])
    /// World positions in metres, three values per joint, and the capture clock in seconds.
    case pose(time: Double, tracked: Bool, positions: [Float])

    private struct Wire: Codable {
        var type = "event"
        var kind: String
        var source: String?
        var names: [String]?
        var parents: [Int]?
        var time: Double?
        var tracked: Bool?
        var positions: [Float]?
    }

    public func encoded() throws -> Data {
        let wire: Wire
        switch self {
        case .skeleton(let source, let names, let parents):
            wire = Wire(kind: "skeleton", source: source, names: names, parents: parents)
        case .pose(let time, let tracked, let positions):
            // Millimetres are enough for a preview and keep the event small.
            wire = Wire(kind: "pose", time: time, tracked: tracked, positions: positions.map { ($0 * 1000).rounded() / 1000 })
        }
        let data = try JSONEncoder().encode(wire)
        guard data.count <= 64 << 10 else { throw CaptureError("A live event is larger than 64 KiB.") }
        return data
    }

    public static func decode(_ data: Data) throws -> LivePose {
        guard data.count <= 64 << 10, let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.type == "event" else {
            throw CaptureError("The live event could not be read.")
        }
        switch wire.kind {
        case "skeleton":
            guard let names = wire.names, let parents = wire.parents, (3...256).contains(names.count), parents.count == names.count,
                  parents.enumerated().allSatisfy({ $0.element >= -1 && $0.element < $0.offset }) else {
                throw CaptureError("The live skeleton is not valid.")
            }
            return .skeleton(source: wire.source ?? "", names: names, parents: parents)
        case "pose":
            guard let time = wire.time, time.isFinite, let positions = wire.positions, positions.count % 3 == 0,
                  positions.count <= 768, positions.allSatisfy(\.isFinite) else {
                throw CaptureError("The live pose is not valid.")
            }
            return .pose(time: time, tracked: wire.tracked ?? true, positions: positions)
        default:
            throw CaptureError("Unknown live event \(wire.kind).")
        }
    }

    /// The pose event for a captured frame: every joint's position in the capture's world.
    public static func pose(_ frame: RawTake.Frame, source: RawTake.Source, parents: [Int]) -> LivePose {
        let model = source == .vision ? VisionBody.modelPositions(frame)
            : MotionSkeleton.model(frame.local, parents: parents).map(\.position)
        var values = [Float]()
        values.reserveCapacity(model.count * 3)
        for point in model {
            let world = frame.root * SIMD4(point.x, point.y, point.z, 1)
            values.append(contentsOf: [world.x, world.y, world.z])
        }
        return .pose(time: frame.timestamp, tracked: frame.flags.contains(.bodyTracked), positions: values)
    }
}
