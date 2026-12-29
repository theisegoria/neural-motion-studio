import Foundation

/// Reads what `Data.integer`, `floats` and `network` wrote.
struct PayloadReader {
    private var rest: Data
    init(_ data: Data) { rest = data }
    static let damaged = StudioError(verbatim:"This trained model can't be read.")

    mutating func integer() throws -> Int {
        guard rest.count >= 4 else { throw Self.damaged }
        defer { rest = rest.dropFirst(4) }
        return rest.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
    }
    mutating func floats(_ count: Int) throws -> [Float] {
        guard count >= 0, count <= rest.count/4 else { throw Self.damaged }
        defer { rest = rest.dropFirst(count*4) }
        var values = [Float](repeating:0,count:count)
        _ = values.withUnsafeMutableBytes { rest.copyBytes(to:$0,count:count*4) }
        guard values.allSatisfy(\.isFinite) else { throw Self.damaged }
        return values
    }
    mutating func double() throws -> Double {
        let low = try UInt64(integer()), high = try UInt64(integer())
        return Double(bitPattern:high << 32 | low)
    }
    mutating func network(from inputs: Int, to outputs: Int) throws -> Regressor {
        let count = try integer()
        guard (1...8).contains(count) else { throw Self.damaged }
        let widths = try (0...count).map { _ in try integer() }
        guard widths.allSatisfy({ (1...4096).contains($0) }), widths.first == inputs, widths.last == outputs else { throw Self.damaged }
        return Regressor(widths:widths,layers:try (0..<count).map { try floats((widths[$0]+1)*widths[$0+1]) })
    }
    func finish() throws { guard rest.isEmpty else { throw Self.damaged } }
}

extension Data {
    mutating func double(_ value: Double) {
        integer(Int(value.bitPattern & 0xffff_ffff)); integer(Int(value.bitPattern >> 32))
    }
}
