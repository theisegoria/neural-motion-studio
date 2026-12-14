import SwiftUI
import simd

/// A skeleton drawn as lines, seen from the front, the side or above.
struct StickFigure: View {
    enum Angle: String, CaseIterable, Identifiable {
        case front = "Front", side = "Side", top = "Top"
        var id: String { rawValue }

        /// The point on the drawing plane, in metres: x to the right and y up.
        func plane(_ p: SIMD3<Float>) -> SIMD2<Float> {
            switch self {
            // The figure faces +Z, so from the front its left side is on the viewer's right.
            case .front: SIMD2(-p.x, p.y)
            case .side: SIMD2(p.z, p.y)
            case .top: SIMD2(-p.x, p.z)
            }
        }
    }

    let points: [SIMD3<Float>]
    let parents: [Int]
    let angle: Angle
    /// The space to show, in metres, so the figure keeps its size while it moves.
    let bounds: (low: SIMD3<Float>, high: SIMD3<Float>)

    var body: some View {
        Canvas { context, size in
            let a = angle.plane(bounds.low), b = angle.plane(bounds.high)
            let low = simd_min(a, b), high = simd_max(a, b)
            let span = simd_max(high - low, SIMD2(repeating: 0.5))
            let scale = min(size.width / CGFloat(span.x), size.height / CGFloat(span.y)) * 0.9
            let middle = (low + high) / 2
            func place(_ p: SIMD3<Float>) -> CGPoint {
                let q = angle.plane(p) - middle
                return CGPoint(x: size.width / 2 + CGFloat(q.x) * scale, y: size.height / 2 - CGFloat(q.y) * scale)
            }
            var bones = Path()
            for (joint, parent) in parents.enumerated() where parent >= 0 && joint < points.count && parent < points.count {
                bones.move(to: place(points[parent]))
                bones.addLine(to: place(points[joint]))
            }
            context.stroke(bones, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .topLeading) {
            Text(angle.rawValue).font(.caption2).foregroundStyle(.secondary).padding(6)
        }
        .accessibilityElement()
        .accessibilityLabel("Stick figure, \(angle.rawValue.lowercased()) view")
        .accessibilityIdentifier("stick-\(angle.rawValue.lowercased())")
    }
}

/// The tracked joints drawn over the camera view.
struct SkeletonOverlay: View {
    let points: [SIMD2<Float>]
    let parents: [Int]

    var body: some View {
        Canvas { context, size in
            guard points.count == parents.count else { return }
            func place(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(p.x) * size.width, y: CGFloat(p.y) * size.height) }
            var bones = Path()
            for (joint, parent) in parents.enumerated() where parent >= 0 {
                let a = points[parent], b = points[joint]
                guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
                bones.move(to: place(a))
                bones.addLine(to: place(b))
            }
            context.stroke(bones, with: .color(.green), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
        .allowsHitTesting(false)
    }
}
