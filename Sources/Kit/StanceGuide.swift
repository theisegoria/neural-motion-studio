import Foundation

extension Project {
    /// Guide searches from a supplied stance clock. The fit itself stays unchanged.
    public var guideStance: Bool {
        get { values["guideStance"] == 1 }
        set { values["guideStance"] = newValue ? 1 : nil }
    }
}

/// One mean body-feature curve per stance side. A long contact and a short
/// contact contribute equally. The last twelve steering inputs are never fit.
struct StanceGuide: Sendable {
    static let samples = 17, width = 15
    let spans: [Int]
    let values: [Float]
    var available: Bool { spans[0]+spans[1] > 0 }

    init(features: [[Float]], contacts: [[Float]], ends: [Int], clock: FootClock? = nil) {
        let length = Self.samples*Self.width
        var sums = [Double](repeating:0,count:2*length)
        var weights = [Double](repeating:0,count:2*Self.samples)
        var counts = [0,0]
        for side in 0...1 {
            var row = 0
            while row < features.count {
                guard contacts[side][row] > 0 else { row += 1; continue }
                let start = row
                var exclusive = false
                while row <= ends[start], contacts[side][row] > 0 {
                    if contacts[1-side][row] == 0 { exclusive = true }
                    row += 1
                }
                let duration = row-start
                let run = clock?.contact(side,at:start)
                let ticks = run?.ticks ?? duration
                let age = run?.age ?? 0
                guard exclusive, duration >= 2, (2...3600).contains(ticks) else { continue }
                var contributed = false
                for sample in 0..<Self.samples {
                    // A trimmed support contributes only its visible phases.
                    // Never read an excluded pose to complete a partial step.
                    let t = Double(sample*(ticks-1))/Double(Self.samples-1) - Double(age)
                    guard (0...Double(duration-1)).contains(t) else { continue }
                    weights[side*Self.samples+sample] += 1
                    contributed = true
                    let lo = start + Int(t), hi = min(row-1,lo+1)
                    let offset = side*length + sample*Self.width
                    for j in 0..<Self.width {
                        let a = Double(features[lo][j]), b = Double(features[hi][j])
                        sums[offset+j] += a+(b-a)*(t-Double(Int(t)))
                    }
                }
                if contributed { counts[side] += 1 }
            }
        }
        spans = counts
        var fitted = [Float](repeating:0,count:2*length)
        for side in 0...1 where counts[side] > 0 {
            let start = side*Self.samples
            let known = (start..<(start+Self.samples)).filter { weights[$0] > 0 }
            for sample in start..<(start+Self.samples) {
                // Interpolate gaps between covered phases and hold the nearest
                // observation at either end of a partially annotated step.
                let a = known.last { $0 <= sample } ?? known[0]
                let b = known.first { $0 >= sample } ?? known[known.count-1]
                let blend = a == b ? 0 : Double(sample-a)/Double(b-a)
                for j in 0..<Self.width {
                    let u = sums[a*Self.width+j]/weights[a]
                    let v = sums[b*Self.width+j]/weights[b]
                    fitted[sample*Self.width+j] = Float(u+(v-u)*blend)
                }
            }
        }
        values = fitted
    }

    /// The phase includes both touchdown and the final planted tick.
    /// Leave the original body alone in flight or double support.
    @discardableResult
    func apply(to query: inout [Float], contacts: UInt32, age: Int, ticks: Int) -> Bool {
        guard query.count == 27, contacts == 1 || contacts == 2,
              (2...3600).contains(ticks), (0..<ticks).contains(age) else { return false }
        let side = Int(contacts)-1
        guard spans[side] > 0 else { return false }
        let t = Float(age*(Self.samples-1))/Float(ticks-1)
        let index = min(Int(t),Self.samples-2)
        let weight = t-Float(index)
        let start = (side*Self.samples+index)*Self.width
        for j in 0..<Self.width {
            let a = values[start+j], b = values[start+j+Self.width]
            query[j] = (1-weight)*a + weight*b
        }
        return true
    }

    /// FNV-1a over the shared NMOT metadata and over the complete guide prefix.
    /// This detects stale pairs and accidental corruption, without authenticating either file.
    static func fingerprint(_ data: Data) -> UInt64 {
        data.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }
}

extension Database {
    /// The source contact track stands in for the host's own clock in the editor.
    @discardableResult
    func guide(_ query: inout [Float], at frame: Int) -> Bool {
        let mask = phase(frame)
        guard mask == 1 || mask == 2 else { return false }
        let side = Int(mask)-1
        if let run = selectedClock?.contact(side,at:frame) {
            return stanceGuide.apply(to:&query,contacts:mask,age:run.age+frame-run.first,ticks:run.ticks)
        }
        return stanceGuide.apply(to:&query,contacts:mask,age:frame-contactStarts[side][frame],
                                 ticks:Int(landings[side][frame].z)+1)
    }

    /// NMSG v1 is independent of the choice of database or learned controller.
    func guideFile() throws -> Data {
        guard stanceGuide.available, stanceGuide.values.allSatisfy(\.isFinite) else {
            throw StudioError("A stance guide needs at least one marked support interval with two or more frames and some single support.")
        }
        var bytes = Data("NMSG".utf8)
        for value in [1,clip.names.count,features.count,stanceGuide.spans[0],stanceGuide.spans[1]] {
            bytes.integer(value)
        }
        func appendHash(_ hash: UInt64) {
            bytes.integer(Int(hash & 0xffffffff))
            bytes.integer(Int(hash >> 32))
        }
        appendHash(StanceGuide.fingerprint(featureMetadata()))
        // A database carries the source masks, so an annotation-only edit
        // can also be rejected when loading its previous guide.
        appendHash(StanceGuide.fingerprint(Data(features.indices.map { UInt8(phase($0)) })))
        bytes.floats(stanceGuide.values)
        appendHash(StanceGuide.fingerprint(bytes))
        return bytes
    }
}
