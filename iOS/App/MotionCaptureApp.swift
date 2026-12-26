import SwiftUI

@main struct MotionCaptureApp: App {
    @State private var model = AppModel(options: MotionCaptureApp.launchOptions)

    private static var launchOptions: LaunchOptions {
        let process = ProcessInfo.processInfo
        let options = LaunchOptions(arguments: process.arguments)
        // A hosted test starts the app before it can inject a temporary folder.
        // Keep explicitly named replay sessions alive across test relaunches.
        if options.replaySession == nil && !options.reset,
           process.environment["XCTestConfigurationFilePath"] != nil || process.environment["XCTestBundlePath"] != nil {
            return LaunchOptions(arguments: process.arguments + ["-reset"])
        }
        return options
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0

    var body: some View {
        @Bindable var model = model
        TabView(selection: $tab) {
            Tab("Capture", systemImage: "figure.walk", value: 0) { CaptureView() }
            Tab("Library", systemImage: "square.stack", value: 1) { LibraryView() }
            Tab("Macs", systemImage: "desktopcomputer", value: 2) { MacsView() }
            Tab("Settings", systemImage: "gearshape", value: 3) { SettingsView() }
        }
        .fullScreenCover(isPresented: Binding(get: { !model.firstRunDone }, set: { model.firstRunDone = !$0 })) {
            FirstRunView()
        }
        .alert("Something went wrong", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.failure ?? "")
        }
    }
}
