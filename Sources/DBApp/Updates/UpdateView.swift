import DBApprovalUI
import DBCore
import DBDesign
import DBUpdate
import SwiftUI

/// The window of the updates. Of what GitHub answers, only the number of the version is shown.
struct UpdateView: View {
    static let width: CGFloat = 420
    let updater: Updater

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.large) {
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable().interpolation(.high).frame(width: 56, height: 56).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.small) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.text).accessibilityAddTraits(.isHeader)
                content
                buttons.padding(.top, Spacing.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Spacing.xLarge)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Palette.surfaceBar)
    }

    private var title: String {
        let app = AppIdentity.appName
        return switch updater.phase {
        case .idle: "Software Update"
        case .checking: "Checking for updates…"
        case .upToDate: "\(app) is up to date"
        case .available: updater.release.map { "\(app) \($0.version) is available" } ?? "Update available"
        case .preparing(.downloading): "Downloading the update…"
        case .preparing(.checking): "Checking the update…"
        case .quitting: "Ready to install"
        case .failed(_, .check): "Could not check for updates"
        case .failed(_, .install): "The update was not installed"
        }
    }

    @ViewBuilder private var content: some View {
        switch updater.phase {
        case .idle: note("You have \(updater.current).")
        case .checking: ProgressView().controlSize(.small)
        case .upToDate: note("You have \(updater.current), the newest version.")
        case .available:
            note("You have \(updater.current).")
            if let obstacle = updater.obstacle { note(obstacle.explanation) }
        case .preparing(.downloading(let progress)): ProgressView(value: progress).accessibilityLabel("Download")
        case .preparing(.checking):
            ProgressView().progressViewStyle(.linear)
            note("Its signature has to be from the developer of the \(AppIdentity.appName) that you have.")
        case .quitting: note("\(AppIdentity.appName) will be replaced when it closes, and it will open again.")
        case .failed(let problem, let attempt):
            Text(verbatim: problem).font(.system(size: 12)).foregroundStyle(Palette.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if attempt == .install { note("You still have \(updater.current).") }
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: Spacing.small) {
            switch updater.phase {
            case .idle:
                Spacer()
                Button("Check now", action: updater.checkNow).keyboardShortcut(.defaultAction)
            case .checking, .preparing, .quitting:
                Spacer()
                Button("Cancel", action: updater.cancel).keyboardShortcut(.cancelAction)
            case .upToDate:
                Button("All releases", action: updater.openPage).buttonStyle(.link)
                Spacer()
            case .available where updater.obstacle == nil:
                Button("What’s new", action: updater.openPage).buttonStyle(.link)
                Spacer()
                Button("Install and Relaunch", action: updater.install).keyboardShortcut(.defaultAction)
            case .available:
                Spacer()
                Button("Open release page", action: updater.openPage).keyboardShortcut(.defaultAction)
            case .failed(let problem, _):
                // The page has the same file that must not be installed.
                if ![UpdateError.notTrusted, .modified].map(\.localizedDescription).contains(problem) {
                    Button("Open release page", action: updater.openPage).buttonStyle(.link)
                }
                Spacer()
                Button("Try again", action: updater.tryAgain).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Says that there is an update at the end of the connections window, where it covers nothing and takes no focus (UPD-3).
struct UpdateBanner: View {
    let updater: Updater

    var body: some View {
        if let version = updater.announced {
            HStack(spacing: Spacing.small) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Palette.info).accessibilityHidden(true)
                Text(verbatim: "\(AppIdentity.appName) \(version) is available").foregroundStyle(Palette.text)
                Button("What’s new", action: updater.openPage).buttonStyle(.link)
                Spacer()
                Button("Update…", action: updater.checkNow).controlSize(.small)
                Button("Dismiss", systemImage: "xmark", action: updater.dismissBanner)
                    .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(Palette.textSecondary).help("Hide until the next version, or until \(AppIdentity.appName) opens again")
            }
            .font(.system(size: 12))
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(Palette.info.tint)
            .overlay(alignment: .top) { Palette.separator.color.frame(height: 1) }
        }
    }
}

/// Under About, in the menu of the app, and in its settings.
struct UpdateItem: View {
    let services: AppServices

    var body: some View {
        if let updater = services.updater {
            let isLocked = services.lock.isContentHidden
            Button(title(isLocked ? nil : updater.release), action: updater.checkNow).disabled(isLocked)
        }
    }

    private func title(_ release: Release?) -> String { release.map { "Update to \(AppIdentity.appName) \($0.version)…" } ?? "Check for Updates…" }
}

/// In Settings > General. It does the same as the menu, so what it finds is in the window of the updates.
struct UpdateRow: View {
    let services: AppServices

    var body: some View {
        if let updater = services.updater {
            LabeledContent {
                UpdateItem(services: services)
            } label: {
                Text(verbatim: "\(AppIdentity.appName) \(updater.current)")
                if let status = status(updater) { Text(verbatim: status) }
            }
        }
    }

    private func status(_ updater: Updater) -> String? {
        switch updater.phase {
        case .checking: "Checking for updates…"
        case .upToDate: "It is the newest version."
        case .failed(_, .check): "Could not check for updates."
        case .idle, .available, .preparing, .quitting, .failed(_, .install): nil
        }
    }
}
