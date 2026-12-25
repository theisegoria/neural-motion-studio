import StudioKit
import SwiftUI
import UniformTypeIdentifiers

/// The generated fixtures live entirely outside the open document. Switching
/// the clock, selection or controller reuses an already measured comparison.
struct StanceStudySettings: Equatable, Sendable {
    var selection = StanceSummary.Selection.turns
    var timing = StanceSummary.Timing.scheduled
    var learned = true
    var conditioned = true
}

struct StanceStudySheet: View {
    let document: StudioDocument
    @State private var choice = StanceStudySettings()
    @State private var report: StanceSummary?
    @State private var failure: String?

    var body: some View {
        StanceStudyPanel(document:document,choice:$choice,report:report?.conditioned == choice.conditioned ? report:nil,
                         failure:failure)
            .task(id:choice.conditioned) { await measure(choice.conditioned) }
    }

    private func measure(_ conditioned: Bool) async {
        guard !Task.isCancelled, choice.conditioned == conditioned else { return }
        failure = nil
        let worker = Task.detached(priority:.userInitiated) { try StanceSummary(conditioned:conditioned) }
        do {
            let result = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            if choice.conditioned == conditioned { report = result }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled && choice.conditioned == conditioned { failure = error.localizedDescription }
        }
    }
}

struct StanceStudyPanel: View {
    let document: StudioDocument
    @Binding var choice: StanceStudySettings
    let report: StanceSummary?
    let failure: String?
    @Environment(\.dismiss) private var dismiss
    @State private var saveIssue: String?

    private var result: StanceSummary.Comparison? {
        report?.comparisons.first { $0.selection == choice.selection && $0.timing == choice.timing && $0.learned == choice.learned }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Text("Foot Timing Study").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Replay unseen turns on simulated rigs. Both searches receive the same route. Your project stays unchanged.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            controls
            Divider()
            if let failure {
                ContentUnavailableView {
                    Label("Comparison unavailable",systemImage:"exclamationmark.triangle")
                } description: { Text(studioString(failure)) }
            } else if let result {
                StanceStudyResults(result:result)
            } else {
                ProgressView("Fitting controllers and replaying turns…").frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Divider()
            if let saveIssue { Text(studioString(saveIssue)).font(.callout).foregroundStyle(.red) }
            HStack(spacing:18) {
                if let scores = result?.guided {
                    count("Frames",scores.frames)
                    count("Contact pairs",scores.pairs)
                    count("1 s forecasts",scores.forecasts)
                }
                Spacer()
                Button("Save Report…",systemImage:"square.and.arrow.down") { save() }
                    .disabled(report == nil || failure != nil)
                    .help("Save every controller, clock and rig for the selected fit as JSON.")
            }
        }
        .padding(22)
        .frame(width:790,height:618)
        .onChange(of:choice) { saveIssue = nil }
    }

    private func count(_ name: LocalizedStringKey,_ number: Int) -> some View {
        HStack(spacing:5) {
            Text(name).foregroundStyle(.secondary)
            Text(verbatim:String(number)).monospacedDigit()
        }.font(.callout)
    }

    private var controls: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:22) {
                Picker("Training set",selection:$choice.selection) {
                    Text("Walks and turns").tag(StanceSummary.Selection.mixed)
                    Text("Turns only").tag(StanceSummary.Selection.turns)
                    Text("Walks · Longer legs").tag(StanceSummary.Selection.otherRig)
                }
                Picker("Controller",selection:$choice.learned) {
                    Text("Classical").tag(false)
                    Text("Learned").tag(true)
                }
                Toggle("Conditioned fit",isOn:$choice.conditioned).disabled(!choice.learned)
            }
            Picker("Host clock",selection:$choice.timing) {
                Text("Scheduled").tag(StanceSummary.Timing.scheduled)
                Text("Three ticks ahead").tag(StanceSummary.Timing.threeTicksAhead)
                Text("Fixed 24-tick steps").tag(StanceSummary.Timing.restart24)
            }.pickerStyle(.segmented)
            Group {
                switch choice.timing {
                case .scheduled:
                    Text("The host supplies each turn’s step duration and starting phase.")
                case .threeTicksAhead:
                    Text("The host gives the correct cadence but calls each touchdown 50 ms early.")
                case .restart24:
                    Text("Each excerpt starts on the left foot with 24 ticks per step, even in the middle of a stride.")
                }
            }.font(.callout).foregroundStyle(.secondary)
        }
    }

    private func save() {
        guard let report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = report.conditioned ? "FootTiming-conditioned.json":"FootTiming-original.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await Engine.writeEditorExport(to:url,document:{
                    (document.configuration?.fileURL,document.history)
                }) { staged in try report.json.write(to:staged) }
                saveIssue = nil
            } catch { saveIssue = error.localizedDescription }
        }
    }
}

