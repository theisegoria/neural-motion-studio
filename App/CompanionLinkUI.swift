import AppKit
import CompanionFormat
import CompanionLink
import CoreImage
import MotionCaptureCore
import Observation
import StudioKit
import SwiftUI
import simd

/// The Mac's side of the local link: it shows pairing codes, takes bundles from a paired
/// iPhone after one approval each, and draws the live preview.
@MainActor @Observable final class CompanionHost {
    static let shared = CompanionHost()

    struct Received: Identifiable, Equatable {
        let url: URL
        let performer: String
        let frames: Int
        let source: String
        var id: URL { url }
    }

    private(set) var code: PairingCode?
    private(set) var image: CGImage?
    private(set) var status: String?
    private(set) var failure: String?
    private(set) var running = false
    private(set) var received = [Received]()
    /// The skeleton of the live preview and its newest pose.
    private(set) var liveParents = [Int]()
    private(set) var livePose = [SIMD3<Float>]()
    private(set) var liveSource: String?
    @ObservationIgnored private var host: LinkHost?
    @ObservationIgnored private var session: LinkSession?
    @ObservationIgnored private var generation = UUID()

    private static let service = "io.github.theisegoria.neuralmotionstudio.companion-link"

    private static func folder(_ name: String) throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent("Neural Motion Studio", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    /// The pairing UUID of this Mac, made once.
    private static func instance() -> UUID {
        let key = "companionLinkInstance"
        if let saved = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) { return saved }
        let made = UUID()
        UserDefaults.standard.set(made.uuidString, forKey: key)
        return made
    }

    /// Starts listening and shows a first code. Safe to call again.
    func start() async {
        guard host == nil else {
            if !(code.map { ($0.expiration ?? .distantPast) > Date() } ?? false) { newCode() }
            return
        }
        let generation = UUID()
        self.generation = generation
        failure = nil
        do {
            let identityFolder = try Self.folder("CompanionLink"), inbox = try Self.folder("CompanionInbox")
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let service = Self.service
            let identity = try await Task.detached {
                try LinkIdentity.loadOrCreate(folder: identityFolder, secrets: KeychainSecretStore(service: service),
                                              commonName: "Neural Motion Studio")
            }.value
            guard generation == self.generation, !Task.isCancelled else { return }
            let configuration = LinkHost.Configuration(instance: Self.instance(), studio: Studio.cli, name: Host.current().localizedName,
                                                       accepts: [CaptureFormat.motion: CaptureFormat.motionExtension],
                                                       live: [LivePose.format], inbox: inbox)
            let host = LinkHost(identity: identity.identity, leafSHA256: identity.leafSHA256, configuration: configuration) { offer in
                await CompanionHost.shared.approve(offer, generation: generation)
            }
            host.onBundle { url, _ in Task { @MainActor in await CompanionHost.shared.arrived(url, generation: generation) } }
            host.onLive { session, _ in Task { @MainActor in
                let owner = CompanionHost.shared
                guard owner.generation == generation, owner.running else { session.close(); return }
                owner.preview(session)
            } }
            try await host.start()
            guard generation == self.generation, !Task.isCancelled else { host.stop(); return }
            self.host = host
            running = true
            newCode()
            // Include finished transfers from previous launches. A failed read stays in the
            // inbox so the original can be recovered without a second transfer.
            let urls = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])
            for url in urls where url.pathExtension == CaptureImport.bundleExtension {
                guard generation == self.generation, !Task.isCancelled else { return }
                await arrived(url, generation: generation)
            }
        } catch {
            if generation == self.generation && !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    func stop() {
        generation = UUID()
        session?.close()
        session = nil
        host?.stop()
        host = nil
        running = false
        code = nil
        image = nil
        liveSource = nil
        livePose = []
        liveParents = []
        received = []
        status = nil
    }

    /// A new one-time code. A code allows one transfer or one live preview.
    func newCode(replacing: Bool = false) {
        guard let host else { return }
        if replacing { host.revokePairingCodes() }
        let next = host.newPairingCode()
        code = next
        image = (try? next.encoded()).flatMap(Self.qr)
        status = String(localized: "Scan this code with Motion Capture on the iPhone.")
    }

    private static func qr(_ data: Data) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    /// The one approval the Mac's user gives for each transfer or preview.
    private func approve(_ offer: LinkOffer, generation: UUID) async -> Bool {
        guard self.generation == generation && running else { return false }
        let alert = NSAlert()
        switch offer.kind {
        case .bundle:
            alert.messageText = String(localized: "Accept a capture from the paired iPhone?")
            let size = ByteCountFormatter.string(fromByteCount: offer.totalBytes, countStyle: .file)
            alert.informativeText = String(localized: "Capture \(offer.captureId ?? ""), \(offer.files.count) files, \(size).")
        case .live:
            alert.messageText = String(localized: "Show a live preview from the paired iPhone?")
            alert.informativeText = String(localized: "The iPhone sends joint positions while it records.")
        }
        alert.addButton(withTitle: String(localized: "Accept"))
        alert.addButton(withTitle: String(localized: "Decline"))
        NSApp.activate()
        let accepted = alert.runModal() == .alertFirstButtonReturn
        // The code was used up either way, so the next transfer needs a new one.
        guard self.generation == generation && running else { return false }
        newCode()
        return accepted
    }

    private func arrived(_ url: URL, generation: UUID) async {
        guard self.generation == generation else { return }
        do {
            let summary = try await Task.detached { try CaptureImport.importCapture(url) }.value
            guard self.generation == generation, !received.contains(where: { $0.url == url }) else { return }
            received.insert(Received(url: url, performer: summary.performer, frames: summary.frames, source: summary.source), at: 0)
            status = String(localized: "A capture arrived. Import it into a project below.")
        } catch {
            if self.generation == generation { failure = error.localizedDescription }
        }
    }

    /// Removes a received capture from the list and from the inbox.
    func discard(_ item: Received) {
        do {
            try FileManager.default.removeItem(at: item.url)
            received.removeAll { $0 == item }
        } catch { failure = error.localizedDescription }
    }

    private func preview(_ session: LinkSession) {
        self.session?.close()
        self.session = session
        liveParents = []
        livePose = []
        liveSource = ""
        Task { [weak self] in
            do {
                for try await event in session.events {
                    guard self?.session === session else { return }
                    switch try LivePose.decode(event) {
                    case .skeleton(let source, _, let parents):
                        self?.liveSource = source
                        self?.liveParents = parents
                        self?.livePose = []
                    case .pose(_, let tracked, let positions):
                        guard tracked, let self, positions.count == self.liveParents.count * 3 else { continue }
                        self.livePose = stride(from: 0, to: positions.count, by: 3).map { SIMD3(positions[$0], positions[$0 + 1], positions[$0 + 2]) }
                    }
                }
            } catch {
                if self?.session === session { self?.failure = error.localizedDescription }
            }
            session.close()
            if self?.session === session {
                self?.session = nil
                self?.liveSource = nil
            }
        }
    }
}

