// Compile this with the public MotionRuntime.swift and CMotion C headers only.
import CMotion
import Foundation

@main
struct CheckClock {
    static func main() throws {
        let args = CommandLine.arguments
        func file(_ n: Int) throws -> Data { try Data(contentsOf:URL(fileURLWithPath:args[n])) }
        let source = try file(1)
        // Derive truth from the uncut database, independently of NMSC.
        let masks: [UInt32] = source.withUnsafeBytes { raw in
            var model = nmotion()
            precondition(nmotion_open(&model,raw.baseAddress,raw.count) == 1 && model.learned == 0)
            precondition(model.frames == 360 && model.segments == 1)
            return (0..<Int(model.frames)).map { i in
                let row = model.records.advanced(by:i*4*(29+7*Int(model.joints))+108)
                return (nmotion_f32(row)>0 ? 1:0) | (nmotion_f32(row+4)>0 ? 2:0)
            }
        }
        let controller = try MotionRuntime(data:file(2))
        let data = try file(3), guide = try file(4)
        let clock = try controller.footClock(data:data,guide:guide)
        let profile = try controller.stanceGuide(data:guide)
        let unguided = try controller.footClock(data:data)
        let raw = (0..<27).map { Float($0)/100 }
        let ranges = [26...84,111...149,180...209,265...302,327...357]
        let rows = ranges.flatMap { Array($0) }
        precondition(clock.frames == rows.count)
        var partial = 0, active = 0, seekCount = 0
        // Three passes. The last one visits every frame in an interleaved order.
        for order in [Array(rows.indices),Array(rows.indices.reversed()),rows.indices.sorted(by:{ $0%7 < $1%7 })] {
            for f in order {
                let sourceFrame = rows[f]
                let range = ranges.first { $0.contains(sourceFrame) }!
                let sample = try clock.at(f)
                let replay = try unguided.at(f)
                precondition(sample.mask == masks[sourceFrame] && sample == replay)
                var direct = raw
                for side in 0...1 {
                    let bit = UInt32(1)<<side
                    let foot = side == 0 ? sample.left : sample.right
                    let landed = (sourceFrame...range.upperBound).first { masks[$0]&bit != 0 }
                    guard let contact = landed else {
                        precondition(!foot.planted && foot.age == 0 && foot.ticks == 0 && foot.ticksUntil == 0)
                        continue
                    }
                    var start = contact, end = contact
                    while start>0 && masks[start-1]&bit != 0 { start -= 1 }
                    while end+1<masks.count && masks[end+1]&bit != 0 { end += 1 }
                    precondition(foot.age == contact-start && foot.ticks == end-start+1)
                    precondition(foot.ticksUntil == contact-sourceFrame)
                    precondition(foot.planted == (contact == sourceFrame))
                    if foot.planted {
                        active += 1
                        if start<range.lowerBound || end>range.upperBound { partial += 1 }
                    }
                    if sample.mask == bit {
                        direct = try profile.guiding(raw,contacts:bit,age:UInt32(contact-start),ticks:UInt32(end-start+1))
                    }
                }
                let query = try clock.guiding(raw,at:f)
                precondition(query == direct && query.suffix(12) == raw.suffix(12))
                let pose = try controller.pose(query:query)
                precondition(pose.count == controller.jointCount*7 && pose.allSatisfy(\.isFinite))
                seekCount += 1
            }
        }
        for i in [-1,clock.frames,Int.max] {
            do { _ = try clock.at(i); preconditionFailure("Bad frame accepted") }
            catch MotionRuntime.Error.invalidRequest {}
        }
        do { _ = try unguided.guiding(raw,at:0); preconditionFailure("Guide missing") }
        catch MotionRuntime.Error.invalidRequest {}
        do { _ = try controller.footClock(data:data.dropLast()); preconditionFailure("Short file accepted") }
        catch MotionRuntime.Error.invalidModel {}
        precondition(partial>0)
        print(controller.learned ? "Learned":"Database",clock.frames,"frames,",active/3,"planted samples,",
              partial/3,"inside partial steps,",seekCount,"seeks,",data.count,"bytes.")
    }
}
