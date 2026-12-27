import DBCore
import DBDesign
import SwiftUI

/// What agents may do (D3) and as whom (D13), and the protection for manual use (QRY-5).
struct AgentFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var hasAgents: Bool { model.fields.agentAccess != .off }

    var body: some View {
        FormSection(title: "CLI mode and safety") {
            FormRow("CLI mode") {
                AccessMatrix(access: $model.agentAccess, canChange: model.readOnlyReason == nil)
                HintText(model.agentAccess.explanation)
                if let reason = model.readOnlyReason { InlineMessage(reason.explanation, tone: .info, symbol: "lock") }
                if model.agentAccess.isDangerous { InlineMessage("Dangerous: agents can change data here without asking you.", tone: .danger) }
                if model.raisesAgentAccess { InlineMessage("macOS will ask you to confirm this when you save.", tone: .info) }
            }
            if model.hasDuration { duration }
            if model.agentAccess.needsReadOnlySession(for: .read) { FormRow("Protection") { GuaranteeText(kind: model.kind, guarantee: model.guarantee) } }
            if model.kind.hasLogin, hasAgents || hasProblemsOfLogin { login }
            if hasAgents || model.problems[.alias] != nil { alias }
            FormRow("Safe mode") {
                OptionList(label: "Safe mode", selection: Binding { model.fields.effectiveSafeMode } set: { model.fields.safeMode = $0 }, options: SafeMode.allCases.map { ($0, $0.displayName, $0.explanation) })
            }
        }
    }

    private var duration: some View {
        FormRow("Approve") {
            Picker("Approve", selection: $model.fields.approvalDuration) {
                Text("Default (\(model.standardDuration.displayName))").tag(ApprovalDuration?.none)
                ForEach(ApprovalDuration.groups, id: \.self) { group in Section { ForEach(group, id: \.self) { Text($0.displayName).tag(ApprovalDuration?.some($0)) } } }
            }
            .labelsHidden()
            .fixedSize()
            HintText("What the approval window suggests, for any action that asks. You can change it there each time, and the default in Settings > CLI mode. \(model.duration.explanation)")
            if model.raisesDuration { InlineMessage("macOS will ask you to confirm this when you save.", tone: .info) }
        }
    }

    /// What is wrong is never hidden.
    private var hasProblemsOfLogin: Bool { LoginField.allCases.contains { model.problems[.agentLogin($0)] != nil } }

    @ViewBuilder private var login: some View {
        FormRow("Agent login") {
            Toggle("Use a separate \(model.kind.usesToken ? "token" : "login") for agents", isOn: $model.fields.hasAgentLogin)
            if model.changesAgentLogin { InlineMessage("macOS will ask you to confirm the new login when you save.", tone: .info) }
            if model.fields.hasAgentLogin {
                if let guide = AgentLoginGuide(for: model.fields) { AgentLoginGuideView(guide: guide, copy: model.copy) }
            } else {
                HintText("With a \(model.kind.usesToken ? "token" : "login") that can only read, the server refuses their changes too.")
            }
        }
        if model.fields.hasAgentLogin { LoginRows(owner: .agents, model: model, focus: focus) }
    }

    private var alias: some View {
        FieldRow("Alias", .alias, of: model) {
            RowTextField("Alias", text: $model.fields.alias, prompt: model.effectiveAlias).focused(focus, equals: .alias)
            if model.problems[.alias] == nil {
                Text("\(AppIdentity.cliName) query \(model.effectiveAlias) …")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                    .accessibilityLabel("Agents use it as \(model.effectiveAlias)")
            }
        }
    }
}

/// Who stops the changes that a read can hide (D14). It names the server only after a test that checked it.
private struct GuaranteeText: View {
    let kind: ServiceKind
    let guarantee: ReadOnlyGuarantee?

    var body: some View {
        switch guarantee {
        case .server(let reason): InlineMessage("The server refuses changes. \(displayable(reason, limit: 300))", tone: .success, symbol: "checkmark.shield", isQuiet: true)
        case .app(let reason): InlineMessage(displayable(reason, limit: 300), tone: .neutral, symbol: "shield", isQuiet: true)
        case .nothingRuns(let reason): InlineMessage("Agents that only read cannot use this connection. \(displayable(reason, limit: 300))", tone: .warning)
        case nil: InlineMessage(kind.expectedProtection, tone: .neutral, symbol: "shield", isQuiet: true)
        }
    }
}

