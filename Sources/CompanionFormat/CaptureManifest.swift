import Foundation

/// Identifiers and limits of the `.motioncapture` bundle. See docs/MOTION_CAPTURE.md.
public enum CaptureFormat {
    public static let motion = "io.github.theisegoria.motioncapture"
    public static let motionExtension = "motioncapture"
    /// The newest manifest version this build writes and reads.
    public static let motionVersion = 1
    /// Studio Link's payload cap, applied to the sum of the listed files.
    public static let maximumBundleBytes = 1 << 30
    public static let manifestName = "manifest.json"
    public static let maximumManifestBytes = 1 << 20
    public static let maximumPerformerBytes = 256

    public static func acceptsPerformer(_ label: String) -> Bool {
        label.utf8.count <= maximumPerformerBytes
    }

    public static func checkPerformer(_ label: String) throws {
        guard acceptsPerformer(label) else {
            throw CaptureError("Shorten the performer label to \(maximumPerformerBytes) UTF-8 bytes or fewer.")
        }
    }
}

public struct CaptureError: LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// One Euro filter parameters. Cutoffs are in hertz. `beta` raises the cutoff with speed,
/// in hertz per metre per second for the root and hertz per radian per second for joints.
public struct FilterSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double

    public init(enabled: Bool = false, minCutoff: Double = 3, beta: Double = 0.4, derivativeCutoff: Double = 1) {
        self.enabled = enabled
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    public var valid: Bool {
        [minCutoff, beta, derivativeCutoff].allSatisfy(\.isFinite) && minCutoff > 0 && minCutoff <= 120
            && beta >= 0 && beta <= 100 && derivativeCutoff > 0 && derivativeCutoff <= 120
    }
}

/// The studio block of a motion capture manifest.
public struct MotionStudio: Codable, Equatable, Sendable {
    /// `arkit` (91-joint body tracking) or `vision` (17-joint camera pose).
    public var source: String
    /// Frames per second of `take.bvh`.
    public var frameRate: Double
    /// Frames in `take.bvh`.
    public var frameCount: Int
    /// Number of joints in `take.bvh` and the rig file.
    public var jointCount: Int
    /// Mean `ARBodyAnchor.estimatedScaleFactor` over tracked frames. Stored, never applied.
    public var estimatedScale: Double?
    public var filter: FilterSettings
    /// A free label. Nothing else about the performer is stored.
    public var performer: String
    public var action: String?
    /// `unknown` when rotations were solved from positions alone.
    public var twist: String?
    /// `world`: the rest pose of `take.bvh` has every joint on the world axes.
    public var restAxes: String
    /// `neutral` keeps joints that were never tracked at rest. `dropped` removes them.
    public var untrackedJoints: String
    /// Frames of `take.bvh` in which no body was tracked. They hold the last tracked pose.
    public var untrackedFrames: Int
    /// Clap markers as frame indices of `take.bvh`.
    public var markers: [Int]?
    /// The frames of `raw.bin` that `take.bvh` covers, first and last inclusive.
    public var rawRange: [Int]?
    /// Counts from 1 when a long recording was split into several bundles.
    public var part: Int?

    public init(source: String, frameRate: Double, frameCount: Int, jointCount: Int, estimatedScale: Double? = nil,
                filter: FilterSettings = FilterSettings(), performer: String = "", action: String? = nil,
                twist: String? = nil, restAxes: String = "world", untrackedJoints: String = "neutral",
                untrackedFrames: Int = 0, markers: [Int]? = nil, rawRange: [Int]? = nil, part: Int? = nil) {
        self.source = source
        self.frameRate = frameRate
        self.frameCount = frameCount
        self.jointCount = jointCount
        self.estimatedScale = estimatedScale
        self.filter = filter
        self.performer = performer
        self.action = action
        self.twist = twist
        self.restAxes = restAxes
        self.untrackedJoints = untrackedJoints
        self.untrackedFrames = untrackedFrames
        self.markers = markers
        self.rawRange = rawRange
        self.part = part
    }
}

