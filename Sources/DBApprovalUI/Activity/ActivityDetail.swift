import AppKit
import DBCore
import DBDesign
import SwiftUI

/// Everything known about one request.
struct ActivityDetail: View {
    private static let labelWidth: CGFloat = 80

    let item: ActivityItem
    let statement: StatementText?
    let running: (any RunningRequests)?
    @State private var isFileMissing = false
    @State private var isAskingToStop = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.large) {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    StatusPill(item.outcome.title, tone: item.outcome.tone, symbol: item.outcome.symbol)
                    Text(item.explanation).font(.system(size: 13)).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
                    if let message = item.entry.errorMessage { block { Text(HiddenCharacters.reveal(message).text) } }
                    if !item.warnings.isEmpty { warnings }
                    if item.entry.status == .running, let state = running?.stopState(of: item.id) { stopButton(state) }
                }
                request
                if !item.transferFacts.isEmpty { transfer }
                if let reason = item.reason { ReasonBlock(reason: reason) }
                if let comments = item.comments { ReasonBlock(comments: comments) }
                VStack(alignment: .leading, spacing: 0) {
                    row("Requester", item.requester.map { $0.chain ?? $0.name } ?? "Unknown")
                    if let folder = item.requester?.folder { row("Folder", folder) }
                    row("Connection", [item.entry.connectionName, item.serviceName].compactMap(\.self).joined(separator: " · "))
                    if let database = item.entry.database { row("Database", database.revealedName) }
                    if let transaction = item.transaction { row("Transaction", transaction.inTheLog) }
                    row("Date", item.entry.date.formatted(date: .abbreviated, time: .standard))
                    if let duration = item.duration { row("Duration", duration) }
                    ForEach(item.usageFacts, id: \.label) { row($0.label, $0.value) }
                    if let result = item.result { row("Result", result) }
                }
            }
            .padding(Spacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(item.id)
    }

    @ViewBuilder private var request: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Text("Request").font(Typography.labelFont).foregroundStyle(Palette.textSecondary).accessibilityAddTraits(.isHeader)
            if let statement {
                StatementView(statement).frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(item.summary).font(.system(size: 13)).foregroundStyle(Palette.text).textSelection(.enabled)
            }
            if !item.entry.isStatementComplete {
                Text("Not the whole text: secrets were removed, or it was too long to keep.")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// It stops at once if nothing is left behind, or asks.
    private func stopButton(_ state: StopState) -> some View {
        let name = item.kind == .restore ? "restore" : "dump"
        return Button(state == .stopping ? "Stopping the \(name)…" : "Stop the \(name)", systemImage: "stop.fill") {
            if item.stopWarning == nil { running?.stop(item.id) } else { isAskingToStop = true }
        }
        .controlSize(.small)
        .disabled(state == .stopping)
        .confirmationDialog("Stop the restore?", isPresented: $isAskingToStop) {
            Button("Stop restore", role: .destructive) { running?.stop(item.id) }
            Button("Keep restoring", role: .cancel) {}
        } message: {
            Text(item.stopWarning ?? "")
        }
    }

    private func row(_ label: String, _ value: String) -> some View { KeyValueRow(label, value: value, labelWidth: Self.labelWidth) }

    private var transfer: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(item.transferFacts, id: \.label) { fact in
                KeyValueRow(fact.label, value: fact.value, isMonospaced: fact.isCode, labelWidth: Self.labelWidth)
                if fact == item.transferFacts.first, let file = item.fileToShow {
                    VStack(alignment: .leading, spacing: Spacing.xSmall) {
                        Button("Show in Finder") { show(file) }.controlSize(.small)
                        if isFileMissing { ProblemLabel("The file isn’t there any more.") }
                    }
                    .padding(.leading, Self.labelWidth + Spacing.medium)
                    .padding(.vertical, Spacing.xSmall)
                }
            }
        }
    }

    /// Finder does nothing for a file that is gone.
    private func show(_ file: URL) {
        isFileMissing = !FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        if !isFileMissing { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    private var warnings: some View {
        block {
            VStack(alignment: .leading, spacing: Spacing.small) {
                ForEach(Array(item.warnings.enumerated()), id: \.offset) { Text($0.element.revealedName) }
            }
        }
    }

    private func block(_ content: () -> some View) -> some View {
        content()
            .font(.system(size: 12))
            .foregroundStyle(Palette.text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(item.outcome.tone.color.tint, in: .rect(cornerRadius: Metrics.cornerRadius))
    }
}
