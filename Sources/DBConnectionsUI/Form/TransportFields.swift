import DBCore
import DBDesign
import SwiftUI
import UniformTypeIdentifiers

/// How the bytes travel: TLS, the SSH tunnel and what else the driver should know.
struct TransportFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var server: ServerFields { model.fields.server }

    var body: some View {
        FormSection(title: "TLS and SSH") {
            FormRow("TLS", hint: server.tlsMode.explanation) {
                Picker("TLS", selection: $model.fields.server.tlsMode) {
                    ForEach(TLSMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if server.hasCACertificate {
                row("CA certificate", .caCertificate) {
                    PathField(label: "CA certificate", path: $model.fields.server.caCertificatePath, prompt: "The ones macOS trusts", field: .caCertificate, focus: focus)
                }
            }
            FormRow("SSH") {
                Toggle("Connect through an SSH tunnel", isOn: $model.fields.server.usesSSH)
            }
            if server.usesSSH {
                FormRow("SSH host", hint: "Uses your ~/.ssh/config, agent and keys. Passwords are not supported.", problems: [model.problems[.sshHost], model.problems[.sshPort]]) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                        field("SSH host", $model.fields.server.sshHost, .sshHost)
                        Text("Port").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
                        field("SSH port", $model.fields.server.sshPort, .sshPort, prompt: "22").frame(width: 64)
                    }
                }
                .id(FormField.sshHost)
                row("SSH user", .sshUsername) { field("SSH user", $model.fields.server.sshUsername, .sshUsername, prompt: "From ~/.ssh/config") }
                row("SSH key", .sshIdentityFile) {
                    PathField(label: "SSH key", path: $model.fields.server.sshIdentityFile, prompt: "From ~/.ssh/config", field: .sshIdentityFile, focus: focus)
                }
            }
            row("Parameters", .parameters) { ParameterList(parameters: $model.fields.server.parameters) }
        }
    }

    private func row(_ label: String, _ field: FormField, @ViewBuilder content: () -> some View) -> some View {
        FormRow(label, problems: [model.problems[field]], content: content).id(field)
    }

    private func field(_ label: String, _ text: Binding<String>, _ field: FormField, prompt: String = "") -> some View {
        RowTextField(label, text: text, prompt: prompt).focused(focus, equals: field)
    }
}

/// The path of a file, typed or chosen.
private struct PathField: View {
    let label: String
    @Binding var path: String
    let prompt: String
    let field: FormField
    var focus: FocusState<FormField?>.Binding
    @State private var isChoosing = false

    var body: some View {
        HStack(spacing: Spacing.small) {
            RowTextField(label, text: $path, prompt: prompt).focused(focus, equals: field)
            Button("Choose…") { isChoosing = true }
                .accessibilityLabel("Choose \(label)")
                .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.item]) { result in
                    if case .success(let url) = result { path = url.path(percentEncoded: false) }
                }
                .fileDialogBrowserOptions(.includeHiddenFiles)
        }
    }
}

/// Parameters of the connection string that the form has no field for (CON-4).
private struct ParameterList: View {
    @Binding var parameters: [ServerFields.Parameter]
    @State private var visibleSecrets: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            ForEach($parameters) { $parameter in
                HStack(spacing: Spacing.small) {
                    RowTextField("Parameter name", text: $parameter.key, prompt: "Name").frame(width: 150)
                    if parameter.isSecret {
                        SecretField(label: "Value of \(parameter.key)", text: $parameter.value, isVisible: isVisible(parameter.id))
                    } else {
                        RowTextField("Value of \(parameter.key)", text: $parameter.value, prompt: "Value")
                    }
                    Button("Remove \(parameter.key)", systemImage: "minus.circle") { parameters.removeAll { $0.id == parameter.id } }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(width: 24, height: 24)
                        .help("Remove")
                }
            }
            Button("Add parameter", systemImage: "plus") { parameters.append(ServerFields.Parameter()) }.controlSize(.small)
        }
    }

    private func isVisible(_ id: UUID) -> Binding<Bool> {
        Binding(get: { visibleSecrets.contains(id) }, set: { if $0 { visibleSecrets.insert(id) } else { visibleSecrets.remove(id) } })
    }
}

extension TLSMode {
    var displayName: String {
        switch self {
        case .disable: "Off"
        case .prefer: "If available"
        case .require: "Required"
        case .verifyCA: "Required, check the certificate"
        case .verifyFull: "Required, check the certificate and the host"
        }
    }

    var explanation: String {
        switch self {
        case .disable: "Everything travels in clear text, the password included."
        case .prefer: "Continues in clear text if the server has no TLS."
        case .require: "Encrypted, but another server could take the place of yours."
        case .verifyCA: "Encrypted, with a certificate signed by an authority you trust."
        case .verifyFull: "Encrypted, and the certificate must belong to this host. The safest option."
        }
    }
}
