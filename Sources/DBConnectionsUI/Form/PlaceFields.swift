import DBCore
import DBDesign
import SwiftUI

/// Where the database is. Each service says it in its own way.
struct PlaceFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var server: ServerFields { model.fields.server }

    var body: some View {
        switch model.kind {
        case .postgres, .mysql, .redis, .memcached, .turso: address
        case .mongodb: hosts
        case .sqlite: file
        case .d1: d1
        case .bigquery: project
        }
    }

    // MARK: Servers

    private var host: Binding<String> { Binding(get: { server.host }, set: { model.editHost($0) }) }

    private var address: some View {
        FormRow("Host", hint: hintOfHost, problems: [model.problems[.host], model.problems[.port]], isMissing: model.missingFields.contains(.host)) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                RowTextField("Host", text: host, prompt: model.kind == .turso ? "database-org.turso.io" : "").focused(focus, equals: .host)
                Text("Port").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
                RowTextField("Port", text: $model.fields.server.port, prompt: server.defaultPort.map(String.init) ?? "").focused(focus, equals: .port).frame(width: 64)
            }
        }
        .id(FormField.host)
    }

    private var hintOfHost: String? {
        let addresses = server.hostAddresses.filter { !$0.isEmpty }
        // The name alone would not say it, and the parameter is at the other end of the form.
        guard addresses.isEmpty else { return "It connects to \(displayable(addresses.joined(separator: ", "), limit: 200)), as the parameter “hostaddr” says." }
        return server.isSocket ? "A Unix socket of this Mac, which needs no TLS." : nil
    }

    private var hosts: some View {
        FieldRow(server.usesSRV ? "Host" : "Hosts", .host, of: model) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                RowTextField("Hosts", text: host, prompt: server.usesSRV ? "cluster.example.com" : "localhost:27017").focused(focus, equals: .host)
                Toggle("Find the servers through DNS (mongodb+srv)", isOn: $model.fields.server.usesSRV)
            }
        }
    }

    // MARK: Services

    @ViewBuilder private var file: some View {
        FieldRow("File", .file, of: model) {
            PathField(label: "File", path: $model.fields.server.file.path, prompt: "/Users/me/database.sqlite", field: .file, focus: focus) { model.takeDatabase($0) }
        }
        FormRow("Access") {
            VStack(alignment: .leading, spacing: Spacing.small) {
                Toggle("Open the file as read-only", isOn: $model.fields.server.file.isReadOnly)
                Toggle("Read without locks (immutable)", isOn: $model.fields.server.file.isImmutable)
                if server.file.isImmutable {
                    InlineMessage("If another app writes to the file, the results can be wrong.", tone: .warning)
                }
            }
        }
    }

    @ViewBuilder private var d1: some View {
        TextRow(label: "Account ID", field: .accountID, model: model, text: $model.fields.server.d1.accountID,
                hint: "In the address of the dashboard of Cloudflare, after dash.cloudflare.com/", focus: focus)
        TextRow(label: "Database ID", field: .databaseID, model: model, text: $model.fields.server.d1.databaseID,
                hint: "On the page of the database, next to its name", focus: focus)
    }

    @ViewBuilder private var project: some View {
        TextRow(label: "Project", field: .project, model: model, text: $model.fields.server.bigQuery.project, focus: focus)
        TextRow(label: "Dataset", field: .dataset, model: model, text: $model.fields.server.bigQuery.dataset, prompt: "Optional", focus: focus)
        TextRow(label: "Region", field: .location, model: model, text: $model.fields.server.bigQuery.location, prompt: "Chosen by BigQuery", width: 200, focus: focus)
        TextRow(label: "Billing project", field: .billingProject, model: model, text: $model.fields.server.bigQuery.billingProject,
                prompt: trimmed(server.bigQuery.project).isEmpty ? "The same project" : trimmed(server.bigQuery.project), hint: "Pays for the queries", focus: focus)
    }
}
