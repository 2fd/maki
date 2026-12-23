import DBDesign
import SwiftUI

/// A button for a command. It is disabled while the command is not available, and its tooltip teaches the shortcut.
struct CommandButton: View {
    @Environment(WorkspaceModel.self) private var workspace
    private let command: WorkspaceCommand
    private let title: String?

    init(_ command: WorkspaceCommand, title: String? = nil) {
        self.command = command
        self.title = title
    }

    var body: some View {
        Button(title ?? workspace.title(of: command), systemImage: command.symbol) { workspace.perform(command) }
            .disabled(!workspace.canPerform(command))
            .help(command.tooltip(title: workspace.title(of: command)))
    }
}

extension WorkspaceCommand {
    /// `Refresh (⌘R)`
    func tooltip(title: String? = nil) -> String { [title ?? self.title, shortcut.map { "(\($0.symbols))" }].compactMap(\.self).joined(separator: " ") }
    /// `⌘R`
    var keys: String { shortcut?.symbols ?? "" }
}

private extension KeyboardShortcut {
    var symbols: String {
        let marks: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let key = switch key {
        case .leftArrow: "←"
        case .rightArrow: "→"
        case .delete: "⌫"
        case .return: "↩"
        default: String(key.character).uppercased()
        }
        return marks.filter { modifiers.contains($0.0) }.map(\.1).joined() + key
    }
}

/// A small symbol in a bar, with an area that is easy to hit.
struct BarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundStyle(isEnabled ? Palette.text : Palette.textSecondary)
            .opacity(isEnabled ? 1 : 0.5)
            .padding(.horizontal, 6)
            .frame(minWidth: 24, minHeight: 22)
            .background(Palette.outline.color.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.28 : isHovered ? 0.16 : 0), in: .rect(cornerRadius: 5))
            .contentShape(.rect)
            .onHover { isHovered = $0 }
    }
}

extension ButtonStyle where Self == BarButtonStyle {
    static var bar: BarButtonStyle { BarButtonStyle() }
}

/// A line between two parts of a window.
struct Hairline: View {
    enum Axis { case horizontal, vertical }
    var axis = Axis.horizontal

    var body: some View {
        Rectangle().fill(Palette.separator).frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
    }
}

/// Something went wrong, but what was on screen is still there.
struct FailureBanner: View {
    let title: String
    let failure: Failure
    var retryTitle = "Try again"
    var retry: (() -> Void)?
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.danger).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                Text([failure.message, failure.detail].compactMap(\.self).joined(separator: "\n")).textSelection(.enabled).lineLimit(6)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Spacing.small)
            if let retry { Button(retryTitle, action: retry).controlSize(.small) }
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.bar).help("Dismiss")
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.text)
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .background(Palette.danger.tint)
        .background(Palette.surface)
        .accessibilityElement(children: .contain)
    }
}

/// Shows its content only if the wait is long enough to need it, so that a fast answer does not flicker.
struct Delayed<Content: View>: View {
    var delay = Duration.milliseconds(250)
    @ViewBuilder let content: Content
    @State private var isShown = false

    var body: some View {
        content
            .opacity(isShown ? 1 : 0)
            .task {
                try? await Task.sleep(for: delay)
                isShown = true
            }
    }
}
