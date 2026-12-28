import Foundation

/// A project stores the most recent twelve starts, including interrupted runs.
/// The settings snapshot excludes imported source bytes and previous history.
public struct TrainingRecord: Codable, Identifiable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case interrupted = "Interrupted"
        case cancelled = "Cancelled"
        case completed = "Completed"
        case failed = "Run failed"
    }
    public let id: UUID
    public let number: Int
    public let started: Date
    public let settings: Data
    public var samples: [Measurement]
    public var report: [String:Double]
    public var state: Status
    public var fraction: Double

    public init(project: Project) throws {
        id = UUID()
        number = (project.history.first?.number ?? 0) + 1
        started = Date()
        settings = try project.trainingSnapshot()
        samples = []
        report = [:]
        state = .interrupted
        fraction = 0
    }

    public func metricsJSONL() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var data = Data()
        for sample in samples {
            data.append(try encoder.encode(sample))
            data.append(10)
        }
        return data
    }

    public var valid: Bool {
        (0...1).contains(fraction) && number > 0 && number < 1_000_000_000 &&
        samples.count <= 1024 && Set(samples.map(\.id)).count == samples.count &&
        settings.count < 8*1024*1024 && report.count <= 1024
    }
}

extension Project {
    public var history: [TrainingRecord] { trainingHistory ?? [] }

    public mutating func record(_ item: TrainingRecord) {
        var saved = history
        saved.removeAll { $0.id == item.id }
        saved.insert(item,at:0)
        trainingHistory = Array(saved.prefix(12))
    }

    public func trainingSnapshot() throws -> Data {
        var source = self
        source.input = nil; source.inputName = nil; source.name = ""
        source.trainingHistory = nil
        source.additionalClips = nil
        source.inputAnimation = nil
        source.inputOrigin = nil
        source.bvhOffsets = nil
        return try source.encoded()
    }

    public func restoring(_ item: TrainingRecord) throws -> Project {
        var source = try Project.read(item.settings)
        guard source.input == nil, source.trainingHistory == nil else {
            throw StudioError("Invalid run settings.")
        }
        source.input = input; source.inputName = inputName; source.name = name
        source.trainingHistory = trainingHistory
        source.additionalClips = additionalClips
        source.inputAnimation = inputAnimation
        source.inputOrigin = inputOrigin
        source.bvhOffsets = bvhOffsets
        try source.resolveLegacyJointSlots()
        return source
    }

    public var withoutHistory: Project {
        var copy = self
        copy.trainingHistory = nil
        return copy
    }
}
