import Foundation
import Accelerate
import Darwin

/// Use the Release build's paired trigonometry in every configuration. A one-bit
/// change in these inputs can grow over repeated steps of the learned controller.
func gaitRotation(angle: Float, axis: V3) -> Q {
    var s: Float = 0, c: Float = 0
    Darwin.__sincosf(angle * 0.5, &s, &c)
    return Q(real: c, imag: axis * s)
}

/// Dense row-major matrix multiply. Training and inference use the same weight layout as the C runtime.
func multiply(_ a: [Float], _ b: [Float], rows m: Int, inner k: Int, columns n: Int, transpose: Bool = false) -> [Float] {
    var c = [Float](repeating: 0, count: m*n)
    var source = a
    if transpose {
        source = [Float](repeating: 0, count: a.count)
        vDSP_mtrans(a, 1, &source, 1, vDSP_Length(m), vDSP_Length(k))
    }
    vDSP_mmul(source, 1, b, 1, &c, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
    return c
}

/// A deterministic random-feature MLP. Fit the final layer by regularized least squares.
/// Hidden weights are frozen. Uses no Python process, remote model or training service.
struct Regressor: Sendable {
    var widths: [Int]
    var layers: [[Float]]

    init(widths: [Int], layers: [[Float]]) {
        self.widths = widths
        self.layers = layers
    }

    init(x: [[Float]], y: [[Float]], hidden: [Int], seed: UInt64, ridge: Float = 0.002) {
        widths = [x[0].count] + hidden + [y[0].count]
        layers = []
        var state = seed
        func random() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / 8_388_608 - 1
        }
        let m = x.count
        var features: [Float] = x.flatMap { $0 + [Float(1)] }
        var p = x[0].count + 1
        for h in hidden {
            let scale = sqrt(5 / Float(p))
            let weights = (0..<(p*h)).map { _ in scale * random() }
            layers.append(weights)
            let z = multiply(features, weights, rows: m, inner: p, columns: h)
            features = []
            features.reserveCapacity((h+1) * m)
            for r in 0..<m {
                for j in 0..<h { features.append(tanh(z[r*h+j])) }
                features.append(1)
            }
            p = h+1
        }
        let n = y[0].count
        var gram = multiply(features, features, rows: p, inner: m, columns: p, transpose: true).map(Double.init)
        var rhs = multiply(features, y.flatMap { $0 }, rows: p, inner: m, columns: n, transpose: true).map(Double.init)
        for i in 0..<p { gram[i*p+i] += Double(ridge) }
        Self.solve(&gram,&rhs,features:p,outputs:n)
        layers.append(rhs.map(Float.init))
    }

    static func solve(_ gram: inout [Double],_ rhs: inout [Double],features p: Int,outputs n: Int) {
        // Cholesky factorization, followed by forward and backward substitution.
        for i in 0..<p {
            for j in 0...i {
                var value = gram[i*p+j]
                for k in 0..<j { value -= gram[i*p+k] * gram[j*p+k] }
                gram[i*p+j] = i == j ? sqrt(max(1e-9,value)) : value / gram[j*p+j]
            }
        }
        for i in 0..<p {
            for j in 0..<i {
                let k = gram[i*p+j]
                for c in 0..<n { rhs[i*n+c] -= k * rhs[j*n+c] }
            }
            for c in 0..<n { rhs[i*n+c] /= gram[i*p+i] }
        }
        for i in (0..<p).reversed() {
            for j in (i+1)..<p {
                let k = gram[j*p+i]
                for c in 0..<n { rhs[i*n+c] -= k * rhs[j*n+c] }
            }
            for c in 0..<n { rhs[i*n+c] /= gram[i*p+i] }
        }
    }

    func callAsFunction(_ x: [Float]) -> [Float] {
        var a = x
        for (i, weights) in layers.enumerated() {
            a = multiply(a + [1], weights, rows: 1, inner: a.count+1, columns: widths[i+1])
            if i+1 < layers.count { a = a.map { tanh($0) } }
        }
        return a
    }
}

extension Data {
    mutating func integer(_ n: Int) {
        var v = UInt32(n).littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func floats(_ values: [Float]) {
        values.withUnsafeBytes { append(contentsOf: $0) }
    }
    mutating func network(_ model: Regressor) {
        integer(model.layers.count)
        for n in model.widths { integer(n) }
        for w in model.layers { floats(w) }
    }
}
