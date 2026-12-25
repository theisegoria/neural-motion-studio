import CompanionFormat
import MotionCaptureCore
import SwiftUI
import UniformTypeIdentifiers

/// The share sheet requests the file after the user selects a destination.
/// Recheck the take then, just as we do when handing it to a paired Mac.
struct SharedTake: Transferable {
    let entry: TakeStore.Entry
    let store: TakeStore

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(exportedAs: CaptureFormat.motion)) { item in
            let bundle = try await Task.detached { try item.store.open(item.entry) }.value
            return SentTransferredFile(bundle.url)
        }
    }
}

/// The takes on this phone, newest first.
struct LibraryView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                if model.entries.isEmpty {
                    ContentUnavailableView("No takes yet", systemImage: "figure.walk",
                                           description: Text("Record a take on the Capture tab."))
                }
                ForEach(model.entries) { entry in
                    NavigationLink(value: entry.id) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title(entry)).font(.headline)
                            Text(detail(entry)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("take-row")
                    .swipeActions {
                        Button("Delete", role: .destructive) { Task { await model.delete([entry]) } }
                            .disabled(!model.canDelete)
                        ShareLink(item: SharedTake(entry: entry, store: model.store), preview: SharePreview(entry.id)) {
                            Label("Send", systemImage: "square.and.arrow.up")
                        }
                        .disabled(model.deleting)
                        if model.link.canSend {
                            Button("Mac", systemImage: "desktopcomputer") { Task { await model.link.send(entry, from: model.store) } }
                                .disabled(model.deleting || model.link.sending)
                        }
                    }
                }
                if let status = model.link.status { Text(status).font(.footnote).foregroundStyle(.secondary) }
                if let failure = model.link.failure { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
            .navigationTitle("Library")
            .navigationDestination(for: String.self) { id in
                if let entry = model.entries.first(where: { $0.id == id }) { ReviewView(entry: entry) }
            }
            .onAppear { model.refresh() }
        }
    }

    private func title(_ entry: TakeStore.Entry) -> String {
        let studio = entry.manifest.studio
        let name = studio.performer.isEmpty ? "Take" : studio.performer
        return studio.part.map { "\(name), part \($0)" } ?? name
    }

    private func detail(_ entry: TakeStore.Entry) -> String {
        let date = entry.manifest.created.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        let source = entry.manifest.studio.source == "arkit" ? "ARKit" : "Vision"
        return "\(date) · \(AppModel.length(entry.seconds)) · \(AppModel.size(entry.bytes)) · \(source)"
    }
}
