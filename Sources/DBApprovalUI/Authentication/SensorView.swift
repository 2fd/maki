import AppKit
import DBDesign
import SwiftUI

/// What the user has to do to answer: use the sensor, or type the password when there is none (APR-1, APR-5).
struct SensorView: View {
    /// What the view of macOS asks for at its regular size. It has an error for a space that is too small.
    static let size: CGFloat = 64

    let flow: AuthenticationFlow
    /// Completes “Touch ID to …”.
    let action: String

    var body: some View {
        VStack(spacing: Spacing.small) {
            switch flow.phase {
            case .passwordOffered(let problem), .enteringPassword(let problem): password(problem)
            case .away: away
            case .ended(.unavailable(let problem)): Text(problem.explanation).foregroundStyle(Palette.text)
            case .hidden, .settling, .sensing, .ended(.authenticated), .ended(.stopped): sensor
            }
        }
        .multilineTextAlignment(.center)
        .font(.system(size: 13))
        .onChange(of: flow.rejections) { if flow.rejections > 0 { AccessibilityNotification.Announcement(rejection).post() } }
    }

    private var rejection: String {
        switch flow.phase {
        case .passwordOffered, .enteringPassword: "That password didn’t match. Try again."
        default: "That finger didn’t match. Try again."
        }
    }

    private var sensor: some View {
        VStack(spacing: Spacing.small) {
            ZStack {
                let isOn = flow.phase == .sensing
                // The view of macOS is empty until the sensor turns on, and until then a finger does not count (APR-7).
                Image(systemName: "touchid")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.red)
                    .opacity(isOn ? flow.sensorView == nil ? 1 : 0 : 0.45)
                // It has to be in the window, and not hidden, when the authentication starts.
                if let view = flow.sensorView { EmbeddedView(view: view).opacity(isOn ? 1 : 0.01) }
            }
            .frame(width: Self.size, height: Self.size)
            .accessibilityHidden(true)
            Text("Touch ID to \(action)").fontWeight(.semibold).foregroundStyle(Palette.text)
            if flow.hasDialog {
                Text("macOS asks in a dialog of its own. Click here to use this window instead.")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if flow.rejections > 0 { retryNote(rejection) }
        }
        .accessibilityElement(children: .combine)
    }

    private var away: some View {
        VStack(spacing: Spacing.small) {
            Text("Touch ID is paused while you use another window.").foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            Button("Use Touch ID to \(action)…", action: flow.useSensor).buttonStyle(.borderedProminent).controlSize(.large)
            if flow.rejections > 0 { retryNote(rejection) }
        }
    }

    private func password(_ problem: BiometryProblem) -> some View {
        VStack(spacing: Spacing.small) {
            Text(problem.explanation).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            if case .enteringPassword = flow.phase {
                HStack(spacing: Spacing.small) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for your macOS password…").foregroundStyle(Palette.text)
                }
                .frame(minHeight: 28)
            } else {
                Button("Use password to \(action)…", action: flow.usePassword).buttonStyle(.borderedProminent).controlSize(.large)
            }
            if flow.rejections > 0 { retryNote(rejection) }
        }
    }

    private func retryNote(_ text: String) -> some View {
        HStack(spacing: Spacing.xSmall) {
            Image(systemName: Tone.danger.symbol)
            Text(text)
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.danger)
        .accessibilityElement(children: .combine)
    }
}

/// Hosts the view that macOS gives for the sensor. It changes with each context.
private struct EmbeddedView: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        guard view.superview !== container else { return }
        for old in container.subviews { old.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor), view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor), view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}
