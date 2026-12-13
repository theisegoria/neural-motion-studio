import Foundation

extension StudioBench {
    static func measure(_ gate: String) throws -> ([BenchMetric],Int) {
        guard ["cpu"].contains(gate) else {
            throw StudioError("Available benchmark gates for this build: cpu.")
        }
        func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds-start)/1e6 }
        var rows = [BenchMetric]()

        let p = Project()
        let db = try Database(project:p)
        let model = try MotionModel(db)
        let json = try db.compare(p,model)
        let stats = try JSONDecoder().decode([String:Double].self,from:Data(json.utf8))
        for name in stats.keys.sorted() {
            if name == "comparisonFrames" || name == "heldOutFrames" || name == "contactPairs" { continue }
            let unit = name.hasSuffix("Bytes") ? "bytes" : name.hasSuffix("Degrees") ? "deg" :
                name.hasSuffix("MicrosecondsPerFrame") ? "µs/frame" : name.hasSuffix("PerSecond") ? "m/s" : "m"
            rows.append(BenchMetric("motion."+name,stats[name]!,unit))
        }
        return (rows,441)
    }
}
