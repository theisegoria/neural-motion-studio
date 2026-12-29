import Darwin
import Foundation

/// `train --out`. A model on disk took its time to train, so it is replaced only on request, and the answer comes
/// before the training instead of after it.
enum ModelOutput {
    /// Trains into a file beside `target`, then gives it its name in one step. Returns the name it got.
    static func write(to target: URL, source: URL, force: Bool, _ make: (URL) throws -> Void) throws -> String {
        let fm = FileManager.default
        // Replace what a link points to, as before, and not the link.
        let target = force ? target.resolvingSymlinksInPath() : target
        var item = stat(), folder: ObjCBool = false
        let parent = target.deletingLastPathComponent()
        guard fm.fileExists(atPath:parent.path,isDirectory:&folder), folder.boolValue else {
            throw StudioError(verbatim:"There is no folder \(parent.path).")
        }
        if lstat(target.path,&item) == 0 {
            guard force else {
                throw StudioError(verbatim:"\(target.lastPathComponent) already exists. Choose another name, or add --force to replace it.")
            }
            guard item.st_mode & S_IFMT == S_IFREG else { throw StudioError(verbatim:"\(target.lastPathComponent) is not a file.") }
            var project = stat()
            guard stat(source.path,&project) != 0 || project.st_dev != item.st_dev || project.st_ino != item.st_ino else {
                throw StudioError(verbatim:"This is the project itself. Choose another name for the model.")
            }
        }
        let part = parent.appendingPathComponent("." + UUID().uuidString + "." + target.pathExtension)
        defer { unlink(part.path) }
        try make(part)
        if force {
            guard rename(part.path,target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            return target.lastPathComponent
        }
        if try claim(part,target) { return target.lastPathComponent }
        // Someone else took the name during the training. The model keeps a free one.
        for i in 2...999 {
            let other = parent.appendingPathComponent(target.deletingPathExtension().lastPathComponent + "-\(i)")
                .appendingPathExtension(target.pathExtension)
            if try claim(part,other) {
                return "\(other.lastPathComponent), because \(target.lastPathComponent) appeared during the training"
            }
        }
        throw StudioError(verbatim:"\(target.lastPathComponent) appeared during the training.")
    }

    /// False if the name is taken.
    private static func claim(_ part: URL,_ name: URL) throws -> Bool {
        if renamex_np(part.path,name.path,UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        // Some network volumes can't do this in one step.
        guard errno == ENOTSUP else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        var item = stat()
        guard lstat(name.path,&item) != 0 else { return false }
        try FileManager.default.moveItem(at:part,to:name)
        return true
    }
}
