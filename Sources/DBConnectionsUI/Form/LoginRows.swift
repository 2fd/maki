import DBCore
import DBDesign
import SwiftUI

/// How the user logs in, or how agents do when they have a login of their own (D13).
struct LoginRows: View {
    let owner: LoginOwner
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var kind: ServiceKind { model.kind }
    private var login: Binding<LoginFields> { owner == .user ? $model.fields.server.login : $model.fields.agentLogin }
    private var method: LoginFields.Method { login.wrappedValue.method(for: kind) }

    /// Two logins can be in the form at the same time.
    private func name(_ label: String) -> String { owner == .user ? label : "Agent \(label.lowercased())" }
    /// Once is enough.
    private var showsCommand: Bool { owner == .user || model.fields.server.login.method(for: kind) != .gcloud }

    var body: some View {
        if kind.hasLogin {
            let methods = LoginFields.methods(for: kind)
            if methods.count > 1 {
                FormRow("Log in with", hint: method.explanation) {
                    Picker("Log in with", selection: Binding(get: { method }, set: { model.chooseMethod($0, for: owner) })) {
                        ForEach(methods, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .buttonSizing(.flexible)
                    if method == .gcloud, showsCommand { CommandText(text: GoogleCredentials.loginCommand, copy: model.copy) }
                }
            }
            switch method {
            case .password where kind.usesToken:
                SecretRow(label: name("Token"), field: owner.field(.token), model: model, text: login[tokenOf: kind], hint: owner == .user ? kind.hintOfToken : nil, focus: focus)
            case .password:
                username
                SecretRow(label: name("Password"), field: owner.field(.password), model: model, text: login.password, focus: focus)
            case .awsIAM:
                username
                text("AWS profile", .profile, login.profile, prompt: "Default")
                text("AWS region", .region, login.region, prompt: "From the host", width: 200)
            case .googleIAM:
                username
                text("Account", .account, login.account, prompt: "Active in gcloud")
            case .gcloud:
                if login.wrappedValue.hasQuotaProject { text("Quota project", .quotaProject, login.quotaProject, prompt: "From the login") }
                impersonation
            case .serviceAccountKey:
                key
                impersonation
            }
        }
    }

    private var username: some View { text(name("User"), .username, login.username, prompt: kind == .redis ? "default" : "") }

    private func text(_ label: String, _ field: LoginField, _ text: Binding<String>, prompt: String = "", width: CGFloat = .infinity) -> some View {
        TextRow(label: label, field: owner.field(field), model: model, text: text, prompt: prompt, width: width, focus: focus)
    }

    private var key: some View {
        FieldRow("Key file", owner.field(.key), of: model) {
            if let key = login.wrappedValue.key {
                ChosenFile(symbol: "key.horizontal", title: displayable(key.email, limit: 200), detail: key.keyID.isEmpty ? "With its private key" : "Key ID \(displayable(key.keyID, limit: 60))", label: "key file") {
                    if let url = $0.first { model.takeKey(url, for: owner) }
                } remove: {
                    login.wrappedValue.key = nil
                }
            } else {
                EmptyFile(text: "Drop the JSON key of a service account here", label: "key file") {
                    if let url = $0.first { model.takeKey(url, for: owner) }
                }
            }
        }
    }

    @ViewBuilder private var impersonation: some View {
        FormRow("Account") { Toggle("Act as a service account", isOn: login.impersonates) }
        if login.wrappedValue.impersonates {
            text("Service account", .impersonatedAccount, login.impersonatedAccount, prompt: "reader@project.iam.gserviceaccount.com")
        }
    }
}

extension LoginFields.Method {
    var displayName: String {
        switch self {
        case .password: "Password"
        case .awsIAM: "AWS IAM"
        case .googleIAM: "Google IAM"
        case .gcloud: "gcloud login"
        case .serviceAccountKey: "Key file"
        }
    }

    fileprivate var explanation: String? {
        switch self {
        case .password, .serviceAccountKey: nil
        case .awsIAM: "The AWS CLI of this Mac makes a new password for each connection. It is never stored."
        case .googleIAM: "For Cloud SQL, not for AlloyDB. The Google Cloud CLI of this Mac makes a new password for each connection. It is never stored."
        case .gcloud: "Uses the login of gcloud on this Mac. It is read in each connection, and never stored."
        }
    }
}

extension ServiceKind {
    fileprivate var hintOfToken: String {
        self == .d1 ? "An API token with only the permission D1. A Global API Key is not accepted." : "From “turso db tokens create”. A server of this Mac may need none."
    }
}
