import CryptoKit
import Foundation

/// A verified capture bundle on disk: a folder with `manifest.json` and the files it lists.
public struct CaptureBundle: Sendable {
    public enum Source: Sendable {
        case data(Data)
        case file(URL)
    }

    public struct Payload: Sendable {
        public var path: String
        public var role: String
        public var source: Source
        public init(path: String, role: String, source: Source) {
            self.path = path
            self.role = role
            self.source = source
        }
    }

    public let url: URL
    public let manifest: CaptureManifest
    /// The exact bytes of `manifest.json`.
    public let manifestData: Data

    public var totalBytes: Int { manifest.files.reduce(manifestData.count) { $0 + $1.bytes } }

    /// Reads and fully verifies a bundle: version, fields, sizes and SHA-256 of every listed file.
    /// Files that the manifest does not list are ignored.
    public static func open(_ url: URL, maximumVersion: Int = CaptureFormat.motionVersion) throws -> CaptureBundle {
        let bundle = try read(url, maximumVersion: maximumVersion)
        for file in bundle.manifest.files {
            let measured = try digest(regularFile(url.appendingPathComponent(file.path), name: file.path))
            guard measured.bytes == file.bytes else {
                throw CaptureError("Size mismatch for \(file.path): the manifest says \(file.bytes) bytes, the file has \(measured.bytes).")
            }
            guard measured.sha256 == file.sha256 else {
                throw CaptureError("Hash mismatch for \(file.path): the file does not match the SHA-256 in the manifest.")
            }
        }
        return bundle
    }

    /// Reads the manifest and checks its fields without hashing the payload.
    public static func read(_ url: URL, maximumVersion: Int = CaptureFormat.motionVersion) throws -> CaptureBundle {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CaptureError("A capture bundle is a folder with a manifest.json.")
        }
        let file = try regularFile(url.appendingPathComponent(CaptureFormat.manifestName), name: CaptureFormat.manifestName)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = (attributes[.size] as? NSNumber)?.intValue, size <= CaptureFormat.maximumManifestBytes else {
            throw CaptureError("The manifest is larger than 1 MiB.")
        }
        let data = try Data(contentsOf: file)
        struct Header: Decodable {
            let format: String
            let formatVersion: Int
        }
        let header: Header
        do { header = try JSONDecoder().decode(Header.self, from: data) } catch {
            throw CaptureError("manifest.json is not a capture manifest.")
        }
        guard header.format == CaptureFormat.motion else {
            throw CaptureError("This bundle has format \(header.format), not \(CaptureFormat.motion).")
        }
        guard header.formatVersion >= 1, header.formatVersion <= maximumVersion else {
            throw CaptureError("This bundle uses format version \(header.formatVersion). This importer reads up to version \(maximumVersion).")
        }
        let manifest: CaptureManifest
        do { manifest = try JSONDecoder().decode(CaptureManifest.self, from: data) } catch {
            throw CaptureError("manifest.json is missing required fields: \(error.localizedDescription)")
        }
        try manifest.validate()
        return CaptureBundle(url: url, manifest: manifest, manifestData: data)
    }

    public func url(role: String) throws -> URL {
        guard let file = manifest.file(role: role) else { throw CaptureError("The bundle has no file with role \(role).") }
        return url.appendingPathComponent(file.path)
    }

    /// The bytes of the file with this role, checked against the manifest again as they are read.
    public func data(role: String) throws -> Data {
        guard let file = manifest.file(role: role) else { throw CaptureError("The bundle has no file with role \(role).") }
        let data = try Data(contentsOf: url.appendingPathComponent(file.path), options: .mappedIfSafe)
        guard data.count == file.bytes, Self.hex(SHA256.hash(data: data)) == file.sha256 else {
            throw CaptureError("Hash mismatch for \(file.path): the file does not match the SHA-256 in the manifest.")
        }
        return data
    }

    /// Writes a new bundle. The folder is built beside the destination and moved into place,
    /// so a failure leaves nothing behind. `manifest.files` is filled from the payloads.
    @discardableResult
    public static func write(_ manifest: CaptureManifest, payloads: [Payload], to url: URL,
                             protect: Bool = false) throws -> CaptureBundle {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { throw CaptureError("\(url.lastPathComponent) already exists.") }
        let staging = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            var listed = manifest
            listed.files = []
            let options: Data.WritingOptions = protect ? [.atomic, .completeFileProtection] : [.atomic]
            for payload in payloads {
                guard CaptureManifest.safe(payload.path) else { throw CaptureError("Invalid payload name \(payload.path).") }
                let target = staging.appendingPathComponent(payload.path)
                switch payload.source {
                case .data(let data): try data.write(to: target, options: options)
                case .file(let source): try fm.copyItem(at: source, to: target)
                }
                let measured = try digest(target)
                listed.files.append(.init(path: payload.path, role: payload.role, bytes: measured.bytes, sha256: measured.sha256))
            }
            try listed.validate()
            let data = try listed.encoded()
            // The reader bounds the complete JSON document, including payload
            // metadata and any escaping in free text. Check it before publication.
            guard data.count <= CaptureFormat.maximumManifestBytes else {
                throw CaptureError("The take description exceeds 1 MiB. Shorten the action or other labels and save again.")
            }
            try data.write(to: staging.appendingPathComponent(CaptureFormat.manifestName), options: options)
            if protect { try protectTree(staging) }
            try fm.moveItem(at: staging, to: url)
            return CaptureBundle(url: url, manifest: listed, manifestData: data)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Copies the manifest and the listed files to a new folder and verifies the copy.
    @discardableResult
    public func copy(to destination: URL) throws -> CaptureBundle {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw CaptureError("\(destination.lastPathComponent) already exists.")
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try manifestData.write(to: staging.appendingPathComponent(CaptureFormat.manifestName), options: .atomic)
            for file in manifest.files {
                try fm.copyItem(at: Self.regularFile(url.appendingPathComponent(file.path), name: file.path),
                                to: staging.appendingPathComponent(file.path))
            }
            _ = try Self.open(staging)
            try fm.moveItem(at: staging, to: destination)
            return CaptureBundle(url: destination, manifest: manifest, manifestData: manifestData)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    public static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a file through SHA-256 so a 1 GiB payload is never held in memory.
    static func digest(_ url: URL) throws -> (bytes: Int, sha256: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256(), count = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
            count += chunk.count
            guard count <= CaptureFormat.maximumBundleBytes else { throw CaptureError("The bundle is larger than 1 GiB.") }
        }
        return (count, hex(hash.finalize()))
    }

    /// Payload files must be regular files, never links or folders.
    private static func regularFile(_ url: URL, name: String) throws -> URL {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard let values else { throw CaptureError("The bundle is missing \(name).") }
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CaptureError("\(name) is not a regular file.")
        }
        return url
    }

    private static func protectTree(_ folder: URL) throws {
        #if os(iOS)
        let fm = FileManager.default
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
        for name in try fm.contentsOfDirectory(atPath: folder.path) {
            try fm.setAttributes([.protectionKey: FileProtectionType.complete],
                                 ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        #endif
    }
}
