import AppKit
import StudioKit
import SwiftUI
import UniformTypeIdentifiers

/// File > Import Capture…: choose a `.motioncapture` bundle from the iPhone app, choose where
/// the new project goes, and open it. The bundle is verified and copied beside the project.
struct CaptureImportCommand: View {
    @Environment(\.openDocument) private var openDocument
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Import Capture…") {
            if let url = Self.chooseBundle() { Task { await Self.importBundle(url, open: openDocument) } }
        }
            .keyboardShortcut("i", modifiers: [.shift, .command])
        Button("Check Capture Quality…") {
            if let url = Self.chooseBundle() { openWindow(value: CaptureSelection(url: url)) }
        }
        Button("Pair iPhone…") { openWindow(id: "pair-iphone") }
    }

    @MainActor static func chooseBundle() -> URL? {
        let open = NSOpenPanel()
        open.title = String(localized: "Choose a Motion Capture Take")
        open.canChooseDirectories = true
        open.canChooseFiles = true
        open.treatsFilePackagesAsDirectories = false
        open.allowsMultipleSelection = false
        if let type = UTType("io.github.theisegoria.motioncapture") { open.allowedContentTypes = [type, .folder] }
        return open.runModal() == .OK ? open.url : nil
    }

    /// Asks where the project goes, imports the bundle into it and opens it. Returns true when it opened.
    @MainActor @discardableResult
    static func importBundle(_ bundle: URL, open openDocument: OpenDocumentAction) async -> Bool {
        let save = NSSavePanel()
        save.title = String(localized: "Save Imported Project")
        save.nameFieldStringValue = bundle.deletingPathExtension().lastPathComponent
        if let type = UTType(filenameExtension: Studio.projectExtension) { save.allowedContentTypes = [type] }
        guard save.runModal() == .OK, var project = save.url else { return false }
        if project.pathExtension != Studio.projectExtension { project.appendPathExtension(Studio.projectExtension) }
        do {
            let target = project
            _ = try await Task.detached {
                try CaptureImport.importCapture(bundle, project: target, appendToExisting: false)
            }.value
            try await openDocument(at: project)
            return true
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "The capture could not be imported.")
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return false
        }
    }
}
