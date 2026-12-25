import DBCore
import DBDesign
import SwiftUI

/// What agents may do (D3) and as whom (D13), and the protection for manual use (QRY-5).
struct AgentFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var hasAgents: Bool { model.fields.agentAccess != .off }

    var body: some View {
        FormSection(title: "Agents and safety") {
            FormRow("Agent access") {
                OptionList(label: "Agent access", selection: $model.fields.agentAccess, options: AgentAccess.allCases.map { ($0, $0.displayName, $0.explanation) })
                if model.raisesAgentAccess { InlineMessage("macOS will ask you to confirm this when you save.", tone: .info) }
            }
            if model.fields.agentAccess == .readOnly { FormRow("Protection") { GuaranteeText(kind: model.kind, guarantee: model.guarantee) } }
            if model.kind.hasLogin, hasAgents || hasProblemsOfLogin { login }
            if hasAgents || model.problems[.alias] != nil { alias }
            FormRow("Safe mode") {
                OptionList(label: "Safe mode", selection: Binding { model.fields.effectiveSafeMode } set: { model.fields.safeMode = $0 }, options: SafeMode.allCases.map { ($0, $0.displayName, $0.explanation) })
            }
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

/// Who stops the changes of an agent that can only read (D14). It names the server only after a test that checked it.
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

extension AgentAccess {
    var explanation: String {
        switch self {
        case .off: "Agents cannot see or use this connection."
        case .readOnly: "Agents can read data. You approve each query."
        case .readWrite: "Agents can also change data. You approve each query."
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
