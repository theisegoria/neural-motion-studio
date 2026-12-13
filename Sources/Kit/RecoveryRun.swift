internal import CMotion
import Foundation
import simd

/// A replay consists of consecutive NHOF packets. State zero is the host input.
struct RecoveryRun: Sendable {
    struct Report: Codable, Sendable {
        let learned: Bool
        let rigID: String
        let range, matchedRow, sourceFrame, taggedTicks, normalAtTick: Int
        let initialHostTick, normalHostTick: String
        let matchedSource: String
        let secondsUntilNormal, squaredDistance: Double
        let frames, packetBytes: Int
    }
    enum Start {
        case pose(Int), row(Int), packet(Data)
    }
    let report: Report
    let frames: Data
    static let kinds = ["getup","prone","supine","left","right"]

    static func execute(_ data: Data, start: Start, floorY: Float = 0,
                        steering: [Float]? = nil, project: Project = Project()) throws -> Self {
        try data.withUnsafeBytes { bytes in
            var m = nmotion()
            guard nmotion_open(&m,bytes.baseAddress,bytes.count) != 0 else { throw StudioError("Invalid NMOT model.") }
            guard m.recovery.frames > 0 else { throw StudioError(String(cString:nmotion_recovery_status(&m))) }
            var input = nmotion_handoff(), plan = nmotion_recovery()
            let world: [Float] = [0,floorY,0,0,0,0,1]
            switch start {
            case .packet(let bytes):
                guard bytes.withUnsafeBytes({ nmotion_handoff_decode(&input,$0.baseAddress,$0.count) }) != 0 else {
                    throw StudioError("Expected one complete NHOF handoff with finite transforms.")
                }
            default:
                var found = false
                for r in 0..<m.recovery.count {
                    let p = m.recovery.ranges.advanced(by:16*Int(r))
                    let row: UInt32
                    switch start {
                    case .pose(let kind) where kind == Int(nmotion_u32(p+12)): row = nmotion_u32(p)
                    case .row(let i) where (Int(nmotion_u32(p))..<Int(nmotion_u32(p+4))).contains(i): row = UInt32(i)
                    default: continue
                    }
                    found = nmotion_recovery_frame(&m,r,row,world,0,&input) != 0
                    break
                }
                guard found else { throw StudioError("No such get-up row or pose. Use --row 0 for custom captures.") }
            }
            guard nmotion_controller_recover(&m,&input,floorY,18,&plan) == 1 else {
                throw StudioError("Recovery needs a compatible rig ID, pose and valid velocities.")
            }
            let r = m.recovery.ranges.advanced(by:Int(plan.range)*16)
            let first = Int(nmotion_u32(r)), kind = Int(nmotion_u32(r+12))
            let source = Int(nmotion_u32(r+8)) + Int(plan.match) - first
            let tagged = Int(plan.end-plan.row), frames = tagged + 31
            let n = 32+52*Int(m.joints)
            let query = steering ?? (0..<27).map { nmotion_f32(m.center.advanced(by:4*$0)) }
            guard query.count == 27 else { throw StudioError("Expected 27 steering features.") }
            var packets = Data(count:n*frames)
            try packets.withUnsafeMutableBytes { dst in
                for i in 0..<frames {
                    if i.isMultiple(of:32) { try Task.checkCancellation() }
                    if i > 0 {
                        let step = nmotion_recovery_tick(&m,&plan,query,Float(project["trajectory"]),
                                                        UInt32(project["interval"]),Float(project["blend"]),0)
                        guard step == (i <= tagged ? 1:2) else { throw StudioError("Unable to resume the motion controller.") }
                    }
                    guard nmotion_handoff_encode(&plan.visible,dst.baseAddress!.advanced(by:i*n),n) == n else {
                        throw StudioError("Unable to encode the recovery pose.")
                    }
                }
            }
            let report = Report(learned:m.learned != 0,rigID:String(m.recovery.rig_id,radix:16),
                                range:Int(plan.range),matchedRow:Int(plan.match),sourceFrame:source,
                                taggedTicks:tagged,normalAtTick:tagged+1,initialHostTick:String(input.tick),
                                normalHostTick:String(input.tick+UInt64(tagged+1)),matchedSource:kinds[kind],
                                secondsUntilNormal:Double(tagged+1)/60,squaredDistance:plan.distance_squared,
                                frames:frames,packetBytes:n)
            return Self(report:report,frames:packets)
        }
    }

    static func command(_ args: [String]) throws -> String {
        guard (args.count == 6 || args.count == 8), args[4] == "--out" else { throw StudioError(Engine.help) }
        let start: Start
        switch args[2] {
        case "--pose":
            guard let index = kinds.firstIndex(of:args[3]), index > 0 else { throw StudioError(Engine.help) }
            start = .pose(index)
        case "--row":
            guard let row = Int(args[3]), row >= 0 else { throw StudioError(Engine.help) }
            start = .row(row)
        case "--state":
            let packet = URL(fileURLWithPath:args[3])
            guard let n = try packet.resourceValues(forKeys:[.fileSizeKey]).fileSize, n <= NMOTION_HANDOFF_MAX_BYTES else {
                throw StudioError("Choose one NHOF packet.")
            }
            start = .packet(try Data(contentsOf:packet))
        default: throw StudioError(Engine.help)
        }
        var floor: Float = 0
        if args.count == 8 {
            guard args[6] == "--floor", let x = Float(args[7]), x.isFinite else { throw StudioError(Engine.help) }
            floor = x
        }
        let model = try Data(contentsOf:URL(fileURLWithPath:args[1]),options:.mappedIfSafe)
        let run = try execute(model,start:start,floorY:floor)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        let json = try encoder.encode(run.report)
        let out = URL(fileURLWithPath:args[5],isDirectory:true)
        let stage = out.deletingLastPathComponent().appendingPathComponent(".getup-"+UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at:stage,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:stage) }
        try json.write(to:stage.appendingPathComponent("report.json"))
        try run.frames.prefix(run.report.packetBytes).write(to:stage.appendingPathComponent("Input.nhof"))
        try run.frames.write(to:stage.appendingPathComponent("Frames.nhof"))
        try fm.moveItem(at:stage,to:out)
        return String(decoding:json,as:UTF8.self)
    }
}
