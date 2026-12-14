import CompanionLink
import SwiftUI
import VisionKit

/// Pairing by QR code, the Macs this phone trusts, and the live preview.
struct MacsView: View {
    @Environment(AppModel.self) private var model
    @State private var scanning = false
    @State private var pasted = ""
    @FocusState private var typing: Bool

    var body: some View {
        @Bindable var model = model
        let link = model.link
        NavigationStack {
            List {
                Section {
                    if DataScannerViewController.isSupported {
                        Button("Scan pairing code", systemImage: "qrcode.viewfinder") { scanning = true }
                    }
                    TextField("Or paste the code's text", text: $pasted, axis: .vertical)
                        .lineLimit(1...3)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($typing)
                        .accessibilityIdentifier("pairing-text")
                    Button("Use pasted code") {
                        typing = false
                        if link.accept(scanned: pasted) { pasted = "" }
                    }
                    .disabled(pasted.isEmpty)
                    .accessibilityIdentifier("pairing-use")
                    if let failure = link.failure {
                        Text(failure).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("link-failure")
                    }
                } header: {
                    Text("Pair")
                } footer: {
                    Text("In Neural Motion Studio on the Mac, choose File > Pair iPhone and scan the code it shows. A code allows one transfer or one live preview and lasts five minutes.")
                }
                Section("Paired Macs") {
                    if link.macs.isEmpty { Text("None").foregroundStyle(.secondary).accessibilityIdentifier("no-macs") }
                    ForEach(link.macs) { mac in
                        VStack(alignment: .leading) {
                            Text(mac.name)
                            Text("\(mac.studio) · paired \(mac.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .swipeActions { Button("Revoke", role: .destructive) { link.revoke(mac) } }
                    }
                    if !link.macs.isEmpty { Button("Revoke all", role: .destructive) { link.revokeAll() } }
                }
                Section {
                    Toggle("Live preview while recording", isOn: $model.settings.livePreview).accessibilityIdentifier("live-preview")
                } footer: {
                    Text("Streams joint positions to the studio's preview window during a take. It uses the code in hand, so scan a new code before the take.")
                }
                Section("Status") {
                    LabeledContent("Code in hand", value: link.canSend ? "Ready" : "None")
                    LabeledContent("Studios on this network", value: "\(link.peers.count)")
                    if let status = link.status { Text(status).font(.footnote) }
                }
            }
            .navigationTitle("Macs")
            .sheet(isPresented: $scanning) {
                CodeScanner { text in
                    scanning = false
                    link.accept(scanned: text)
                }
                .ignoresSafeArea()
            }
            .onAppear { if !link.macs.isEmpty { link.browse() } }
        }
    }
}

/// The system's QR scanner. It returns the first code's text.
struct CodeScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for case .barcode(let code) in added {
                guard let text = code.payloadStringValue else { continue }
                done = true
                scanner.stopScanning()
                found(text)
                return
            }
        }
    }
}
