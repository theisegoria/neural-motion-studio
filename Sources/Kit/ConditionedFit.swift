import Accelerate
import Foundation

public extension Project {
    /// An absent setting selects the original fit, including its original bytes.
    var conditionedFit: Bool {
        get { values["conditionedFit"] == 1 }
        set { values["conditionedFit"] = newValue ? 1:nil }
    }
}

extension Regressor {
    /// Keep exactly the original two dense layers. Fold feature scaling into
    /// the first affine map and centering into the last bias for every host.
    static func conditioned(_ inputs: [[Float]],_ targets: [[Float]],
                            observedCount: Int,seed: UInt64) throws -> Regressor {
        let n = inputs.count, hidden = 96
        guard observedCount > 0, observedCount <= n, n == targets.count else {
            throw StudioError("Invalid conditioned training rows.")
        }
        let width = inputs[0].count, outputs = targets[0].count

        // Steering augmentation can greatly exceed the measured range of
        // motion. Estimate spread only on source examples, before augmentation.
        var mean = [Float](repeating:0,count:width), variance = mean
        for row in inputs.prefix(observedCount) {
            for j in 0..<width { mean[j] += row[j]/Float(observedCount) }
        }
        for row in inputs.prefix(observedCount) {
            for j in 0..<width {
                let d = row[j]-mean[j]
                variance[j] += d*d/Float(observedCount)
            }
        }
        let active = variance.indices.filter { variance[$0] > 1e-7 }
        var first = [Float](repeating:0,count:(width+1)*hidden)
        var state = seed
        func random() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40)/8_388_608-1
        }
        for unit in 0..<hidden {
            var norm: Float = 0
            for j in active {
                let direction = random()
                // Latents have smaller magnitudes than the 27 normalized features.
                let spread = max(sqrt(variance[j]),j < 27 ? 0.1:0.015)
                first[j*hidden+unit] = direction/spread
                norm += direction*direction
            }
            let scale: Float = 0.25/sqrt(max(norm,1e-9))
            var bias: Float = 0
            for j in active {
                first[j*hidden+unit] *= scale
                bias -= mean[j]*first[j*hidden+unit]
            }
            first[width*hidden+unit] = bias + random()*0.25
        }
        try Task.checkCancellation()
        let raw = multiply(inputs.flatMap { $0+[Float(1)] },first,rows:n,inner:width+1,columns:hidden)
        var design = raw.map { Double(tanh($0)) }
        // The intercept is not regularized. Constant target columns such as
        // bind offsets therefore remain constant even on unfamiliar requests.
        var response = targets.flatMap { $0.map(Double.init) }
        var center = [Double](repeating:0,count:hidden), bias = [Double](repeating:0,count:outputs)
        for i in 0..<n {
            for j in 0..<hidden { center[j] += design[i*hidden+j]/Double(n) }
            for j in 0..<outputs { bias[j] += response[i*outputs+j]/Double(n) }
        }
        for i in 0..<n {
            for j in 0..<hidden { design[i*hidden+j] -= center[j] }
            for j in 0..<outputs { response[i*outputs+j] -= bias[j] }
        }
        try Task.checkCancellation()
        var transpose = [Double](repeating:0,count:hidden*n)
        var gram = [Double](repeating:0,count:hidden*hidden)
        var weights = [Double](repeating:0,count:hidden*outputs)
        let h = vDSP_Length(hidden), rows = vDSP_Length(n)
        vDSP_mtransD(design,1,&transpose,1,h,rows)
        vDSP_mmulD(transpose,1,design,1,&gram,1,h,h,rows)
        vDSP_mmulD(transpose,1,response,1,&weights,1,h,vDSP_Length(outputs),rows)
        for i in 0..<hidden { gram[i*hidden+i] += 0.05 }
        try Task.checkCancellation()
        Self.solve(&gram,&weights,features:hidden,outputs:outputs)
        for i in 0..<hidden {
            for j in 0..<outputs { bias[j] -= center[i]*weights[i*outputs+j] }
        }
        let second = (weights+bias).map(Float.init)
        guard first.allSatisfy(\.isFinite), second.allSatisfy(\.isFinite) else {
            throw StudioError("Nonfinite training result. Check the source motion and units.")
        }
        return Regressor(widths:[width,hidden,outputs],layers:[first,second])
    }
}
