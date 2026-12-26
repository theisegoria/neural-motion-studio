import ARKit
import CompanionFormat
import CompanionLink
import Foundation
import MotionCaptureCore
import Observation
import UIKit

/// The capture options the performer chooses, kept between launches.
struct CaptureSettings: Equatable {
    var referenceVideo = false
    var frameRate = 60.0
    var filterEnabled = false
    var filterMinCutoff = FilterSettings().minCutoff
    var filterBeta = FilterSettings().beta
    var forceVision = false
    var dropUntracked = false
    var performer = ""
    var livePreview = false

    var filter: FilterSettings {
        var settings = FilterSettings(enabled: filterEnabled, minCutoff: filterMinCutoff, beta: filterBeta)
        if !settings.valid { settings = FilterSettings(enabled: filterEnabled) }
        return settings
    }

    private static let prefix = "capture."

    static func load(_ defaults: UserDefaults) -> CaptureSettings {
        var settings = CaptureSettings()
        func value<T>(_ key: String) -> T? { defaults.object(forKey: prefix + key) as? T }
        settings.referenceVideo = value("referenceVideo") ?? settings.referenceVideo
        settings.frameRate = [30.0, 60.0].contains(value("frameRate") ?? 0) ? value("frameRate") ?? 60 : 60
        settings.filterEnabled = value("filterEnabled") ?? settings.filterEnabled
        settings.filterMinCutoff = value("filterMinCutoff") ?? settings.filterMinCutoff
        settings.filterBeta = value("filterBeta") ?? settings.filterBeta
        settings.forceVision = value("forceVision") ?? settings.forceVision
        settings.dropUntracked = value("dropUntracked") ?? settings.dropUntracked
        settings.performer = value("performer") ?? settings.performer
        settings.livePreview = value("livePreview") ?? settings.livePreview
        return settings
    }

    func save(_ defaults: UserDefaults) {
        let values: [String: Any] = [
            "referenceVideo": referenceVideo, "frameRate": frameRate, "filterEnabled": filterEnabled,
            "filterMinCutoff": filterMinCutoff, "filterBeta": filterBeta, "forceVision": forceVision,
            "dropUntracked": dropUntracked, "performer": performer, "livePreview": livePreview
        ]
        for (key, value) in values { defaults.set(value, forKey: Self.prefix + key) }
    }
}

/// How the app was started. Tests and the simulator replay the fixture in place of a camera.
struct LaunchOptions: Equatable {
    var replay = false
    #if targetEnvironment(simulator)
    var simulateWriteFailure = false
    #endif
    /// The replay delivers body anchors without joints, as the faulty iOS builds do.
    var replayEmpty = false
    /// Start a new disposable replay without touching the capture library.
    var reset = false
    /// A simulator test can resume the same disposable replay after termination.
    var replaySession: UUID?
    var countdown = 3

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        replay = arguments.contains("-replay")
        replayEmpty = arguments.contains("-replay-empty")
        reset = arguments.contains("-reset")
        if let index = arguments.firstIndex(of: "-countdown"), arguments.indices.contains(index + 1),
           let seconds = Int(arguments[index + 1]), (0...10).contains(seconds) {
            countdown = seconds
        }
        if !reset, let index = arguments.firstIndex(of: "-replay-session") {
            #if targetEnvironment(simulator)
            if arguments.indices.contains(index + 1) { replaySession = UUID(uuidString: arguments[index + 1]) }
            #endif
            // Malformed test arguments must never fall through to the ordinary library.
            if replaySession == nil { reset = true }
        }
        #if targetEnvironment(simulator)
        simulateWriteFailure = arguments.contains("-simulate-write-failure")
        replay = true
        #endif
        if replayEmpty || reset { replay = true }
    }
}

@MainActor @Observable final class AppModel {
    let options: LaunchOptions
    let store: TakeStore
    let recovery: CaptureRecovery
    let capture: CaptureController
    let link: LinkModel
    private let defaults: UserDefaults?

