import Foundation

/// Exact AABB index over contiguous clip pages. A coarse node spans sixteen fine pages.
/// Ties resolve to the first source frame, matching the portable exhaustive reader.
struct SearchIndex: Sendable {
    struct Bounds: Sendable {
        let start: Int, end: Int
        let lo, hi: [Float]

        init(_ rows: [[Float]], _ start: Int, _ end: Int) {
            self.start = start
            self.end = end
            var a = rows[start], b = a
            for i in start+1..<end {
                for j in 0..<27 {
                    a[j] = min(a[j],rows[i][j]); b[j] = max(b[j],rows[i][j])
                }
            }
            lo = a; hi = b
        }

        func relevant(_ q: [Float], _ weight: Float, _ best: Float) -> Bool {
            var score: Float = 0
            for j in 0..<27 {
                let d = max(0, max(lo[j]-q[j], q[j]-hi[j]))
                score += d*d*(j < 15 ? 1 : weight)
                if score >= best { return false }
            }
            return true
        }
    }

    let large, small: [Bounds]

    init(_ rows: [[Float]]) {
        large = stride(from:0,to:rows.count,by:256).map { Bounds(rows,$0,min($0+256,rows.count)) }
        small = stride(from:0,to:rows.count,by:16).map { Bounds(rows,$0,min($0+16,rows.count)) }
    }

    func search(_ rows: [[Float]], _ query: [Float], _ weight: Float) -> Int {
        var best = Float.infinity, id = 0
        for node in large where node.relevant(query,weight,best) {
            for j in node.start/16..<(node.end+15)/16 {
                let page = small[j]
                if !page.relevant(query,weight,best) { continue }
                for index in page.start..<page.end {
                    let row = rows[index]
                    var d: Float = 0
                    for i in 0..<27 {
                        let v = query[i]-row[i]
                        d += v*v*(i<15 ? 1 : weight)
                        if d >= best { break }
                    }
                    if d < best { best = d; id = index }
                }
            }
        }
        return id
    }
}
