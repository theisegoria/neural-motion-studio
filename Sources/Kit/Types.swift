import Foundation
import simd

public struct StudioError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    /// The shared files use this for text that is not a literal, or is already translated.
    public init(verbatim message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Control: Sendable, Identifiable {
    public let key: String
    public let title: String
    public let range: ClosedRange<Double>
    public let initial: Double
    public let step: Double
    public var id: String { key }
    public init(_ key: String, _ title: String, _ range: ClosedRange<Double>, _ initial: Double, _ step: Double = 0.01) {
        self.key = key
        self.title = title
        self.range = range
        self.initial = initial
        self.step = step
    }
}

public struct Project: Codable, Sendable, Equatable {
    public let format: String
    public let version: Int
    public var name: String
    public var values: [String: Double] {
        didSet { recordJointLayout() }
    }
    public var input: Data?
    public var inputName: String?
    var retarget: RetargetBinding?
    public var trainingHistory: [TrainingRecord]?
    public var mirrorPairs: [MirrorPair]? {
        didSet { recordJointLayout() }
    }
    /// Only present for explicit source slots. Unmarked saved glTF settings
    /// predate the removal of morph-only mesh nodes from the skeleton.
    var rigidJointSlots: Bool?
    var hasJointSlots: Bool {
        values["leftFoot"] != nil || values["rightFoot"] != nil || mirrorPairs?.isEmpty == false
    }

    private mutating func recordJointLayout() {
        rigidJointSlots = hasJointSlots ? true : nil
    }
    public var annotations: [Annotation]?
    /// Nil keeps all ordinary motion. A missing selected tag must never broaden a search.
    public var matchTag: String?
    public var additionalClips: [ClipInput]?
    var primaryClipID: UUID?
    /// The glTF animation of the first clip. Nil reads the first one, as before takes named theirs.
    var inputAnimation: Int?
    /// The origin statement of the first clip. Absent when no origin file sat beside it.
    var inputOrigin: ClipOrigin?
    /// Nil in projects saved before the reading was stored, which add the channel to OFFSET.
    public var bvhOffsets: BVHOffsets?
    var clipTrims: [ClipWindow]?
    public init() {
        format = Studio.identifier
        version = 1
        name = Studio.sample
        values = Dictionary(uniqueKeysWithValues: Engine.controls.map { ($0.key, $0.initial) })
    }

    public subscript(_ key: String) -> Double {
        get { values[key] ?? Engine.controls.first(where: { $0.key == key })?.initial ?? 0 }
        set { values[key] = newValue }
    }

    public static func read(_ data: Data) throws -> Project {
        var project = try HistoryTimeline.decodeDocument(Self.self, from: data, tool: Studio.cli)
        try project.restoreSharedFiles()
        guard project.format == Studio.identifier, project.version == 1 else {
            throw StudioError("This file is for another tool or project version.")
        }
        guard (project.additionalClips?.count ?? 0) < 64, project.additionalClips == nil || project.input != nil else {
            throw StudioError("A project accepts at most 64 clips.")
        }
        guard (project.mirrorPairs?.count ?? 0) <= 128,
              Set(project.mirrorPairs ?? []).count == (project.mirrorPairs?.count ?? 0) else {
            throw StudioError("Invalid mirror map.")
        }
        guard project.marks.count <= 2000, project.marks.allSatisfy({ $0.valid }) else {
            throw StudioError("Invalid frame annotations.")
        }
        if let tag = project.matchTag { project.matchTag = try Annotation.searchName(tag) }
        guard project.values["conditionedFit"].map({ $0 == 0 || $0 == 1 }) ?? true,
              project.values["guideStance"].map({ $0 == 0 || $0 == 1 }) ?? true,
              project.values["steadyFeet"].map({ $0 == 0 || $0 == 1 }) ?? true,
              project.history.count <= 12, project.history.allSatisfy({ $0.valid }),
              Set(project.history.map(\.id)).count == project.history.count,
              project.values.values.allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }) else {
            throw StudioError("Invalid training history or settings.")
        }
        for control in Engine.controls where !control.range.contains(project[control.key]) {
            throw StudioError("Out of range: \(control.title)")
        }
        try project.checkClipSettings()
        _ = try project.retarget?.decode()
        try project.resolveLegacyJointSlots()
        return project
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(sharingFiles())
    }

    /// Takes of one file embed it once. A clip that names its animation and holds no bytes
    /// uses the file of the clip before it.
    private func sharingFiles() -> Project {
        var copy = self
        var previous = input
        for i in (additionalClips ?? []).indices {
            let clip = additionalClips![i]
            if clip.animation != nil, clip.bytes == previous { copy.additionalClips![i].bytes = Data() }
            previous = clip.bytes
        }
        return copy
    }

    private mutating func restoreSharedFiles() throws {
        var previous = input
        for i in (additionalClips ?? []).indices {
            if additionalClips![i].animation != nil, additionalClips![i].bytes.isEmpty {
                guard let previous, !previous.isEmpty else { throw StudioError("A take refers to a missing glTF file.") }
                additionalClips![i].bytes = previous
            }
            previous = additionalClips![i].bytes
        }
    }
}

