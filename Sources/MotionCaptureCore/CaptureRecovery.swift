import CompanionFormat
import CryptoKit
import Foundation
import simd

/// A finished take that could not be published to the library. The recovery
/// directory is private to the phone. This is not a new interchange format.
public struct PendingTake: Sendable {
    public let id: UUID
    public let recording: CapturePipeline.Recording
    public private(set) var options: MotionCapture.Options
    /// Keep a correction editable until publication succeeds, even if a retry
    /// fails after the replacement itself has passed the byte limit.
    public let allowsLabelRepair: Bool
    public let date: Date
    public let movie: URL?
    public let expectedMovie: Bool

    public init(id: UUID = UUID(), recording: CapturePipeline.Recording, options: MotionCapture.Options,
                movie: URL?, date: Date, expectedMovie: Bool = false) {
        self.id = id
        self.recording = recording
        self.options = options
        allowsLabelRepair = !CaptureFormat.acceptsPerformer(options.performer)
        self.movie = movie
        self.date = date
        self.expectedMovie = expectedMovie || movie != nil
    }

    /// A previous version could archive a label that the library cannot publish.
    /// All other metadata, including valid labels, belongs to the original take.
    public func repairingLabel(_ replacement: String) throws -> PendingTake {
        guard allowsLabelRepair else { return self }
        try CaptureFormat.checkPerformer(replacement)
        var corrected = self
        corrected.options.performer = replacement
        return corrected
    }
}

public extension PendingTake {
    struct Pose: Sendable {
        public let frame: Int
        public let joints: [SIMD2<Float>]
        public let parents: [Int]
    }

    /// Three tracked samples for identification. Do not feed a tracking gap
    /// or a malformed skeleton to the drawing code while recovering a take.
    var previewPoses: [Pose] {
        let raw = recording.raw
        let parents: [Int]
        switch raw.source {
        case .arkit:
            guard let skeleton = recording.skeleton, (try? skeleton.validate()) != nil else { return [] }
            parents = skeleton.parents
        case .vision:
            parents = VisionBody.parents
        }
        guard parents.count == raw.jointCount,
              let first = raw.frames.firstIndex(where: { $0.flags.contains(.bodyTracked) }),
              let last = raw.frames.lastIndex(where: { $0.flags.contains(.bodyTracked) }) else { return [] }
        let middle = (first + last)/2
        let centre = (first...last).lazy.filter { raw.frames[$0].flags.contains(.bodyTracked) }
            .min { abs($0 - middle) < abs($1 - middle) } ?? first
        return [first, centre, last].enumerated().compactMap { i, index in
            let frame = raw.frames[index]
            guard frame.local.count == parents.count else { return nil }
            let transforms = MotionSkeleton.model(frame.local, parents:parents)
            let joints = transforms.map {
                let point = $0.position
                return SIMD2(i == 1 ? point.z : -point.x, point.y)
            }
            guard joints.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
            return Pose(frame:index,joints:joints,parents:parents)
        }
    }
}

public struct CaptureRecovery: Sendable {
    public enum Coverage: Equatable, Sendable {
        case none, motion, complete
    }

    /// Never encode external file paths. The recovery reader can only open
    /// the three fixed files inside its own directory.
    private struct Header: Codable {
        let version: Int
        let id: UUID
        let date: Date
        let frameRate: Double
        let filter: FilterSettings
        let performer: String
        let dropUntracked: Bool
        let skeleton: MotionSkeleton?
        let estimatedScale: Double?
        let captureRate: Double
        let rawSHA256: String
        let expectedMovie: Bool
        var movieSHA256: String?
    }

    public let folder: URL
    public let protect: Bool

    public init(folder: URL, protect: Bool) {
        self.folder = folder
        self.protect = protect
    }

    private var staging: URL { folder.appendingPathComponent("writing", isDirectory: true) }
    private var committed: URL { folder.appendingPathComponent("pending", isDirectory: true) }
    private static let maxRawBytes = 512 * 1024 * 1024

    /// Distinguish absence from a locked or unreadable directory.
    private func exists(_ url: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func requireDirectory(_ url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw CaptureError("The recovery folder is unavailable.")
        }
    }

