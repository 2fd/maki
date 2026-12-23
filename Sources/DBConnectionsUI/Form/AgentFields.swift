import DBCore
import DBDesign
import SwiftUI

/// What agents may do (D3), and the protection for manual use (QRY-5).
struct AgentFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    var body: some View {
        FormSection(title: "Agents and safety") {
            FormRow("Agent access") {
                OptionList(label: "Agent access", selection: $model.fields.agentAccess, options: AgentAccess.allCases.map { ($0, $0.displayName, $0.explanation) })
                if model.raisesAgentAccess { InlineMessage("macOS will ask you to confirm this when you save.", tone: .info) }
            }
            if model.fields.agentAccess != .off || model.problems[.alias] != nil {
                FormRow("Alias", problems: [model.problems[.alias]]) {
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
                .id(FormField.alias)
            }
            FormRow("Safe mode") {
                OptionList(label: "Safe mode", selection: $model.fields.safeMode, options: SafeMode.allCases.map { ($0, $0.displayName, $0.explanation) })
            }
        }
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
