import MotionCaptureCore
import SwiftUI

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
                        Button("Delete", role: .destructive) { model.delete(entry) }
                        ShareLink(item: entry.url) { Label("Send", systemImage: "square.and.arrow.up") }
                        if model.link.canSend {
                            Button("Mac", systemImage: "desktopcomputer") { Task { await model.link.send(entry.url) } }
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
