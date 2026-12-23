import DBCore
import DBDesign
import SwiftUI

/// The outcome of the test and of the save, and the buttons.
struct ConnectionFormFooter: View {
    let model: ConnectionFormModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            if let failure = model.saveFailure { FailureNotice(title: "Not saved", failure: failure) }
            switch model.testState {
            case .idle, .running: EmptyView()
            case .succeeded(let report):
                SuccessNotice(report: report)
                if case .failed(let failure) = report.agents { FailureNotice(title: "Agents could not connect", failure: failure) }
            case .failed(let failure): FailureNotice(title: "Could not connect", failure: failure)
            }
            buttons
        }
        .padding(Spacing.large)
        .background(Palette.surfaceBar)
        .onChange(of: model.testState) { _, test in announce(test) }
    }

    /// The outcome appears far from the focus.
    private func announce(_ test: ConnectionFormModel.Test) {
        switch test {
        case .idle, .running: break
        case .succeeded(let report):
            let agents = switch report.agents {
            case .failed(let failure): ". Agents could not connect. \(failure.message)"
            case .checked(.nothingRuns(let reason)): ". Agents that only read cannot use this connection. \(displayable(reason, limit: 300))"
            case .off, .checked: ""
            }
            AccessibilityNotification.Announcement("Connected to \(report.product) \(report.version)\(agents)").post()
        case .failed(let failure): AccessibilityNotification.Announcement("Could not connect. \(failure.message)").post()
        }
    }

    private var buttons: some View {
        HStack(spacing: Spacing.small) {
            if model.testState == .running {
                Button("Stop test", action: model.cancelTest)
                ProgressView().controlSize(.small).accessibilityLabel("Testing the connection")
            } else {
                Button("Test connection", action: model.runTest).keyboardShortcut("t", modifiers: .command)
            }
            Spacer()
            if model.isSaving { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
            Button("Cancel", role: .cancel, action: model.cancel).keyboardShortcut(.cancelAction)
            if model.isNew {
                Button("Save") { model.save() }.keyboardShortcut("s", modifiers: .command)
                Button("Save and open") { model.save(opens: true) }.keyboardShortcut(.defaultAction)
            } else {
                Button("Save") { model.save() }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct SuccessNotice: View {
    let report: ServerReport

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: Tone.success.symbol).accessibilityHidden(true)
            Text("Connected to \(report.product) \(report.version)").fontWeight(.semibold)
            Text("Answers in \(report.latencyText)").foregroundStyle(Palette.textSecondary)
        }
        .foregroundStyle(Palette.success)
        .accessibilityElement(children: .combine)
    }
}

private struct FailureNotice: View {
    let title: String
    let failure: FailureText

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: Tone.danger.symbol).foregroundStyle(Palette.danger).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(title).fontWeight(.semibold).foregroundStyle(Palette.danger)
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }
                }
                .frame(maxHeight: 96)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Text(failure.message).foregroundStyle(Palette.text)
            if let detail = failure.detail { Text(detail).font(.system(size: 11)).foregroundStyle(Palette.textSecondary) }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
