import DBDesign
import SwiftUI

/// The answers: the sensor in the middle, and the ways to refuse under it.
struct ApprovalFooter: View {
    let model: ApprovalModel

    var body: some View {
        VStack(spacing: Spacing.medium) {
            if model.unavailableProblem == nil {
                if model.isReplacement { note("arrow.triangle.2.circlepath", ApprovalModel.replacementNote) }
                if let text = model.longStatementNote { note("arrow.up.and.down.text.horizontal", text) }
            }
            if let problem = model.unavailableProblem { UnavailableNotice(problem: problem) } else { SensorView(flow: model.flow, action: model.content.approvalAction) }
            HStack(spacing: Spacing.medium) {
                if model.unavailableProblem != nil {
                    Button("Close", action: model.deny).keyboardShortcut(.cancelAction)
                    Spacer()
                } else {
                    HStack(spacing: Spacing.small) {
                        Button("Deny", action: model.deny).keyboardShortcut(.cancelAction).help("Deny this request (Esc or ⌘W)")
                        // The help of the button says it too.
                        Text("or ESC").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
                    }
                    if model.waitingCount > 0 {
                        Button("Deny all \((model.waitingCount + 1).formatted())", action: model.denyAll)
                        Text("\(model.waitingCount.formatted()) more waiting").foregroundStyle(Palette.textSecondary)
                    }
                    Spacer()
                    Countdown(model: model)
                }
            }
            .controlSize(.large)
            .disabled(model.isDenyingAll)
            .font(.system(size: 12))
        }
        .padding(Spacing.large)
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: Spacing.xSmall) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Palette.warning)
        .accessibilityElement(children: .combine)
    }
}

/// In a view of its own, so that each second redraws only this.
private struct Countdown: View {
    private static let urgent = 20

    let model: ApprovalModel

    var body: some View {
        let seconds = model.secondsLeft
        Text("Expires in \(Duration.seconds(seconds), format: .time(pattern: .minuteSecond))")
            .monospacedDigit()
            .foregroundStyle(seconds <= Self.urgent ? Palette.warning : Palette.textSecondary)
            .fontWeight(seconds <= Self.urgent ? .semibold : .regular)
            .accessibilityLabel("Expires in \(Duration.seconds(seconds), format: .units(allowed: [.minutes, .seconds], width: .wide))")
    }
}

/// The request is already denied. This says why, and what to change.
private struct UnavailableNotice: View {
    let problem: BiometryProblem

    var body: some View {
        VStack(spacing: Spacing.xSmall) {
            Image(systemName: "touchid").font(.system(size: 28, weight: .light)).foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            Text("Request denied").fontWeight(.semibold).foregroundStyle(Palette.text)
            Text("\(problem.explanation) Using the macOS password instead is turned off in Settings > CLI mode.")
                .font(.system(size: 12))
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .font(.system(size: 13))
        .accessibilityElement(children: .combine)
    }
}