/// `manifest.json` of a capture bundle. Unknown fields are ignored on reading and stay in the
/// file, because importers copy the manifest bytes instead of rewriting them.
public struct CaptureManifest: Codable, Equatable, Sendable {
    public struct App: Codable, Equatable, Sendable {
        public var name: String
        public var version: String
        public var build: String
        public init(name: String, version: String, build: String) {
            self.name = name
            self.version = version
            self.build = build
        }
    }

    public struct Device: Codable, Equatable, Sendable {
        /// The model identifier, not a marketing name.
        public var model: String
        public var systemVersion: String
        public var capabilities: [String]
        public init(model: String, systemVersion: String, capabilities: [String]) {
            self.model = model
            self.systemVersion = systemVersion
            self.capabilities = capabilities
        }
    }

    public struct Clock: Codable, Equatable, Sendable {
        public var source: String
        public var unit: String
        public init(source: String, unit: String) {
            self.source = source
            self.unit = unit
        }
    }

    public struct File: Codable, Equatable, Sendable {
        public var path: String
        public var role: String
        public var bytes: Int
        /// Lowercase hexadecimal SHA-256 of the file.
        public var sha256: String
        public init(path: String, role: String, bytes: Int, sha256: String) {
            self.path = path
            self.role = role
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    public var format: String
    public var formatVersion: Int
    public var captureId: String
    /// RFC 3339, device clock, UTC.
    public var createdAt: String
    public var app: App
    public var device: Device
    public var clock: Clock
    public var files: [File]
    public var notes: String?
    public var studio: MotionStudio

    public init(captureId: UUID, createdAt: Date, app: App, device: Device, clock: Clock, notes: String? = nil,
                studio: MotionStudio) {
        format = CaptureFormat.motion
        formatVersion = CaptureFormat.motionVersion
        self.captureId = captureId.uuidString
        self.createdAt = Self.timestamp(createdAt)
        self.app = app
        self.device = device
        self.clock = clock
        files = []
        self.notes = notes
        self.studio = studio
    }

    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    public var created: Date? {
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: createdAt) { return date }
        }
        return nil
    }

    public func file(role: String) -> File? { files.first { $0.role == role } }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Field checks that need no file access.
    public func validate() throws {
        guard format == CaptureFormat.motion else {
            throw CaptureError("This bundle has format \(format), not \(CaptureFormat.motion).")
        }
        guard UUID(uuidString: captureId) != nil, created != nil else {
            throw CaptureError("The manifest needs a UUID captureId and an RFC 3339 createdAt.")
        }
        guard !files.isEmpty, files.count <= 64,
              Set(files.map { $0.path.lowercased() }).count == files.count,
              Set(files.map(\.role)).count == files.count else {
            throw CaptureError("The manifest must list 1 to 64 distinct files with unique roles.")
        }
        var total = 0
        for file in files {
            guard Self.safe(file.path), !file.role.isEmpty, file.role.utf8.count <= 64, file.bytes >= 0,
                  file.sha256.utf8.count == 64,
                  file.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw CaptureError("Invalid manifest entry for \(file.path).")
            }
            guard file.bytes <= CaptureFormat.maximumBundleBytes - total else {
                throw CaptureError("The bundle is larger than 1 GiB.")
            }
            total += file.bytes
        }
        if let range = studio.rawRange {
            guard range.count == 2, range[0] >= 0, range[1] > range[0] else {
                throw CaptureError("The capture trim must name a first and last raw frame.")
            }
        }
        try CaptureFormat.checkPerformer(studio.performer)
        guard ["arkit", "vision"].contains(studio.source), (1...240).contains(studio.frameRate),
              (2...72_000).contains(studio.frameCount), (3...256).contains(studio.jointCount),
              (0...studio.frameCount).contains(studio.untrackedFrames),
              studio.markers?.allSatisfy({ (0..<studio.frameCount).contains($0) }) ?? true,
              studio.filter.valid, (notes?.utf8.count ?? 0) <= 4096,
              studio.estimatedScale.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw CaptureError("Invalid studio block in the manifest.")
        }
    }

    /// Payload files sit directly in the bundle folder.
    static func safe(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 128 && !path.hasPrefix(".") && path.lowercased() != CaptureFormat.manifestName
            && !path.contains("/") && !path.contains("\\") && !path.utf8.contains(0)
    }
}
