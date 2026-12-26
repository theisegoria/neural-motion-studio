import CompanionFormat
import CompanionLink
import Foundation
import MotionCaptureCore
import Observation

/// Passes recorded frames to the live preview, in order, from the capture thread.
final class LiveSender: @unchecked Sendable {
    private let lock = NSLock()
    private var feed: AsyncStream<Data>.Continuation?
    private var parents = [Int]()

    /// Called for every frame of a take. Does nothing while no preview runs.
    func push(_ frame: CaptureFrame, skeleton: MotionSkeleton?) {
        lock.lock()
        guard let feed, let skeleton else { lock.unlock(); return }
        let first = parents != skeleton.parents
        parents = skeleton.parents
        lock.unlock()
        let source: RawTake.Source = skeleton.names == VisionBody.names ? .vision : .arkit
        if first, let event = try? LivePose.skeleton(source: source.name, names: skeleton.names, parents: skeleton.parents).encoded() {
            feed.yield(event)
        }
        if let event = try? LivePose.pose(frame.raw, source: source, parents: skeleton.parents).encoded() { feed.yield(event) }
    }

    func begin() -> AsyncStream<Data> {
        // A preview needs the newest poses: a stalled network drops old ones instead of queueing them.
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(30))
        lock.lock()
        feed?.finish()
        feed = continuation
        parents = []
        lock.unlock()
        return stream
    }

    func end() {
        lock.lock(); feed?.finish(); feed = nil; lock.unlock()
    }
}

/// The phone's side of the local link: paired Macs, the code in hand, sending and the live preview.
@MainActor @Observable final class LinkModel {
    private(set) var macs = [TrustedMac]()
    private(set) var peers = [LinkPeer]()
    /// The code scanned last. It allows one transfer or one live preview until it expires.
    private(set) var code: PairingCode?
    private(set) var status: String?
    private(set) var failure: String?
    private(set) var sending = false
    private(set) var live = false
    @ObservationIgnored let sender = LiveSender()
    @ObservationIgnored private let trusted: TrustedMacs
    @ObservationIgnored private var browser: LinkBrowser?
    @ObservationIgnored private var session: LinkSession?
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private var liveID: UUID?

    private let discoveryEnabled: Bool

    init(store: any LinkSecretStore = KeychainSecretStore(service: "io.github.theisegoria.neuralmotionstudio.capture.link"),
         discoveryEnabled: Bool = true) {
        self.discoveryEnabled = discoveryEnabled
        trusted = TrustedMacs(store: store)
        macs = (try? trusted.all()) ?? []
    }

    /// True while a scanned code can still be used.
    var canSend: Bool { code.map { ($0.expiration ?? .distantPast) > Date() } ?? false }

    /// Looks for studios on the local network. iOS asks for local network access the first time.
    func browse() {
        guard discoveryEnabled, browser == nil else { return }
        let next = LinkBrowser()
        next.start { [weak self] found in Task { @MainActor in self?.peers = found } }
        browser = next
    }

    func stopBrowsing() {
        browser?.stop()
        browser = nil
        peers = []
    }

    /// Takes the text of a pairing code. Returns true when the Mac is now trusted.
    @discardableResult func accept(scanned text: String) -> Bool {
        do {
            let next = try PairingCode.decode(Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
            let mac = try trusted.trust(next)
            code = next
            macs = try trusted.all()
            failure = nil
            status = "Paired with \(mac.name). The code allows one transfer in the next five minutes."
            browse()
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }

    func revoke(_ mac: TrustedMac) {
        do {
            try trusted.revoke(mac.leafSHA256)
            macs = try trusted.all()
            if code?.leafSHA256 == mac.leafSHA256 {
                code = nil
                stopLive()
            }
            status = "\(mac.name) is no longer trusted."
        } catch { failure = error.localizedDescription }
    }

    func revokeAll() {
        do { try trusted.revokeAll() } catch { failure = error.localizedDescription }
        macs = (try? trusted.all()) ?? []
        code = nil
        stopLive()
    }

    /// The studio the code in hand belongs to, if it is on the network and still trusted.
    private func target(accepting format: String) throws -> (LinkPeer, PairingCode) {
        guard let code, canSend else { throw LinkError("Show a new pairing code on the Mac and scan it: a code allows one transfer.") }
        guard (try? trusted.isTrusted(code.leafSHA256)) == true else { throw LinkError("That Mac is no longer trusted. Pair again.") }
        let able = peers.filter { $0.accepts.contains(format) }
        guard let peer = able.first(where: { $0.instance == code.instance }) ?? (code.instance == nil ? able.first : nil) else {
            throw LinkError("The Mac was not found on this network. Open Pair iPhone in the studio and stay on the same Wi-Fi.")
        }
        return (peer, code)
    }

    /// Sends one take to the paired Mac. The Mac's user approves it there.
    func send(_ entry: TakeStore.Entry, from store: TakeStore) async {
        guard !sending else { return }
        sending = true
        failure = nil
        defer { sending = false }
        do {
            let (peer, code) = try target(accepting: CaptureFormat.motion)
            status = "Waiting for approval on \(peer.name)…"
            let listed = try await Task.detached { try LinkFiles.list(entry, in: store) }.value
            self.code = nil
            try await LinkClient.send(bundle: entry.url, format: CaptureFormat.motion, captureId: listed.captureId, files: listed.files,
                                      to: peer.endpoint, code: code)
            status = "Sent to \(peer.name)."
        } catch {
            failure = error.localizedDescription
            status = nil
        }
    }

    /// Streams poses to the studio's preview while a take records. Does nothing without a usable code.
    func startLive() {
        guard !live, canSend else { return }
        failure = nil
        do {
            let (peer, code) = try target(accepting: LivePose.format)
            self.code = nil
            live = true
            status = "Waiting for approval on \(peer.name)…"
            let events = sender.begin()
            let id = UUID()
            liveID = id
            liveTask = Task { [weak self] in
                do {
                    let session = try await LinkClient.live(format: LivePose.format, to: peer.endpoint, code: code)
                    guard self?.liveID == id, !Task.isCancelled else {
                        session.close()
                        return
                    }
                    self?.session = session
                    self?.status = "Live preview on \(peer.name)."
                    for await event in events {
                        try Task.checkCancellation()
                        try await session.send(event)
                    }
                } catch {
                    if self?.liveID == id, !Task.isCancelled { self?.failure = error.localizedDescription }
                }
                if self?.liveID == id { self?.stopLive() }
            }
        } catch { failure = error.localizedDescription }
    }

    func stopLive() {
        liveID = nil
        sender.end()
        session?.close()
        session = nil
        liveTask?.cancel()
        liveTask = nil
        if live { status = nil }
        live = false
    }
}
