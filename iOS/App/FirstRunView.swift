import SwiftUI

/// What the app records, where it goes, and what this phone can do.
struct FirstRunView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                Section("What it records") {
                    Text("Motion Capture records how your body moves: the position and rotation of each joint, many times a second. It does not record sound. It keeps video only if you turn on the reference video in Settings.")
                }
                Section("Where it goes") {
                    Text("Takes stay on this phone, in the app's Documents folder, protected while the phone is locked. A take leaves the phone only when you share it or send it to a Mac you have paired.")
                }
                Section("Privacy") {
                    Text("No account, no analytics and no location. The only network use is the local link to a paired Mac on your own network.")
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
