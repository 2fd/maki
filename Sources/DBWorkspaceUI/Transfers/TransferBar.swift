import DBCore
import DBDesign
import SwiftUI

/// Over the status bar: the dumps and restores that run, and the ones that ended until the user dismisses them (DMP-11, DMP-12). It is
/// there whatever tab is in front.
struct TransferBar: View {
    @Environment(WorkspaceModel.self) private var workspace

    private static let maximumVisible = 3
    private static let rowHeight: CGFloat = 46

    var body: some View {
        let transfers = workspace.transfers.inBar
        if let overview = workspace.transfers.overview(maximumVisible: Self.maximumVisible) {
            Hairline()
            Text(overview)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, Spacing.medium)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 22)
                .background(Palette.surfaceBar)
        }
        if !transfers.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(transfers) { transfer in
                        Hairline()
                        TransferRow(transfer: transfer).frame(height: Self.rowHeight - 1)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom)
            .frame(height: CGFloat(min(transfers.count, Self.maximumVisible)) * Self.rowHeight)
            .background(Palette.surfaceBar)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Dumps and restores")
        }
    }
}

private struct TransferRow: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var transfer: Transfer

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(isNarrow: false)
            content(isNarrow: true)
        }
        .padding(.horizontal, Spacing.medium)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .confirmationDialog("Stop the restore?", isPresented: $transfer.isAskingToStop) {
            Button("Stop restore", role: .destructive, action: transfer.stop)
            Button("Keep restoring", role: .cancel) {}
        } message: {
            Text(transfer.stopWarning)
        }
        .onChange(of: transfer.isRunning) { if !transfer.isRunning { AccessibilityNotification.Announcement("\(transfer.title). \(transfer.summary)").post() } }
    }

    /// - Parameter isNarrow: what is also in the details is left out, so that the title fits.
    private func content(isNarrow: Bool) -> some View {
        HStack(spacing: Spacing.medium) {
            Image(systemName: transfer.symbol).font(.system(size: 14)).foregroundStyle(transfer.tone.color).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Spacing.medium) {
                    Text(transfer.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.middle)
                    if transfer.isRunning { progress.frame(width: isNarrow ? 48 : 160) }
                }
                // An error can be very long, and it must not decide the layout.
                detail.font(.system(size: 11).monospacedDigit()).foregroundStyle(Palette.textSecondary).lineLimit(1).frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            buttons(isNarrow: isNarrow).controlSize(.small).fixedSize()
        }
    }

    @ViewBuilder private var progress: some View {
        if let fraction = transfer.fraction, transfer.phase == .running {
            ProgressView(value: fraction).accessibilityLabel(transfer.title)
        } else {
            ProgressView().progressViewStyle(.linear).accessibilityLabel(transfer.title)
        }
    }

    @ViewBuilder private var detail: some View {
        if transfer.isRunning {
            HStack(spacing: 0) {
                // Of all this, only the name can be cut and still say something.
                if transfer.phase == .running, let current = transfer.current, let numbers = transfer.numbers {
                    Text(current).truncationMode(.middle)
                    Text(" · \(numbers)").layoutPriority(1)
                } else {
                    Text(transfer.summary)
                }
                TimelineView(.periodic(from: transfer.start, by: 1)) { time in
                    Text(" · \(Duration.seconds(max(time.date.timeIntervalSince(transfer.start), 0)).secondsText)").fixedSize()
                }
                .layoutPriority(2)
            }
            .accessibilityElement(children: .combine)
        } else {
            Text(transfer.summary).help(transfer.summary)
        }
    }

    private func buttons(isNarrow: Bool) -> some View {
        HStack(spacing: Spacing.small) {
            switch transfer.phase {
            case .running: Button("Cancel", action: transfer.askToStop).accessibilityLabel(transfer.isRestore ? "Cancel the restore" : "Cancel the dump")
            case .stopping: Button("Cancel") {}.disabled(true)
            case .finished, .stopped, .failed:
                if case .finished = transfer.phase, !transfer.isRestore, !isNarrow { Button("Show in Finder") { workspace.showInFinder(transfer.url) } }
                Button("Details…") { workspace.transfers.show(transfer) }
                Button("Dismiss", systemImage: "xmark") { workspace.transfers.dismiss(transfer) }.labelStyle(.iconOnly).buttonStyle(.bar).help("Dismiss")
            }
        }
    }
}

extension Transfer {
    /// Something that is not complete never looks like something that is (DMP-4).
    var tone: Tone {
        switch phase {
        case .running, .stopping: .neutral
        case .finished(let report): report.warnings.isEmpty ? .success : .warning
        case .stopped: .warning
        case .failed: .danger
        }
    }

    var symbol: String { isRunning ? (isRestore ? WorkspaceCommand.restore : .dump).symbol : tone.symbol }
}