/// File > Pair iPhone: the pairing code, received captures and the live preview.
struct CompanionLinkView: View {
    @Environment(\.openDocument) private var openDocument
    @Environment(\.openWindow) private var openWindow
    @State private var host = CompanionHost.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                Group {
                    if let image = host.image {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                    } else {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary).overlay { ProgressView() }
                    }
                }
                .frame(width: 220, height: 220)
                .accessibilityLabel("Pairing code")
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pair iPhone").font(.title2.weight(.semibold))
                    Text("Open Motion Capture on the iPhone, choose Macs, and scan this code. Each code allows one transfer or one live preview and lasts five minutes. Both devices must be on the same local network.")
                        .fixedSize(horizontal: false, vertical: true)
                    if let status = host.status { Text(status).foregroundStyle(.secondary) }
                    if let failure = host.failure { Text(failure).foregroundStyle(.red) }
                    Button("New Code") { host.newCode(replacing: true) }.disabled(!host.running)
                }
            }
            if !host.received.isEmpty {
                Divider()
                Text("Received").font(.headline)
                ScrollView {
                    ForEach(host.received) { item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.performer.isEmpty ? item.url.deletingPathExtension().lastPathComponent : item.performer)
                                Text("\(item.frames) frames · \(item.source)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Quality") { openWindow(value: CaptureSelection(url: item.url)) }
                            Button("Import…") {
                                Task { if await CaptureImportCommand.importBundle(item.url, open: openDocument) { host.discard(item) } }
                            }
                            Button("Discard", role: .destructive) { host.discard(item) }
                        }
                    }
                }
                .frame(height: min(156, CGFloat(host.received.count) * 52))
            }
            if host.liveSource != nil {
                Divider()
                Text("Live preview").font(.headline)
                LiveFigure(points: host.livePose, parents: host.liveParents)
                    .frame(height: 260)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { await host.start() }
        .onDisappear { host.stop() }
    }
}

/// The streamed skeleton from the front, with the hips kept in the middle.
struct LiveFigure: View {
    let points: [SIMD3<Float>]
    let parents: [Int]

    var body: some View {
        Canvas { context, size in
            guard points.count == parents.count, points.count > 1 else { return }
            var low = points[0], high = points[0]
            for point in points { low = simd_min(low, point); high = simd_max(high, point) }
            let middle = (low + high) / 2
            let scale = min(size.width, size.height) / 2.4
            // The capture's world has the performer facing the phone, which looks along −Z at the start.
            func place(_ p: SIMD3<Float>) -> CGPoint {
                CGPoint(x: size.width / 2 + CGFloat(p.x - middle.x) * scale, y: size.height / 2 - CGFloat(p.y - middle.y) * scale)
            }
            var bones = Path()
            for (joint, parent) in parents.enumerated() where parent >= 0 {
                bones.move(to: place(points[parent]))
                bones.addLine(to: place(points[joint]))
            }
            context.stroke(bones, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Live skeleton preview")
    }
}
