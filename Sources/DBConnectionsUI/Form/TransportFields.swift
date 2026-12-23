import DBCore
import DBDesign
import SwiftUI

/// How the bytes travel and what else the driver should know. For BigQuery, what they can cost.
struct TransportFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var server: ServerFields { model.fields.server }

    var body: some View {
        switch model.kind {
        case .turso: encryption
        case .bigquery: costs
        case .sqlite, .d1: EmptyView()
        case .postgres, .mysql, .redis, .memcached, .mongodb:
            FormSection(title: server.hasTransport ? "TLS and SSH" : "Advanced") {
                if server.hasTransport {
                    tls
                    ssh
                }
                parameters
            }
        }
    }

    // MARK: Servers

    @ViewBuilder private var tls: some View {
        FieldRow("TLS", .tls, of: model, hint: server.tlsMode.explanation) {
            Picker("TLS", selection: $model.fields.server.tlsMode) {
                ForEach(TLSMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        if server.hasCACertificate {
            FieldRow("CA certificate", .caCertificate, of: model) {
                PathField(label: "CA certificate", path: $model.fields.server.caCertificatePath, prompt: "The ones macOS trusts", field: .caCertificate, focus: focus)
            }
        }
        if server.hasClientCertificate { ClientCertificateRows(model: model, focus: focus) }
    }

    @ViewBuilder private var ssh: some View {
        FormRow("SSH") {
            Toggle("Connect through an SSH tunnel", isOn: $model.fields.server.usesSSH)
        }
        if server.usesSSH {
            FormRow("SSH host", hint: "Uses your ~/.ssh/config, agent and keys. Passwords are not supported.", problems: [model.problems[.sshHost], model.problems[.sshPort]]) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    RowTextField("SSH host", text: $model.fields.server.sshHost).focused(focus, equals: .sshHost)
                    Text("Port").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
                    RowTextField("SSH port", text: $model.fields.server.sshPort, prompt: "22").focused(focus, equals: .sshPort).frame(width: 64)
                }
            }
            .id(FormField.sshHost)
            TextRow(label: "SSH user", field: .sshUsername, model: model, text: $model.fields.server.sshUsername, prompt: "From ~/.ssh/config", focus: focus)
            FieldRow("SSH key", .sshIdentityFile, of: model) {
                PathField(label: "SSH key", path: $model.fields.server.sshIdentityFile, prompt: "From ~/.ssh/config", field: .sshIdentityFile, focus: focus)
            }
        }
    }

    private var parameters: some View {
        FieldRow("Parameters", .parameters, of: model) {
            ParameterList(parameters: $model.fields.server.parameters, problems: server.parameterProblems)
        }
    }

    // MARK: Services

    private var encryption: some View {
        FormSection(title: "Encryption") {
            FieldRow("TLS", .tls, of: model) {
                Toggle("Connect with TLS (https)", isOn: Binding(get: { server.tlsMode != .disable }, set: { model.fields.server.tlsMode = $0 ? .verifyFull : .disable }))
                if server.tlsMode == .disable, model.problems[.tls] == nil { InlineMessage("Everything travels in clear text. Use it only for a server of this Mac.", tone: .warning) }
            }
            FormRow("Database") { Toggle("The database is encrypted with its own key", isOn: $model.fields.server.usesEncryptionKey) }
            if server.usesEncryptionKey {
                SecretRow(label: "Encryption key", field: .encryptionKey, model: model, text: $model.fields.server.encryptionKey, focus: focus)
            }
        }
    }

    private var costs: some View {
        FormSection(title: "Cost") {
            FieldRow("Limit per query", .limit, of: model, hint: "BigQuery refuses a query that would read more, and does not charge for it.") {
                HStack(spacing: Spacing.small) {
                    RowTextField("Limit per query", text: $model.fields.limit.amount, prompt: "1").focused(focus, equals: .limit).frame(width: 80)
                    Picker("Unit of the limit", selection: $model.fields.limit.unit) {
                        ForEach(LimitFields.Unit.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if model.raisesLimit { InlineMessage("macOS will ask you to confirm the higher limit when you save.", tone: .info) }
            }
        }
    }
}

/// The certificate that this Mac shows to the server (PG-1).
private struct ClientCertificateRows: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var certificate: CertificateFields { model.fields.server.certificate }

    var body: some View {
        FormRow("Client certificate", problems: [model.problems[.clientCertificate]]) {
            if certificate.isEmpty {
                HStack(spacing: Spacing.small) {
                    ChooseButton(label: "client certificate", allowsSeveral: true) { model.takeCertificate($0) }
                    if named == nil { HintText("Only if the server asks for one") }
                }
            } else {
                ChosenFile(symbol: "person.text.rectangle", title: certificate.title, detail: detail, label: "client certificate", allowsSeveral: true) {
                    model.takeCertificate($0)
                } remove: {
                    model.fields.server.certificate = CertificateFields()
                }
                // The button that adds the other file is where the message says what is missing.
                if let problem = certificate.problem, model.problems[.clientCertificate] == nil {
                    HStack(spacing: Spacing.small) {
                        InlineMessage(problem, tone: .warning)
                        ChooseButton(label: "the other file") { model.takeCertificate($0) }.controlSize(.small)
                    }
                }
            }
            if let named { InlineMessage(named, tone: .warning) }
        }
        .id(FormField.clientCertificate)
        if certificate.isEncrypted {
            SecretRow(label: "Passphrase", field: .passphrase, model: model, text: $model.fields.server.certificate.passphrase, focus: focus)
        }
    }

    private var detail: String {
        let expiration = certificate.summary?.expiration.map { ($0 < .now ? "Expired " : "Expires ") + $0.formatted(date: .abbreviated, time: .omitted) }
        let key = certificate.identity == nil ? "not complete yet" : "with its private key"
        return expiration.map { "\($0), \(key)" } ?? key.prefix(1).uppercased() + key.dropFirst()
    }

    /// The names of the files come from the text that was pasted.
    private var named: String? {
        guard let files = model.fields.server.namedCertificate else { return nil }
        let names = [files.certificate, files.privateKey].compactMap(\.self).map { "“\(displayable(String($0.split(separator: "/").last ?? ""), limit: 60))”" }
        return "The connection string asks for \(names.joined(separator: " and ")). Choose \(names.count == 1 ? "that file" : "both files")."
    }
}

/// Parameters of the connection string that the form has no field for (CON-4).
private struct ParameterList: View {
    @Binding var parameters: [ServerFields.Parameter]
    /// By name: the ones that must be resolved before connecting (SVC-2).
    let problems: [String: String]
    @State private var visibleSecrets: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            ForEach($parameters) { $parameter in
                VStack(alignment: .leading, spacing: Spacing.xSmall) {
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
                    if let problem = problems[trimmed(parameter.key)] { InlineMessage(problem, tone: .warning) }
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
