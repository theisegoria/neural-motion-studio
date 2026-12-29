import SwiftUI
import UniformTypeIdentifiers
import StudioKit

@main struct StudioApp: App {
    @NSApplicationDelegateAdaptor(TrainingDelegate.self) private var training
    var body: some Scene {
        DocumentGroup { (document: StudioDocument) in
            Editor(document: document)
                .studioHistory(document)
                .asksBeforeClosing(document)
                .frame(minWidth: 900, minHeight: 580)
        } makeDocument: { configuration, _ in StudioDocument(configuration: configuration) }
        .defaultSize(width: 1000, height: 640)
        .commands { InspectorCommands(); StudioCommands() }
        Window("Pair iPhone", id: "pair-iphone") { CompanionLinkView() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
        WindowGroup("Capture Quality", for: CaptureSelection.self) { $selection in
            CaptureQualityView(selection: selection)
        }
        .defaultSize(width: 610, height: 490)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        WindowGroup("Check Clips", for: ClipCheckSelection.self) { $selection in
            ClipCheckView(selection: selection)
        }
        .defaultSize(width: 900, height: 600)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        Settings {
            Form {
                Toggle("Show viewport metrics", isOn: $showMetrics)
                Toggle("Show interaction hints", isOn: $hints)
                Section {
                    Toggle("Save prepared motion beside projects", isOn: $savePreparedMotion)
                } footer: {
                    Text("Stores cleaned and retargeted poses in a .derived folder. Turning this off leaves existing folders untouched.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.formStyle(.grouped).frame(width: 420, height: 260)
        }
    }
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true
    @AppStorage("savePreparedMotion") private var savePreparedMotion = false
}

extension Color {
    static let studio = Color(red: Double(Studio.accent >> 16) / 255, green: Double(Studio.accent >> 8 & 255) / 255, blue: Double(Studio.accent & 255) / 255)
}