extension ServiceKind {
    /// What is true before any test.
    fileprivate var expectedProtection: String {
        switch self {
        case .memcached: "This app blocks changes. Memcached has no users and no read-only mode."
        case .sqlite: "This app blocks changes. Test the connection to check that SQLite does it too."
        case .postgres, .mysql, .d1, .turso, .bigquery, .redis, .mongodb: "This app blocks changes. Test the connection to check if the server does it too."
        }
    }
}

private struct AgentLoginGuideView: View {
    let guide: AgentLoginGuide
    let copy: (String) -> Void

    var body: some View {
        HintText(guide.text)
        if let command = guide.command { CommandText(text: command, copy: copy) }
        if let link = guide.link { Link(link.title, destination: link.url).font(.system(size: 11)) }
    }
}

/// What each action needs. One of them cannot have more permission than the one over it, and lowering one lowers the ones under it.
struct AccessMatrix: View {
    @Binding var access: AgentAccess
    /// `false` when the user can only read, and then agents too.
    let canChange: Bool

    var body: some View {
        Grid(alignment: .center, horizontalSpacing: Spacing.large, verticalSpacing: Spacing.small) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                ForEach(AgentPermission.allCases, id: \.self) { Text($0.displayName).font(.system(size: 11)).foregroundStyle(Palette.textSecondary) }
            }
            .accessibilityHidden(true)
            ForEach(AgentAction.allCases, id: \.self) { action in
                GridRow {
                    HStack(spacing: Spacing.small) {
                        Image(systemName: action.symbol).foregroundStyle(Palette.textSecondary).frame(width: 18)
                        Text(action.displayName)
                    }
                    .gridColumnAlignment(.leading)
                    .accessibilityHidden(true)
                    ForEach(AgentPermission.allCases, id: \.self) { cell(action, $0) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("CLI mode")
    }

    private func cell(_ action: AgentAction, _ permission: AgentPermission) -> some View {
        let isChosen = access[action] == permission, isPossible = permission <= (canChange || action == .read ? access.limit(of: action) : .deny)
        return Button { access[action] = permission } label: {
            Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 14))
                .foregroundStyle(isChosen ? AnyShapeStyle(color(action, permission)) : AnyShapeStyle(Palette.textSecondary))
                .frame(width: 44, height: 20)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isPossible)
        .opacity(isPossible ? 1 : 0.35)
        .help(isPossible ? "" : canChange ? "\(action.displayName) cannot have more permission than the action over it." : "You can only read here, so agents can only read too.")
        .accessibilityLabel("\(action.displayName): \(permission.displayName)")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func color(_ action: AgentAction, _ permission: AgentPermission) -> ThemeColor { action != .read && permission == .allow ? Palette.danger : Palette.info }
}

/// Radio buttons with one line about each option.
private struct OptionList<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String, explanation: String)]

    var body: some View {
        Picker(label, selection: $selection) {
            ForEach(options, id: \.value) { option in
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.title)
                    Text(option.explanation).font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                }
                .tag(option.value)
            }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
    }
}

extension ConnectionFormModel.ReadOnlyReason {
    var explanation: String {
        switch self {
        case .safeMode: "The safe mode of this connection is Read-only, so agents cannot update or delete."
        case .file: "This file is only opened to read, so agents cannot update or delete."
        case .login: "The server only lets this user read, so agents cannot update or delete."
        }
    }
}

extension AgentAccess {
    var explanation: String {
        guard let highest else { return "Agents cannot see or use this connection." }
        let able = switch highest {
        case .read: "Agents can read data."
        case .update: "Agents can read, add and change data, but not delete it."
        case .delete: "Agents can read, change and delete data."
        }
        let free = AgentAction.allCases.filter { self[$0] == .allow }.map(\.rawValue)
        let asked = AgentAction.allCases.contains { self[$0] == .ask }
        if free.isEmpty { return "\(able) You approve each request." }
        let names = free.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "\(able) They \(names) without asking you\(asked ? ", and you approve the rest" : "")."
    }
}

extension ApprovalDuration {
    var explanation: String {
        switch self {
        case .once: "Each request asks."
        case .minutes15, .minutes30, .hour1, .hours2: "Meanwhile, the same agent or terminal does not ask again for that action or a lower one, unless it quits before."
        case .untilQuit: "The same agent or terminal does not ask again for that action or a lower one until it quits."
        }
    }
}

extension SafeMode {
    var displayName: String {
        switch self {
        case .off: "Off"
        case .confirmWrites: "Confirm writes"
        case .readOnly: "Read-only"
        }
    }

    var explanation: String {
        switch self {
        case .off: "Asks only before statements that can destroy a lot, such as DROP."
        case .confirmWrites: "Asks before every statement that changes data."
        case .readOnly: "You can read data, but not change it."
        }
    }
}
