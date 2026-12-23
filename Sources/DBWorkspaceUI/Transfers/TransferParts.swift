import DBDesign
import SwiftUI

/// A tool that a dump or a restore needs is not on this Mac: how to get it, and a way to look for it again (DMP-5).
struct MissingToolNote: View {
    let problem: String
    let isChecking: Bool
    let clipboard: any Clipboard
    let checkAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Label { Text(problem).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.warning) }
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Spacing.small) {
                if let command = problem.quotedCommand { Button("Copy command", systemImage: "document.on.document") { clipboard.copy(command) }.help(command) }
                Button("Check again", systemImage: "arrow.clockwise", action: checkAgain).disabled(isChecking)
                if isChecking { ProgressView().controlSize(.mini) }
            }
            .controlSize(.small)
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.text)
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.warning.tint, in: .rect(cornerRadius: Metrics.cornerRadius))
        .accessibilityElement(children: .contain)
    }
}

/// Texts that a file or a server wrote. There can be many, so they scroll, and both the title and the end of the box say that there are
/// more: whoever writes the file decides which ones are the last.
struct WarningList: View {
    let title: String
    let warnings: [String]
    var maximumHeight: CGFloat = 132

    private static let maximumShown = 100

    /// `What to know about this file (9)`
    static func heading(_ title: String, count: Int) -> String { count > 1 ? "\(title) (\(count.formatted()))" : title }

    var body: some View {
        let heading = Self.heading(title, count: warnings.count)
        SheetField(title: heading) { list.accessibilityElement(children: .contain).accessibilityLabel(heading) }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(warnings.prefix(Self.maximumShown).enumerated()), id: \.offset) { _, warning in
                    Label { Text(warning.revealed(to: 1_000)).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.warning) }
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if warnings.count > Self.maximumShown { Text("\((warnings.count - Self.maximumShown).formatted()) more warnings are not shown.").foregroundStyle(Palette.textSecondary) }
            }
            .font(.system(size: 12))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(onAppear: true)
        .sayingWhenThereIsMore()
        .frame(maxHeight: maximumHeight)
        .fixedSize(horizontal: false, vertical: true)
        .sheetBox()
    }
}

extension View {
    /// The frame of a list inside of a sheet.
    func sheetBox() -> some View {
        background(Palette.surface, in: .rect(cornerRadius: Metrics.cornerRadius))
            .clipShape(.rect(cornerRadius: Metrics.cornerRadius))
            .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
    }
}

/// The sheet of a dump or a restore that is open in a workspace, without its window. The window presents it by itself: this only draws it.
public struct TransferSheetPreview: View {
    private let workspace: WorkspaceModel

    public init(_ workspace: WorkspaceModel) { self.workspace = workspace }

    public var body: some View {
        if let sheet = workspace.transfers.sheet { TransferSheet(sheet: sheet, workspace: workspace).environment(workspace) }
    }
}

/// The view of each sheet.
struct TransferSheet: View {
    let sheet: Transfers.Sheet
    let workspace: WorkspaceModel

    var body: some View {
        let clipboard = workspace.context.services.clipboard, close = workspace.transfers.closeSheet
        switch sheet {
        case .dump(let draft): DumpView(draft: draft, clipboard: clipboard, cancel: close)
        case .restore(let draft): RestoreView(draft: draft, clipboard: clipboard, cancel: close)
        case .result(let transfer): TransferResultView(transfer: transfer, showInFinder: { workspace.showInFinder(transfer.url) }, close: close)
        }
    }
}
