import CompanionFormat
import CompanionLink
import Foundation

/// The file list a bundle is sent with over the local link: the manifest first, then every file it names.
public enum LinkFiles {
    /// Verifies the bundle and lists what goes over the wire.
    public static func list(_ url: URL) throws -> (captureId: String, files: [LinkFile]) {
        let bundle = try CaptureBundle.open(url)
        let manifest = LinkFile(path: CaptureFormat.manifestName, bytes: Int64(bundle.manifestData.count),
                                sha256: CaptureBundle.sha256(bundle.manifestData))
        return (bundle.manifest.captureId,
                [manifest] + bundle.manifest.files.map { LinkFile(path: $0.path, bytes: Int64($0.bytes), sha256: $0.sha256) })
    }
}
