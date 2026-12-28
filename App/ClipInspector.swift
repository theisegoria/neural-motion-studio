import SwiftUI
import StudioKit

/// Each row follows an embedded take, even when several inputs share a file name.
struct ClipInspector: View {
    let spans: [ClipSpan]
    let frames: Int
    let origins: [UUID:ClipOrigin.Motion]
    @Binding var time: Double
    let edit: (ClipEdit) -> Void
    @State private var removal: ClipSpan?

    private var frame: Int { max(0, min(frames - 1, Int(time * Double(frames)))) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(spans.enumerated()), id: \.element.id) { index, span in
                row(span, index: index)
            }
            if let span = spans.first(where: { $0.contains(frame) }) {
                trim(span)
            }
        }
        .confirmationDialog("Remove this clip?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { span in
            Button("Remove Clip", role: .destructive) { edit(.remove(span.id)) }
            Button("Cancel", role: .cancel) {}
        } message: { span in
            Text("Remove \(span.name) and its annotations from the project? The original file stays on disk.")
        }
    }

    private func row(_ span: ClipSpan, index: Int) -> some View {
        let here = span.contains(frame)
        return HStack(spacing: 4) {
            Button {
                time = (Double(span.offset) + 0.5) / Double(max(1, frames))
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: here ? "play.circle.fill" : "circle")
                        .foregroundStyle(here ? Theme.accent : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: span.name).lineLimit(1).truncationMode(.middle)
                        if span.count == 0 { Text("Outside trim").font(.caption).foregroundStyle(.secondary) }
                        else {
                            Text("\(span.count) frames · \(Double(span.count) / 60, specifier: "%.2f") s")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        if let motion = origins[span.id] { originLine(motion).font(.caption).foregroundStyle(.secondary) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(span.count == 0)
            .help(span.name)
            .accessibilityAddTraits(here ? .isSelected : [])
            .accessibilityIdentifier("clip-select-\(index)")
            Menu {
                Button("Move Earlier", systemImage: "arrow.up") { edit(.move(span.id, to:index-1)) }
                    .disabled(index == 0)
                Button("Move Later", systemImage: "arrow.down") { edit(.move(span.id, to:index+1)) }
                    .disabled(index == spans.count-1)
                Button("Restore Full Clip", systemImage: "arrow.uturn.backward") { edit(.restore(span.id)) }
                    .disabled(!span.isTrimmed)
                Divider()
                Button("Remove Clip…", systemImage: "trash", role:.destructive) { removal = span }
                    .disabled(spans.count == 1 || (span.count > 0 && span.count == frames))
            } label: {
                Label("Clip actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Actions for \(span.name)")
            .accessibilityIdentifier("clip-actions-\(index)")
        }
        .padding(5)
        .background(here ? Theme.accent.opacity(0.12) : .clear, in:RoundedRectangle(cornerRadius:6))
    }

    /// What the origin file beside the clip said. Shown as text only.
    private func originLine(_ motion: ClipOrigin.Motion) -> Text {
        switch motion {
        case .reference: Text("Reference motion")
        case .simulated: Text("Simulated, trained policy")
        case .scripted: Text("Scripted")
        }
    }

    @ViewBuilder private func trim(_ span: ClipSpan) -> some View {
        let current = span.first + frame - span.offset
        let last = span.first + span.count - 1
        InspectorHeader("Trim")
        LabeledContent("Source frame", value: String(current))
        Text("Using \(span.first)–\(last) of \(span.sourceFrames) frames")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        HStack {
            Button("Set In") { edit(.trim(span.id, first:current, last:last)) }
                .disabled(current <= span.first || current >= last)
            Button("Set Out") { edit(.trim(span.id, first:span.first, last:current)) }
                .disabled(current <= span.first || current >= last)
            Button("Clear") { edit(.restore(span.id)) }.disabled(!span.isTrimmed)
        }.controlSize(.small)
    }
}
