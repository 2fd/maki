import SwiftUI

/// A panel with nothing to show, and what to do about it.
public struct EmptyState: View {
    private let title: String
    private let message: String?
    private let symbol: String
    private let action: (title: String, perform: () -> Void)?

    public init(_ title: String, message: String? = nil, symbol: String) {
        (self.title, self.message, self.symbol, action) = (title, message, symbol, nil)
    }

    public init(_ title: String, message: String? = nil, symbol: String, actionTitle: String, action: @escaping () -> Void) {
        (self.title, self.message, self.symbol, self.action) = (title, message, symbol, (actionTitle, action))
    }

    public var body: some View {
        StateLayout(symbol: symbol, symbolColor: Palette.textSecondary, title: title, message: message) {
            if let action { Button(action.title, action: action.perform) }
        }
    }
}

/// A panel whose content could not be loaded.
public struct ErrorState: View {
    private let title: String
    private let message: String
    private let detail: String?
    private let retryTitle: String
    private let retry: (() -> Void)?

    /// - Parameters:
    ///   - message: what the server or the system said.
    ///   - detail: longer technical text, such as the detail and hint of a server error.
    public init(_ title: String, message: String, detail: String? = nil, retryTitle: String = "Try again", retry: (() -> Void)? = nil) {
        self.title = title
        self.message = message
        self.detail = detail
        self.retryTitle = retryTitle
        self.retry = retry
    }

    public var body: some View {
        StateLayout(symbol: "exclamationmark.triangle", symbolColor: Palette.danger, title: title, message: message) {
            if let detail {
                ScrollView {
                    Text(detail)
                        .font(Typography.dataFont)
                        .foregroundStyle(Palette.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.small)
                }
                .frame(maxHeight: 120)
                .fixedSize(horizontal: false, vertical: true)
                .background(Palette.surfaceAlternate, in: .rect(cornerRadius: Metrics.cornerRadius))
                .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
            }
            if let retry { Button(retryTitle, action: retry) }
        }
    }
}

/// A panel that waits for the server.
public struct LoadingState: View {
    private let title: String
    private let cancel: (() -> Void)?

    public init(_ title: String = "Loading…", cancel: (() -> Void)? = nil) {
        self.title = title
        self.cancel = cancel
    }

    public var body: some View {
        VStack(spacing: Spacing.medium) {
            ProgressView().controlSize(.small)
            Text(title).foregroundStyle(Palette.textSecondary)
            if let cancel { Button("Cancel", action: cancel).keyboardShortcut(".", modifiers: .command) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

private struct StateLayout<Content: View>: View {
    let symbol: String
    let symbolColor: ThemeColor
    let title: String
    let message: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: Spacing.medium) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(symbolColor)
                .accessibilityHidden(true)
            VStack(spacing: Spacing.xSmall) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                if let message {
                    Text(message).foregroundStyle(Palette.textSecondary).textSelection(.enabled)
                }
            }
            .multilineTextAlignment(.center)
            content
        }
        .frame(maxWidth: 380)
        .padding(Spacing.xLarge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
