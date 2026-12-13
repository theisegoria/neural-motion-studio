import Foundation
import CoreML

@main struct CheckMotionModels {
    enum Failure: Error { case arguments, malformedData, predictionError }

    static func main() async throws {
        guard CommandLine.arguments.count == 4 else { throw Failure.arguments }
        for path in CommandLine.arguments[1...2] {
            let runtime = try MotionRuntime(data:Data(contentsOf:URL(fileURLWithPath:path)))
            let sample = try runtime.pose(query:Array(repeating:0,count:27))
            guard sample.count == runtime.jointCount*7, sample.allSatisfy({$0.isFinite}) else { throw Failure.predictionError }
        }
        let dir = URL(fileURLWithPath:CommandLine.arguments[3])
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        for name in ["projector","stepper","decompressor"] {
            let source = dir.appendingPathComponent(name + ".mlmodel")
            let compiled = try await MLModel.compileModel(at:source)
            let model = try MLModel(contentsOf:compiled,configuration:configuration)
            let check = try Data(contentsOf:dir.appendingPathComponent(name + ".json"))
            let arrays = try JSONDecoder().decode([String:[Float]].self,from:check)
            guard let x = arrays["x"], let y = arrays["y"] else { throw Failure.malformedData }
            let input = try MLMultiArray(shape:[NSNumber(value:x.count)],dataType:.float32)
            for i in x.indices { input[i] = NSNumber(value:x[i]) }
            let provider = try MLDictionaryFeatureProvider(dictionary:["x":MLFeatureValue(multiArray:input)])
            let result = try await model.prediction(from:provider)
            guard let out = result.featureValue(for:"y")?.multiArrayValue, out.count == y.count else { throw Failure.predictionError }
            let error = y.indices.map { abs(y[$0]-out[$0].floatValue) }.max() ?? .infinity
            print("\(name) Core ML maximum absolute error \(error)")
            guard error < 1e-4 else { throw Failure.predictionError }
        }
    }
}
