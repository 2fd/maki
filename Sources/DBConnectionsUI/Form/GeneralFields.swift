import DBCore
import DBDesign
import SwiftUI

/// Where the server is, who connects, and how the connection looks in the app.
struct GeneralFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    private var server: ServerFields { model.fields.server }

    var body: some View {
        FormSection(title: "General") {
            row("Name", .name) {
                field("Name", $model.fields.name, .name, prompt: model.fields.effectiveName)
            }
            FormRow("Engine") { EnginePicker(engine: Binding(get: { server.engine }, set: { model.fields.server.change(to: $0) })).centeredOnLabel() }
            address
            if server.hasCredentials {
                row("User", .username) { field("User", $model.fields.server.username, .username) }
                row("Password", .password) {
                    SecretField(label: "Password", text: $model.fields.server.password, isVisible: $model.isPasswordVisible)
                        .focused(focus, equals: .password)
                }
            }
            if server.hasDatabase {
                row("Database", .database) {
                    field(server.engine == .redis ? "Database number" : "Database", $model.fields.server.database, .database, prompt: server.engine == .redis ? "0" : "")
                        .frame(maxWidth: server.engine == .redis ? 80 : .infinity)
                }
            }
            FormRow("Environment") {
                Picker("Environment", selection: Binding(get: { model.fields.effectiveEnvironment }, set: { model.fields.environment = $0 })) {
                    ForEach(ConnectionEnvironment.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .buttonSizing(.flexible)
            }
            FormRow("Color") { ColorPicker(color: $model.fields.color).centeredOnLabel() }
            row("Group", .group) {
                HStack(spacing: Spacing.xSmall) {
                    field("Group", $model.fields.group, .group)
                    if !model.groups.isEmpty {
                        Menu("Existing groups", systemImage: "chevron.down") {
                            ForEach(model.groups, id: \.self) { group in Button(group) { model.fields.group = group } }
                        }
                        .labelStyle(.iconOnly)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Existing groups")
                    }
                }
            }
        }
    }

    @ViewBuilder private var address: some View {
        let host = Binding(get: { server.host }, set: { model.editHost($0) })
        if server.engine == .mongodb {
            row(server.usesSRV ? "Host" : "Hosts", .host) {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    field("Hosts", host, .host, prompt: server.usesSRV ? "cluster.example.com" : "localhost:27017")
                    Toggle("Find the servers through DNS (mongodb+srv)", isOn: $model.fields.server.usesSRV)
                }
            }
        } else {
            FormRow("Host", problems: [model.problems[.host], model.problems[.port]]) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    field("Host", host, .host)
                    Text("Port").foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
                    field("Port", $model.fields.server.port, .port, prompt: String(server.engine.defaultPort)).frame(width: 64)
                }
            }
            .id(FormField.host)
        }
    }

    private func row(_ label: String, _ field: FormField, @ViewBuilder content: () -> some View) -> some View {
        FormRow(label, problems: [model.problems[field]], content: content).id(field)
    }

    private func field(_ label: String, _ text: Binding<String>, _ field: FormField, prompt: String = "") -> some View {
        RowTextField(label, text: text, prompt: prompt).focused(focus, equals: field)
    }
}

/// All the engines in sight, because the choice changes the rest of the form.
private struct EnginePicker: View {
    @Binding var engine: Engine

    var body: some View {
        HStack(spacing: Spacing.small) {
            ForEach(Engine.allCases) { option in
                let isSelected = option == engine
                Button { engine = option } label: {
                    VStack(spacing: Spacing.xSmall) {
                        EngineIcon(option, size: 24)
                        Text(option.displayName).font(.system(size: 11, weight: isSelected ? .semibold : .regular)).foregroundStyle(Palette.text)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.small)
                    .background(isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(Palette.surfaceAlternate), in: .rect(cornerRadius: Metrics.cornerRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: Metrics.cornerRadius)
                            .strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Palette.separator), lineWidth: isSelected ? 1.5 : 1)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityRepresentation {
            Picker("Engine", selection: $engine) { ForEach(Engine.allCases) { Text($0.displayName).tag($0) } }
        }
    }
}

private struct ColorPicker: View {
    @Binding var color: ConnectionColor

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            ForEach(ConnectionColor.allCases, id: \.self) { option in
                Button { color = option } label: {
                    Circle()
                        .fill(option.themeColor)
                        .frame(width: 16, height: 16)
                        .overlay {
                            if option == color { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Palette.surface) }
                        }
                        .frame(width: 24, height: 24)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .help(option.displayName)
            }
        }
        .accessibilityRepresentation {
            Picker("Color", selection: $color) { ForEach(ConnectionColor.allCases, id: \.self) { Text($0.displayName).tag($0) } }
        }
    }
}