    private static func requireFile(_ url: URL, limit: Int) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let bytes = attrs[.size] as? NSNumber, (1...limit).contains(bytes.intValue) else {
            throw CaptureError("The recovery file \(url.lastPathComponent) has an unexpected type or size.")
        }
    }

    private func secure(_ url: URL) throws {
        #if os(iOS)
        if protect {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
        #endif
    }

    static func movieHash(_ url: URL) throws -> String {
        // The failed save can be due to the movie alone exceeding the bundle cap.
        try requireFile(url, limit: Int.max)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Called at launch before recording starts. Never present a partial write as a take.
    public func hasPendingTake() throws -> Bool {
        guard try exists(folder) else { return false }
        try requireDirectory(folder)
        if try exists(committed) { return true }
        guard try exists(staging) else { return false }
        try requireDirectory(staging)
        // The atomic header is the last step of staging. If the app exited
        // before the rename, keep the take for full validation in restore().
        if try exists(staging.appendingPathComponent("take.json")) {
            try FileManager.default.moveItem(at: staging, to: committed)
            return true
        }
        try FileManager.default.removeItem(at: staging)
        return false
    }

    /// A single writer serializes saves, retries and discard. Publish only a
    /// complete directory. A movie failure must not prevent motion recovery.
    public func preserve(_ take: PendingTake) throws -> Coverage {
        let fm = FileManager.default
        if try !exists(folder) { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try requireDirectory(folder)
        try secure(folder)
        var privateFolder = folder
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try privateFolder.setResourceValues(flags)
        guard try !exists(committed) else { throw CaptureError("An earlier unsaved take still needs attention.") }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try secure(staging)
        let options: Data.WritingOptions = protect ? [.atomic, .completeFileProtection] : .atomic
        let raw = try take.recording.raw.encoded()
        guard raw.count <= Self.maxRawBytes else { throw CaptureError("The recording is too large for recovery.") }
        try raw.write(to: staging.appendingPathComponent("raw.bin"), options: options)
        var meta = Header(version: 1, id: take.id, date: take.date, frameRate: take.options.frameRate,
                          filter: take.options.filter, performer: take.options.performer,
                          dropUntracked: take.options.dropUntracked, skeleton: take.recording.skeleton,
                          estimatedScale: take.recording.estimatedScale, captureRate: take.recording.captureRate,
                          rawSHA256: CaptureBundle.sha256(raw), expectedMovie: take.expectedMovie, movieSHA256: nil)
        func writeHeader(in directory: URL) throws {
            let data = try JSONEncoder().encode(meta)
            guard data.count <= CaptureFormat.maximumManifestBytes else { throw CaptureError("The recovery details are too large.") }
            try data.write(to: directory.appendingPathComponent("take.json"), options: options)
        }
        // Make motion recoverable before a potentially lengthy movie copy.
        // The first header never authorizes playback of a partial movie.
        try writeHeader(in: staging)
        try fm.moveItem(at: staging, to: committed)
        guard let source = take.movie else { return take.expectedMovie ? .motion : .complete }
        let movie = committed.appendingPathComponent("reference.mov")
        do {
            try Self.requireFile(source, limit: Int.max)
            try fm.copyItem(at: source, to: movie)
            try secure(movie)
            meta.movieSHA256 = try Self.movieHash(movie)
            try writeHeader(in: committed)
            return .complete
        } catch {
            try? fm.removeItem(at: movie)
            return .motion
        }
    }

    public func restore() throws -> PendingTake {
        try requireDirectory(folder)
        try requireDirectory(committed)
        let headerURL = committed.appendingPathComponent("take.json")
        try Self.requireFile(headerURL, limit: CaptureFormat.maximumManifestBytes)
        let meta = try JSONDecoder().decode(Header.self, from: Data(contentsOf: headerURL))
        guard meta.version == 1, [30.0, 60.0].contains(meta.frameRate), meta.filter.valid,
              meta.captureRate.isFinite, meta.captureRate > 0, meta.date.timeIntervalSince1970.isFinite else {
            throw CaptureError("The saved recovery details are not supported.")
        }
        let rawURL = committed.appendingPathComponent("raw.bin")
        try Self.requireFile(rawURL, limit: Self.maxRawBytes)
        let data = try Data(contentsOf: rawURL, options: .mappedIfSafe)
        guard CaptureBundle.sha256(data) == meta.rawSHA256 else { throw CaptureError("The recovery motion checksum failed.") }
        let index = try RawTake.index(data)
        guard index.timestamps.count >= 2, index.flags.contains(where: { $0.contains(.bodyTracked) }),
              index.source == .arkit ? meta.skeleton?.names.count == index.jointCount : index.jointCount == VisionBody.names.count
        else { throw CaptureError("The recovery motion and skeleton do not match.") }
        try meta.skeleton?.validate()
        let raw = try RawTake(data: data)
        let recording = CapturePipeline.Recording(raw: raw, skeleton: meta.skeleton, estimatedScale: meta.estimatedScale,
                                                  captureRate: meta.captureRate)
        let options = MotionCapture.Options(frameRate: meta.frameRate, filter: meta.filter, performer: meta.performer,
                                            dropUntracked: meta.dropUntracked)
        let video = committed.appendingPathComponent("reference.mov")
        let movie: URL?
        if let hash = meta.movieSHA256, hash == (try? Self.movieHash(video)) { movie = video } else { movie = nil }
        return PendingTake(id: meta.id, recording: recording, options: options, movie: movie, date: meta.date,
                           expectedMovie: meta.expectedMovie)
    }

    /// Remove only our own recovery copy, after a successful save or explicit discard.
    public func clear() throws {
        guard try exists(folder) else { return }
        try requireDirectory(folder)
        for item in [staging, committed] where try exists(item) { try FileManager.default.removeItem(at: item) }
    }
}
