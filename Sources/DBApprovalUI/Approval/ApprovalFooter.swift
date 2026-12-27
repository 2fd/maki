import DBCore
import DBDesign
import SwiftUI

/// The sensor, or why it cannot be used. The other ways to answer are over it, in `ApprovalChoice`. When the button approves, it only has those.
struct ApprovalFooter: View {
    let model: ApprovalModel

    var body: some View {
        VStack(spacing: Spacing.medium) {
            if let problem = model.unavailableProblem {
                UnavailableNotice(problem: problem)
                Button("Close", action: model.deny).keyboardShortcut(.cancelAction).controlSize(.large).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                if model.isReplacement { note("arrow.triangle.2.circlepath", ApprovalModel.replacementNote) }
                if let text = model.longStatementNote { note("arrow.up.and.down.text.horizontal", text) }
                switch model.method {
                case .touchID: SensorView(flow: model.flow, action: model.content.approvalAction)
                case .button: ApprovalChoice(model: model)
                }
            }
        }
        .frame(maxWidth: .infinity)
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

/// What is approved (APR-10) and for how long (APR-9), which approve nothing by themselves, and at the other end the way to refuse. It goes over the
/// line between what is asked and the sensor. The button to approve, when there is one, is the last.
struct ApprovalChoice: View {
    static let height = LevelPicker.size.height

    let model: ApprovalModel

    private var explanation: String { model.content.explanation(of: model.duration, upTo: model.level) ?? "Only this request." }

    var body: some View {
        HStack(spacing: Spacing.medium) {
            LevelPicker(level: model.level, levels: model.content.levels, access: model.content.permissions) { model.choose($0) }
            if model.content.durations.count > 1 {
                DurationMenu(durations: model.content.durations, duration: Binding { model.duration } set: { model.choose($0) }, explanation: explanation)
            }
            Spacer(minLength: 0)
            HStack(spacing: Spacing.small) {
                deny
                if model.method == .button { allow }
            }
        }
        .frame(height: Self.height)
    }

    /// No key presses it, not even the space bar: the user may be typing for another app when the panel takes the keyboard (APR-5).
    private var allow: some View {
        Button("Allow", action: model.allow)
            .buttonStyle(RaisedStyle(isApproval: true))
            .focusable(false)
            .disabled(!model.canAllow)
            .help("Allow this request. \(explanation)")
            .accessibilityHint(explanation)
    }

    /// Only this request. Then the next one comes to the screen.
    private var deny: some View {
        let waiting = switch model.waitingCount {
        case 0: ""
        case 1: ". There is another one behind it"
        case let count: ". There are \(count.formatted()) more behind it"
        }
        return Button("Deny", action: model.deny).buttonStyle(RaisedStyle()).keyboardShortcut(.cancelAction).help("Deny this request (Esc or ⌘W)\(waiting)")
    }
}

/// Like the controls next to it. The buttons of macOS let see what is behind them.
private struct RaisedStyle: ButtonStyle {
    var isApproval = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: isApproval ? .semibold : .medium))
            .foregroundStyle(isApproval ? Palette.surface : Palette.text)
            .padding(.horizontal, Spacing.large)
            .frame(height: LevelPicker.size.height)
            .background {
                if isApproval { RoundedRectangle(cornerRadius: LevelPicker.cornerRadius).fill(Palette.success) } else { RaisedFill(cornerRadius: LevelPicker.cornerRadius) }
            }
            .overlay { if !isApproval { ControlOutline() } }
            .overlay { RoundedRectangle(cornerRadius: LevelPicker.cornerRadius).fill(.black.opacity(configuration.isPressed ? 0.12 : 0)) }
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(.rect)
    }
}

/// In a view of its own, so that each second redraws only this.
struct Countdown: View {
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
            Text("\(problem.explanation) The macOS password isn’t available either.")
                .font(.system(size: 12))
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .font(.system(size: 13))
        .accessibilityElement(children: .combine)
    }
}
