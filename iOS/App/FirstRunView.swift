import SwiftUI

/// What the app records, where it goes, and what this phone can do.
struct FirstRunView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                Section("What it records") {
                    Text("Motion Capture records joint positions and rotations without sound. Turn on Reference video in Settings to keep a movie.")
                }
                Section("Where it goes") {
                    Text("Takes stay in Documents. A failed save may leave a private recovery copy. Both are protected when the phone locks.")
                }
                Section("Privacy") {
                    Text("You choose what to share or send to a paired Mac over the local network. No account, analytics or location tracking.")
                }
                Section("This phone") {
                    ForEach(AppModel.capabilities, id: \.key) { capability in
                        LabeledContent(capability.name, value: capability.available ? "Yes" : "No")
                            .accessibilityIdentifier("capability-\(capability.key)")
                    }
                    if model.options.replay {
                        LabeledContent("Replay of a recorded walk", value: "Yes")
                    }
                }
            }
            .navigationTitle("Motion Capture")
            .safeAreaInset(edge: .bottom) {
                Button("Continue") { model.firstRunDone = true }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding()
                    .accessibilityIdentifier("first-run-continue")
            }
        }
    }
}