    var settings: CaptureSettings { didSet { if settings != oldValue, let defaults { settings.save(defaults) } } }
    var firstRunDone: Bool { didSet { defaults?.set(firstRunDone, forKey: "firstRunDone") } }
    private(set) var entries = [TakeStore.Entry]()
    private(set) var storageBytes = 0
    private(set) var deleting = false
    var failure: String?

    init(options: LaunchOptions = LaunchOptions(), defaults: UserDefaults = .standard, folder: URL? = nil,
         pairingStore: (any LinkSecretStore)? = nil) {
        self.options = options
        let captures: URL, privateFolder: URL
        let preferences: UserDefaults?
        if options.reset || options.replaySession != nil {
            // Choose the isolated stores before any discovery, recovery or Keychain read.
            let id = options.replaySession ?? UUID()
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("motion-replay-" + id.uuidString, isDirectory: true)
            captures = root.appendingPathComponent("captures", isDirectory: true)
            privateFolder = root.appendingPathComponent("recovery", isDirectory: true)
            preferences = options.replaySession.flatMap { UserDefaults(suiteName: "motion-replay-" + $0.uuidString) }
            link = LinkModel(store: MemorySecretStore())
        } else {
            captures = folder ?? URL.documentsDirectory.appendingPathComponent("captures", isDirectory: true)
            // Recovery stays outside Documents, which is shared with Files.
            if let folder {
                privateFolder = folder.deletingLastPathComponent().appendingPathComponent(".recovery-" + folder.lastPathComponent)
            } else {
                privateFolder = URL.applicationSupportDirectory.appendingPathComponent("MotionRecovery", isDirectory: true)
            }
            preferences = defaults
            if let pairingStore { link = LinkModel(store: pairingStore) }
            else if folder != nil { link = LinkModel(store: MemorySecretStore()) }
            else { link = LinkModel() }
        }
        store = TakeStore(folder: captures, protect: true)
        recovery = CaptureRecovery(folder: privateFolder, protect: true)
        self.defaults = preferences
        settings = preferences.map(CaptureSettings.load) ?? CaptureSettings()
        firstRunDone = preferences?.bool(forKey: "firstRunDone") ?? false
        capture = CaptureController(options: options)
        capture.model = self
        refresh()
        capture.restoreIfNeeded()
    }

    func refresh() {
        entries = store.entries()
        storageBytes = entries.reduce(0) { $0 + $1.bytes }
    }

    var canDelete: Bool { !deleting && capture.phase != .saving && !link.sending }

    func delete(_ confirmed: [TakeStore.Entry]) async {
        guard canDelete else {
            failure = "Wait for the current save or transfer to finish, then try again."
            return
        }
        deleting = true
        defer { deleting = false }
        let store = store
        do {
            try await Task.detached { try store.delete(confirmed) }.value
        } catch { failure = error.localizedDescription }
        refresh()
        if let saved = capture.saved, confirmed.contains(where: { $0.id == saved.id }),
           !entries.contains(where: { $0.id == saved.id && $0.manifest.captureId == saved.manifest.captureId }) {
            capture.saved = nil
        }
    }

    /// The sensors and paths this phone has, for the first-run screen and the manifest.
    static let capabilities: [(name: String, key: String, available: Bool)] = {
        let lidar = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        return [
            ("ARKit body tracking", "bodytracking", ARBodyTrackingConfiguration.isSupported && ARKitBodySource.definition() != nil),
            ("Camera pose (Vision)", "vision-pose-3d", ARWorldTrackingConfiguration.isSupported),
            ("LiDAR", "lidar", lidar)
        ]
    }()

    static var app: CaptureManifest.App {
        let info = Bundle.main.infoDictionary
        return .init(name: "Motion Capture", version: info?["CFBundleShortVersionString"] as? String ?? "0",
                     build: info?["CFBundleVersion"] as? String ?? "0")
    }

    /// The hardware model, the system version and the capabilities. Nothing that names the owner.
    func device() -> CaptureManifest.Device {
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        var capabilities = Self.capabilities.filter(\.available).map(\.key)
        if options.replay { capabilities.append("replay") }
        return .init(model: machine.isEmpty ? "iPhone" : machine, systemVersion: UIDevice.current.systemVersion, capabilities: capabilities)
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func length(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}
