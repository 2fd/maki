import AppKit
import DBAgent
import DBCore
import DBDesign
import SwiftUI

/// The only window of a locked app (LOCK-3). It names the app and, if one waits, the process that needs it. Nothing else.
public struct LockView: View {
    static let width: CGFloat = 340

    private let lock: AppLock

    public init(_ lock: AppLock) { self.lock = lock }

    public var body: some View {
        VStack(spacing: Spacing.large) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Palette.textSecondary.color.mix(with: .black, by: 0.35), in: .circle)
                        .offset(x: 3, y: 2)
                }
                .accessibilityHidden(true)
            VStack(spacing: Spacing.xSmall) {
                title
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                if let message { Text(message).font(.system(size: 12)).foregroundStyle(Palette.textSecondary) }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            answers
        }
        .padding(Spacing.xLarge)
        .frame(width: Self.width)
        .fixedSize()
        .background(Palette.surfaceBar)
        .ignoresSafeArea()
    }

    /// The name of the process is cut by its width, because it can be anything. The words of the app always fit.
    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let requester = lock.requester {
                Text(requester.name).lineLimit(1).help(requester.name)
                Text("needs \(AppIdentity.appName)").lineLimit(1).fixedSize()
            } else {
                Text("\(AppIdentity.appName) is locked")
            }
        }
    }

    private var message: String? {
        if let problem = lock.problem { return problem }
        return lock.requester == nil ? nil : "Unlocking doesn’t approve anything. You’ll see each request next."
    }

    @ViewBuilder private var answers: some View {
        VStack(spacing: Spacing.medium) {
            if lock.problem != nil {
                Button("Try again", action: lock.unlockChosen).keyboardShortcut(.defaultAction)
            } else if let flow = lock.flow {
                SensorView(flow: flow, action: "unlock")
                if case .ended(.unavailable) = flow.phase { Button("Try again", action: lock.unlockChosen).keyboardShortcut(.defaultAction) }
            } else {
                Button("Unlock", action: lock.unlockChosen).keyboardShortcut(.defaultAction)
            }
            if lock.requester != nil { Button("Not now", action: lock.cancelUnlocking).keyboardShortcut(.cancelAction) }
        }
        .controlSize(.large)
    }
}

/// The lock section of Settings > General (LOCK-1).
public struct AppLockSettings: View {
    private let lock: AppLock
    @State private var isChanging = false
    @State private var problem: String?

    public init(_ lock: AppLock) { self.lock = lock }

    public var body: some View {
        Toggle(isOn: Binding(get: { lock.isEnabled }, set: change)) {
            Text("Lock with Touch ID")
            Text("Hides every window when \(AppIdentity.appName) opens, when the Mac sleeps, or with Lock now (⌃⌘L). Agents have to wait until you unlock it.")
        }
        .disabled(isChanging)
        if let problem { ProblemLabel(problem) }
    }

    private func change(to isEnabled: Bool) {
        isChanging = true
        problem = nil
        Task {
            do { try await lock.setEnabled(isEnabled) } catch { problem = error.localizedDescription }
            isChanging = false
        }
    }
}
