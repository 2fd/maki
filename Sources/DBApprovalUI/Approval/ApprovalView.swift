import DBAgent
import DBCore
import DBDesign
import SwiftUI

/// The content of the approval panel (APR-2, APR-3, APR-4). What approves is the sensor or the password, or the button if the settings say so.
///
/// It takes the height it needs, up to the one available. Then the statement scrolls, and on small screens the notes too: who
/// asks, the target and the answers are always in view.
public struct ApprovalView: View {
    static let width: CGFloat = 580
    private static let statementHeight: CGFloat = 340
    /// What is left for the notes once everything else has a reasonable size.
    private static let heightWithoutNotes: CGFloat = 530, costHeight: CGFloat = 105, guaranteeHeight: CGFloat = 50
    /// The requester, the target and the answers. Then the notes, when they have to scroll.
    private static let usualHeight: CGFloat = 340, shortNotesHeight: CGFloat = 112
    private static let rowHeight: CGFloat = 19, readableRows = 6

    private let model: ApprovalModel
    private let availableHeight: CGFloat

    init(_ model: ApprovalModel, availableHeight: CGFloat) {
        self.model = model
        self.availableHeight = availableHeight
    }

    /// A panel that answers nothing, for screenshots.
    public init(previewing request: ApprovalRequest, waitingRequests: Int = 0, authenticator: BiometricAuthenticator, method: ApprovalMethod = .touchID) {
        let model = ApprovalModel(request, authenticator: authenticator, method: method, time: .system, completion: { _ in })
        model.waitingCount = waitingRequests
        model.flow.frontChanged(true)
        model.visibilityChanged(true)
        self.init(model, availableHeight: 1_000)
    }

    private var content: ApprovalContent { model.content }
    /// What the controls over the line take of each side.
    private var choiceRoom: CGFloat { isChoiceOverLine ? ApprovalChoice.height / 2 : 0 }
    /// Without the sensor there is nothing under the line but the answers.
    private var isChoiceOverLine: Bool { model.unavailableProblem == nil && model.method == .touchID }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: Spacing.medium) {
                RequesterHeader(content: content)
                // A request that could not be asked about is denied already. The name of the requester is cut before this.
                if model.unavailableProblem == nil { Countdown(model: model).font(.system(size: 12)).fixedSize().padding(.top, 3) }
            }
            .padding(Spacing.large)
            Divider()
            VStack(alignment: .leading, spacing: Spacing.medium) {
                TargetRow(content: content, isCrowded: isCrowded)
                if case .transfer(let transfer) = content.subject {
                    // The file can have a lot to say in both.
                    SharedHeight(spacing: Spacing.medium) {
                        TransferCard(content: transfer)
                        if hasNotes { notes }
                    }
                    .layoutPriority(-1)
                } else {
                    subject.layoutPriority(-1)
                    if let cost = content.cost { CostCard(content: cost, isCrowded: isCrowded) }
                    if hasNotes { notes.frame(maxHeight: max(100, availableHeight - heightWithoutNotes)).fixedSize(horizontal: false, vertical: true) }
                }
            }
            .padding(Spacing.large)
            .padding(.bottom, choiceRoom)
            .background(Palette.surfaceSubject)
            .layoutPriority(-1)
            Divider()
                .overlay { if isChoiceOverLine { ApprovalChoice(model: model).padding(.horizontal, Spacing.large) } }
                .zIndex(1)
            ApprovalFooter(model: model).padding(.top, choiceRoom)
        }
        .frame(width: Self.width)
        .frame(maxHeight: availableHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(Palette.surfaceBar)
        .ignoresSafeArea()
    }

    private var detailsHeight: CGFloat { (content.cost == nil ? 0 : Self.costHeight) + (content.guarantee == nil ? 0 : Self.guaranteeHeight) }
    private var heightWithoutNotes: CGFloat { Self.heightWithoutNotes + detailsHeight }
    /// On a small screen the statement would keep only a row or two. What it does matters more than the explanations, so those get shorter.
    private var isCrowded: Bool {
        let statement = CGFloat(min(model.statementRows, Self.readableRows) + 1) * Self.rowHeight
        return Self.usualHeight + detailsHeight + (hasNotes ? Self.shortNotesHeight : 0) + statement > availableHeight
    }
    private var hasNotes: Bool { !content.warnings.isEmpty || content.effect != nil || content.reason != nil || content.comments != nil }

    private var notes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                if !content.warnings.isEmpty || content.effect != nil { WarningBox(effect: content.effect, warnings: content.warnings) }
                if let reason = content.reason { ReasonBlock(reason: reason) }
                if let comments = content.comments { ReasonBlock(comments: comments) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(onAppear: true)
        .sayingWhenThereIsMore()
    }

    @ViewBuilder private var subject: some View {
        switch content.subject {
        case .statement:
            if let statement = model.statement {
                StatementView(statement).frame(maxHeight: Self.statementHeight)
            } else {
                LoadingState("Preparing the statement…")
                    .frame(height: 120)
                    .background(Palette.surface, in: .rect(cornerRadius: Metrics.cornerRadius))
                    .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
            }
        case .objectList:
            SchemaCard(symbol: "list.bullet.rectangle", title: "List \(content.engine.objectNoun.plural.lowercased())", name: nil,
                       note: "Names, estimated row counts and comments. No \(content.engine == .mongodb ? "documents" : "rows") are returned.")
        case .object(let name):
            SchemaCard(symbol: "tablecells", title: "Describe \(content.engine.objectNoun.singular.lowercased())", name: name,
                       note: content.engine == .mongodb ? "Fields and indexes. No documents are returned." : "Columns, indexes and keys. No rows are returned.")
        case .transfer: EmptyView()
        }
    }
}