public struct Vertex: Sendable {
    public var position: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var color: SIMD3<Float>
}

public struct Mesh: Sendable {
    public private(set) var vertices: [Vertex] = []
    public internal(set) var mannequin: MannequinFrame?
    public init() {}
    public mutating func triangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ color: SIMD3<Float>) {
        let n = simd_cross(b-a, c-a)
        let len = simd_length(n)
        guard len.isFinite, len > 0 else { return }
        let normal = n / len
        vertices.append(Vertex(position: a, normal: normal, color: color))
        vertices.append(Vertex(position: b, normal: normal, color: color))
        vertices.append(Vertex(position: c, normal: normal, color: color))
    }

    public mutating func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ color: SIMD3<Float>, width: Float = 0.012) {
        let dir = b - a
        guard simd_length_squared(dir) > 1e-15 else { return }
        let axis = simd_normalize(dir)
        let u = simd_normalize(simd_cross(axis, abs(axis.y) < 0.9 ? SIMD3(0,1,0) : SIMD3(1,0,0))) * (width / 2)
        let v = simd_cross(axis, u)
        let ring = [u,v,-u,-v,u]
        for i in 0..<4 {
            let p = ring[i], q = ring[i+1]
            triangle(a+p,b+p,b+q,color)
            triangle(a+p,b+q,a+q,color)
        }
    }

    // The primary pose, matched joints and path markers use the same sphere
    // at every tick. Keep the seam sample to preserve the original triangles.
    private static let spherePoints: [SIMD3<Float>] = {
        var points = [SIMD3<Float>]()
        for j in 0...8 {
            let y = Float(j) * .pi / 8 - .pi / 2
            for i in 0...12 {
                let x = Float(i) * .pi / 6
                points.append(SIMD3(cos(y)*cos(x),sin(y),cos(y)*sin(x)))
            }
        }
        return points
    }()

    public mutating func sphere(_ center: SIMD3<Float>, radius: Float, color: SIMD3<Float>) {
        let points = Self.spherePoints
        for j in 0..<8 {
            for i in 0..<12 {
                let k = j * 13 + i
                let a = center + points[k] * radius, b = center + points[k+1] * radius
                let c = center + points[k+14] * radius, d = center + points[k+13] * radius
                if j > 0 { triangle(a,b,c,color) }
                if j < 7 { triangle(a,c,d,color) }
            }
        }
    }

    public mutating func box(_ center: SIMD3<Float>, size: SIMD3<Float>, color: SIMD3<Float>,
                             rotation: simd_quatf? = nil) {
        let h = size * 0.5
        var corners: [SIMD3<Float>] = []
        for i in 0..<8 {
            let sign = SIMD3<Float>(i & 1 == 0 ? -1:1, i & 2 == 0 ? -1:1, i & 4 == 0 ? -1:1)
            let offset = sign * h
            corners.append(center + (rotation?.act(offset) ?? offset))
        }
        for (a,b,c,d) in [(0,1,3,2),(4,6,7,5),(0,4,5,1),(2,3,7,6),(0,2,6,4),(1,5,7,3)] {
            triangle(corners[a], corners[b], corners[c], color)
            triangle(corners[c], corners[d], corners[a], color)
        }
    }
}

public struct Preview: Sendable {
    public let mesh: Mesh
    public let metrics: [(String,String)]
    public let curves: [[Float]]
    public let labels: [String]
    public let duration: Double
    public init(mesh: Mesh, metrics: [(String,String)], curves: [[Float]] = [], labels: [String] = [], duration: Double = 4) {
        self.mesh = mesh
        self.metrics = metrics
        self.curves = curves
        self.labels = labels
        self.duration = duration
    }
}