private struct StanceStudyResults: View {
    let result: StanceSummary.Comparison

    var body: some View {
        let a = result.baseline, b = result.guided
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:22) {
                comparison("Ankle drift before locks",a.rawAnkleCMPerS,b.rawAnkleCMPerS,"cm/s")
                Divider().frame(height:88)
                comparison("Joint error before locks",a.rawPoseMM,b.rawPoseMM,"mm")
            }
            Divider()
            Grid(alignment:.trailing,horizontalSpacing:32,verticalSpacing:6) {
                GridRow {
                    Text("Steering and support").gridColumnAlignment(.leading)
                    Text("Original search")
                    Text("Stance guide")
                    Text("Change")
                }.fontWeight(.medium)
                row("Path RMS at 1 s",a.rmsCM,b.rmsCM,"cm")
                row("Facing error at 1 s",a.facingDegrees,b.facingDegrees,"°")
                row("Ankle drift after locks",a.plannedAnkleCMPerS,b.plannedAnkleCMPerS,"cm/s",digits:5)
                row("Joint error after locks",a.plannedPoseMM,b.plannedPoseMM,"mm")
                row("Peak joint correction",a.correctionMM,b.correctionMM,"mm")
                row("Largest step before locks",a.rawStepMM,b.rawStepMM,"mm")
                row("Largest step after locks",a.plannedStepMM,b.plannedStepMM,"mm")
                row("Ticks with limited reach",Double(a.limitedTicks),Double(b.limitedTicks),"",digits:0)
            }
            .font(.callout.monospacedDigit())
            .frame(maxWidth:.infinity,alignment:.center)
            Spacer(minLength:0)
            if b.rawAnkleCMPerS > a.rawAnkleCMPerS || b.rawPoseMM > a.rawPoseMM {
                Label("The guide increased drift or pose error before foot locks.",systemImage:"exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Label("Lower values are better. Check how far foot locks move the joints.",systemImage:"info.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func comparison(_ title: LocalizedStringKey,_ original: Double,_ guided: Double,_ unit: String) -> some View {
        let peak = max(original,guided,0.00001)
        return VStack(alignment:.leading,spacing:8) {
            Text(title).font(.headline)
            bar("Original search",original,unit,peak,.secondary)
            bar("Stance guide",guided,unit,peak,Theme.accent)
        }
    }

    private func bar(_ title: LocalizedStringKey,_ value: Double,_ unit: String,_ peak: Double,_ color: Color) -> some View {
        HStack(spacing:9) {
            Text(title).frame(width:100,alignment:.leading)
            GeometryReader { proxy in
                Capsule().fill(.quaternary)
                    .overlay(alignment:.leading) {
                        Capsule().fill(color).frame(width:proxy.size.width*value/peak)
                    }
            }.frame(height:9).accessibilityHidden(true)
            Text(verbatim:format(value,unit,2)).frame(minWidth:92,alignment:.trailing)
        }.font(.callout.monospacedDigit()).accessibilityElement(children:.combine)
    }

    private func row(_ title: LocalizedStringKey,_ a: Double,_ b: Double,_ unit: String,digits: Int = 2) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim:format(a,unit,digits))
            Text(verbatim:format(b,unit,digits))
            Text(verbatim:format(b-a,unit,digits,signed:true))
        }
    }

    private func format(_ value: Double,_ unit: String,_ digits: Int,signed: Bool = false) -> String {
        let rounded = abs(value) < 0.5*pow(10.0,-Double(digits)) ? 0.0 : value
        let sign = signed && rounded > 0 ? "+" : ""
        let suffix = unit.isEmpty || unit == "°" ? unit:" "+unit
        return sign + rounded.formatted(.number.precision(.fractionLength(digits))) + suffix
    }
}