/// Who asks for what.
private struct RequesterHeader: View {
    let content: ApprovalContent

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.medium) {
            ProcessIcon(process: content.requester.process, host: content.requester.outermost, size: 44)
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                // A process can call itself a whole sentence, with the name of another connection. So its name is alone and cut by its
                // width, and the connection is shown under this, away from any text of the requester.
                Group {
                    if case .transfer = content.subject {
                        // The name of the connection moves to a line of its own rather than being pushed by the one of the process.
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 5) { question; target.fixedSize() }
                            VStack(alignment: .leading, spacing: 1) { HStack(alignment: .firstTextBaseline, spacing: 5) { question }; target }
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 5) { question }
                    }
                }
                .font(.system(size: 16))
                .foregroundStyle(Palette.text)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if let chain = content.requester.chain {
                    Text(chain)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(content.requester.fullChain)
                        .accessibilityLabel("Asked by \(chain)")
                }
                if let folder = content.requester.folder {
                    Text("in \(folder)").lineLimit(1).truncationMode(.middle).help(folder)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(Palette.textSecondary)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var question: some View {
        Text(content.requester.name).fontWeight(.bold).lineLimit(1).help(content.requester.name)
        Text("wants to \(content.action)").lineLimit(1).fixedSize()
    }

    private var target: some View { Text(content.connectionName).fontWeight(.bold).lineLimit(1).truncationMode(.middle).help(content.connectionName) }
}

