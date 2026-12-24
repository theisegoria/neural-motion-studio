import Foundation
import CoreML

@main struct CheckMotionModels {
    enum Failure: Error { case arguments, malformedData, predictionError }

    static func main() async throws {
        guard CommandLine.arguments.count == 4 else { throw Failure.arguments }
        for (index, path) in CommandLine.arguments[1...2].enumerated() {
            let runtime = try MotionRuntime(data:Data(contentsOf:URL(fileURLWithPath:path)))
            let sample = try runtime.pose(query:Array(repeating:0,count:27))
            guard runtime.learned == (index == 1), sample.count == runtime.jointCount*7, sample.allSatisfy({$0.isFinite}) else { throw Failure.predictionError }
        }
        let dir = URL(fileURLWithPath:CommandLine.arguments[3])
        let vectors = try JSONDecoder().decode([String: [[String: [Float]]]].self,
            from: Data(contentsOf: dir.appendingPathComponent("motion-vectors.json")))
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        for name in ["projector","stepper","decompressor"] {
            let source = dir.appendingPathComponent(name + ".mlmodel")
            let compiled = try await MLModel.compileModel(at:source)
            defer { try? FileManager.default.removeItem(at:compiled) }
            let model = try MLModel(contentsOf:compiled,configuration:configuration)
            let check = try Data(contentsOf:dir.appendingPathComponent(name + ".json"))
            let arrays = try JSONDecoder().decode([String:[Float]].self,from:check)
            guard let real = vectors[name], !real.isEmpty else { throw Failure.malformedData }
            var worst: Float = 0
            for probe in [arrays] + real {
                guard let x = probe["x"], let y = probe["y"], !y.isEmpty,
                      x.allSatisfy(\.isFinite), y.allSatisfy(\.isFinite) else { throw Failure.malformedData }
                let input = try MLMultiArray(shape:[NSNumber(value:x.count)],dataType:.float32)
                for i in x.indices { input[i] = NSNumber(value:x[i]) }
                let provider = try MLDictionaryFeatureProvider(dictionary:["x":MLFeatureValue(multiArray:input)])
                let result = try await model.prediction(from:provider)
                guard let out = result.featureValue(for:"y")?.multiArrayValue, out.count == y.count else { throw Failure.predictionError }
                for i in y.indices {
                    let error = abs(y[i] - out[i].floatValue)
                    guard error.isFinite else { throw Failure.predictionError }
                    worst = max(worst,error)
                }
            }
            print("\(name) Core ML CPU maximum absolute error \(worst) on \(real.count + 1) vectors")
            guard worst < 1e-4 else { throw Failure.predictionError }
        }
    }
}
