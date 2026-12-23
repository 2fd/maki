import DBCore
import DBDesign
import SwiftUI

/// The parts that the sheets of the window share. All of them say what will happen and where before they do it.
extension View {
    /// The margins of a sheet, which grows with its content up to a limit.
    func sheetLayout(width: CGFloat, maximumHeight: CGFloat = 600) -> some View {
        padding(20).frame(width: width).frame(maxHeight: maximumHeight).fixedSize(horizontal: false, vertical: true)
    }

    /// Something that failed and has no place of its own on screen.
    func failureAlert(_ failure: Binding<Failure?>) -> some View {
        alert(failure.wrappedValue?.message ?? "", isPresented: Binding { failure.wrappedValue != nil } set: { if !$0 { failure.wrappedValue = nil } }, presenting: failure.wrappedValue) { _ in
            Button("OK") {}
        } message: {
            if let detail = $0.detail { Text(detail) }
        }
    }
}

/// The question, and the place where it will run.
struct SheetHeader<Accessory: View>: View {
    let title: String
    let connection: ConnectionConfig
    let database: String?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Spacing.small) {
                EnvironmentBadge(connection.environment)
                Text([connection.name, database.map(connection.engine.databaseTitle)].compactMap(\.self).joined(separator: " › ")).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: Spacing.medium)
                accessory.foregroundStyle(Palette.textSecondary)
            }
            .font(.system(size: 12))
        }
    }
}

extension SheetHeader where Accessory == EmptyView {
    init(title: String, connection: ConnectionConfig, database: String?) { self.init(title: title, connection: connection, database: database) { EmptyView() } }
}

/// What the safe mode has to say (QRY-5), or something else to know before going on.
struct SheetNote: View {
    let text: String
    let symbol: String
    let color: ThemeColor

    static func warning(_ text: String) -> SheetNote { SheetNote(text: text, symbol: "exclamationmark.triangle", color: Palette.warning) }

    var body: some View { Label(text, systemImage: symbol).foregroundStyle(color).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true) }
}

/// A label over its field.
struct SheetField<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            // The field itself says its name.
            Text(title).font(Typography.labelFont).foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            content
        }
    }
}

/// Why it could not be done. The sheet stays, so that nothing is lost.
struct SheetFailure: View {
    let title: String
    let failure: Failure

    var body: some View { FailureBanner(title: failure.isOutcomeUnknown ? "The result is unknown" : title, failure: failure).clipShape(.rect(cornerRadius: Metrics.cornerRadius)) }
}

struct GateNotes: View {
    let gate: SafeModeGate

    var body: some View {
        switch gate {
        case .allowed: EmptyView()
        case .needsConfirmation(let reasons): ForEach(reasons, id: \.self) { SheetNote.warning($0) }
        case .refused(let reasons): ForEach(reasons, id: \.self) { SheetNote(text: $0, symbol: "lock", color: Palette.danger) }
        }
    }
}
