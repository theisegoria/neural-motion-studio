import CompanionFormat
import Foundation

/// The takes on this phone: a folder of `.motioncapture` bundles.
public struct TakeStore: Sendable {
    public struct Entry: Identifiable, Equatable, Hashable, Sendable {
        public var url: URL
        public var manifest: CaptureManifest
        public var bytes: Int
        public var id: String { url.lastPathComponent }
        public var seconds: Double {
            manifest.studio.frameRate > 0 ? Double(max(0, manifest.studio.frameCount - 1)) / manifest.studio.frameRate : 0
        }
        public var hasVideo: Bool { manifest.file(role: "video") != nil }
        public func hash(into hasher: inout Hasher) { hasher.combine(url) }
    }

    public let folder: URL
    /// Store files with complete file protection. Off in tests on a Mac.
    public var protect: Bool

    public init(folder: URL, protect: Bool) {
        self.folder = folder
        self.protect = protect
    }

    /// Newest first. A folder that is not a readable bundle is left out.
    public func entries() -> [Entry] {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return found.filter { $0.pathExtension == CaptureFormat.motionExtension }.compactMap { url -> Entry? in
            guard let bundle = try? CaptureBundle.read(url) else { return nil }
            return Entry(url: url, manifest: bundle.manifest, bytes: bundle.totalBytes)
        }.sorted {
            let a = $0.manifest.created ?? .distantPast, b = $1.manifest.created ?? .distantPast
            return a == b ? $0.id < $1.id : a > b
        }
    }

    public func bytes() -> Int { entries().reduce(0) { $0 + $1.bytes } }

    private static func name(_ date: Date, id: UUID, part: Int?) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = part.map { "-part\($0)" } ?? ""
        return "take-\(formatter.string(from: date))-\(id.uuidString.prefix(8).lowercased())\(suffix).\(CaptureFormat.motionExtension)"
    }

    /// Writes a recording. A take too long for one BVH file becomes several bundles, each with
    /// its own raw frames and its part number. The video, if any, goes with the first part.
    @discardableResult
    public func save(_ recording: CapturePipeline.Recording, options: MotionCapture.Options, app: CaptureManifest.App,
                     device: CaptureManifest.Device, video: URL? = nil, now: Date = Date()) throws -> [Entry] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let raw = recording.raw
        let joints = raw.source == .vision ? VisionBody.names.count : max(1, (recording.skeleton?.names.count ?? raw.jointCount) - 1)
        let parts = MotionCapture.parts(frameCount: raw.frames.count, jointCount: joints, frameRate: options.frameRate,
                                        captureRate: recording.captureRate)
        var written = [Entry]()
        do {
            for (index, range) in parts.enumerated() {
                let piece = parts.count == 1 ? raw : RawTake(source: raw.source, jointCount: raw.jointCount, frames: Array(raw.frames[range]))
                // A part in which the body was never seen holds nothing to write.
                guard piece.frames.contains(where: { $0.flags.contains(.bodyTracked) }) else { continue }
                var partOptions = options
                partOptions.range = nil
                partOptions.estimatedScale = options.estimatedScale ?? recording.estimatedScale
                partOptions.part = parts.count == 1 ? nil : index + 1
                let id = UUID(), url = folder.appendingPathComponent(Self.name(now, id: id, part: partOptions.part))
                let bundle = try MotionCapture.write(raw: piece, rawData: piece.encoded(), skeleton: recording.skeleton,
                                                     options: partOptions, captureId: id, createdAt: now, app: app, device: device,
                                                     video: index == 0 ? video : nil, to: url, protect: protect)
                written.append(Entry(url: url, manifest: bundle.manifest, bytes: bundle.totalBytes))
            }
        } catch {
            for entry in written { try? FileManager.default.removeItem(at: entry.url) }
            throw error
        }
        guard !written.isEmpty else { throw CaptureError("The take holds no frame with a tracked body.") }
        return written
    }

    /// The raw frames and skeleton of a take, for review.
    public func load(_ entry: Entry) throws -> (raw: RawTake, skeleton: MotionSkeleton?) {
        let bundle = try CaptureBundle.open(entry.url)
        let raw = try RawTake(data: bundle.data(role: "raw"))
        let skeleton = raw.source == .arkit ? try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")) : nil
        return (raw, skeleton)
    }

    /// Writes the take again from its raw frames with a new trim, filter or label. The raw
    /// frames, the capture ID, the date and the video stay as they were.
    @discardableResult
    public func rewrite(_ entry: Entry, options: MotionCapture.Options) throws -> Entry {
        let bundle = try CaptureBundle.open(entry.url)
        let rawData = try bundle.data(role: "raw")
        let raw = try RawTake(data: rawData)
        let skeleton = raw.source == .arkit ? try JSONDecoder().decode(MotionSkeleton.self, from: bundle.data(role: "skeleton")) : nil
        guard let id = UUID(uuidString: bundle.manifest.captureId), let created = bundle.manifest.created else {
            throw CaptureError("The take's manifest has no usable ID or date.")
        }
        var next = options
        next.part = bundle.manifest.studio.part
        next.estimatedScale = options.estimatedScale ?? bundle.manifest.studio.estimatedScale
        let video = bundle.manifest.file(role: "video") == nil ? nil : try bundle.url(role: "video")
        let staged = folder.appendingPathComponent(".\(UUID().uuidString).\(CaptureFormat.motionExtension)", isDirectory: true)
        let fm = FileManager.default
        do {
            let written = try MotionCapture.write(raw: raw, rawData: rawData, skeleton: skeleton, options: next, captureId: id,
                                                  createdAt: created, app: bundle.manifest.app, device: bundle.manifest.device,
                                                  video: video, to: staged, protect: protect)
            _ = try fm.replaceItemAt(entry.url, withItemAt: staged)
            return Entry(url: entry.url, manifest: written.manifest, bytes: written.totalBytes)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    public func delete(_ entry: Entry) throws {
        try FileManager.default.removeItem(at: entry.url)
    }

    /// Removes every take and anything a failed write left behind.
    public func deleteAll() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return }
        for url in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) { try fm.removeItem(at: url) }
    }
}
