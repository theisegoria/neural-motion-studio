import Foundation

/// Two seekable tracks for the model's ordinary timeline. A tagged selection
/// keeps the original stance phase on both cut edges. Only the age and full
/// duration of a retained contact may refer outside the exported selection.
struct FootClock: Sendable {
    struct Run: Sendable, Equatable {
        let first, end, age, ticks: Int
    }
    let feet: [[Run]]

    func contact(_ side: Int, at frame: Int) -> Run? {
        let runs = feet[side]
        var lo = 0, hi = runs.count
        while lo < hi {
            let middle = (lo+hi)/2
            if runs[middle].end <= frame { lo = middle+1 } else { hi = middle }
        }
        return lo < runs.count && runs[lo].first <= frame ? runs[lo] : nil
    }

    init(_ selected: Database, original: Database? = nil, rows: [Int]? = nil) {
        let source = original ?? selected
        feet = (0..<2).map { side in
            var result = [Run]()
            var frame = 0
            while frame < selected.features.count {
                guard selected.contacts[side][frame] > 0 else { frame += 1; continue }
                let row = rows?[frame] ?? frame
                let age = row - source.contactStarts[side][row]
                let ticks = Int(source.landings[side][row].z) + 1
                let end = frame + Int(selected.landings[side][frame].z) + 1
                result.append(Run(first:frame,end:end,age:age,ticks:ticks))
                frame = end
            }
            return result
        }
    }
}

extension Database {
    var footClock: FootClock { selectedClock ?? FootClock(self) }

    func clockFile() -> Data {
        let tracks = footClock.feet
        var bytes = Data("NMSC".utf8)
        func appendHash(_ hash: UInt64) {
            bytes.integer(Int(hash & 0xffffffff))
            bytes.integer(Int(hash >> 32))
        }
        for value in [1, clip.names.count, features.count, tracks[0].count, tracks[1].count] {
            bytes.integer(value)
        }
        appendHash(StanceGuide.fingerprint(featureMetadata()))
        appendHash(StanceGuide.fingerprint(Data(features.indices.map { UInt8(phase($0)) })))
        for track in tracks {
            for run in track {
                for value in [run.first, run.end, run.age, run.ticks] { bytes.integer(value) }
            }
        }
        appendHash(StanceGuide.fingerprint(bytes))
        return bytes
    }
}