/// Where it runs, and with which permissions.
private struct TargetRow: View {
    let content: ApprovalContent
    let isCrowded: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            EngineIcon(content.kind, size: 24).opaque(in: .rect(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .top, spacing: Spacing.small) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) { connection }
                        VStack(alignment: .leading, spacing: 1) { connection }
                    }
                    Spacer(minLength: 0)
                    EnvironmentBadge(content.environment).opaque(in: .capsule)
                    if content.isDangerous { DangerousBadge().opaque(in: .capsule) }
                    StatusPill(content.access.title, tone: content.access.tone, symbol: content.access.symbol).opaque(in: .capsule)
                }
                // The requester can choose the database, so it has a line of its own. It is as wide as the panel, because some services only
                // have a long identifier.
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    Text(content.place).font(.system(size: 12)).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.middle).help(content.place)
                    if let transaction = content.transaction {
                        Spacer(minLength: 0)
                        StatusPill(transaction.title, tone: transaction.tone, symbol: transaction.symbol).opaque(in: .capsule).fixedSize().help(transaction.explanation)
                    }
                }
                if let detail = content.placeDetail { Text(detail).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1) }
                if let guarantee = content.guarantee, let title = content.guaranteeTitle { GuaranteeNote(title: title, guarantee: guarantee, showsReason: !isCrowded).padding(.top, Spacing.xSmall) }
            }
        }
    }

    /// The name can be the same as the one of another connection. The alias cannot.
    @ViewBuilder private var connection: some View {
        Text(content.connectionName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Palette.text)
            .lineLimit(2)
            .truncationMode(.middle)
            .help(content.connectionName)
        Text(content.connectionAlias)
            .font(Typography.dataFont)
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help("Its name for agents: \(content.connectionAlias)")
            .accessibilityLabel("Alias \(content.connectionAlias)")
    }
}

private extension ApprovalContent.Access {
    var tone: Tone {
        switch self {
        case .onlyReads, .action(.read): .neutral
        case .action(.update): .warning
        case .action(.delete): .danger
        }
    }

    var symbol: String {
        switch self {
        case .onlyReads: "eye"
        case .action(let action): action.symbol
        }
    }
}

private struct SchemaCard: View {
    let symbol: String
    let title: String
    let name: String?
    let note: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
            Image(systemName: symbol).foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(title).fontWeight(.semibold).foregroundStyle(Palette.text)
                if let name { Text(name).font(Typography.dataFont).foregroundStyle(Palette.text).textSelection(.enabled) }
                Text(note).font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 13))
        .padding(Spacing.medium)
        .background(Palette.surface, in: .rect(cornerRadius: Metrics.cornerRadius))
        .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
        .accessibilityElement(children: .combine)
    }
}

/// What to look at before approving, with the colour of the worst of it. All of it: `DBPolicy` limits how many there can be.
private struct WarningBox: View {
    let effect: ApprovalContent.Effect?
    let warnings: [StatementWarning]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let effect {
                line(symbol: effect.tone.symbol, color: effect.tone.color) { Text(effect.title).fontWeight(.semibold).foregroundStyle(effect.tone.color) }
            }
            // A file can repeat them.
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                line(symbol: effect == nil ? warning.tone.symbol : nil, color: warning.tone.color) {
                    Text(warning.message).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, 10)
        .background(tone.color.tint, in: .rect(cornerRadius: Metrics.cornerRadius))
        .opaque(in: .rect(cornerRadius: Metrics.cornerRadius))
    }

    private var tone: Tone {
        if effect?.tone == .danger { return .danger }
        return [effect?.tone, warnings.first?.tone].contains(.danger) ? .danger : effect?.tone ?? warnings.first?.tone ?? .info
    }

    /// Without a symbol, a bullet: the title already has one.
    private func line(symbol: String?, color: ThemeColor, @ViewBuilder _ text: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Group {
                if let symbol { Image(systemName: symbol).fontWeight(.semibold) } else { Text("•") }
            }
            .foregroundStyle(color)
            .frame(width: 14)
            .accessibilityHidden(true)
            text()
        }
        .accessibilityElement(children: .combine)
    }
}

private extension StatementWarning {
    var tone: Tone {
        switch severity {
        case .info: .info
        case .caution: .warning
        case .danger: .danger
        }
    }
}

private extension View {
    /// The labels let see what is behind them, and over the color of the subject they would be harder to read.
    func opaque(in shape: some Shape) -> some View { background(Palette.surfaceBar, in: shape) }
}
