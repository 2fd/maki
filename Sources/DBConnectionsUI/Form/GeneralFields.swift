import DBCore
import DBDesign
import SwiftUI

/// Where the database is, who connects, and how the connection looks in the app.
struct GeneralFields: View {
    @Bindable var model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    var body: some View {
        FormSection(title: "General") {
            TextRow(label: "Name", field: .name, model: model, text: $model.fields.name, prompt: model.fields.effectiveName, focus: focus)
            FormRow("Service") { ServicePicker(kind: Binding(get: { model.kind }, set: { model.change(to: $0) })).centeredOnFirstRow() }
            PlaceFields(model: model, focus: focus)
            LoginRows(owner: .user, model: model, focus: focus)
            if model.fields.server.hasDatabase { database }
            FormRow("Environment") {
                Picker("Environment", selection: Binding(get: { model.fields.effectiveEnvironment }, set: { model.fields.environment = $0 })) {
                    ForEach(ConnectionEnvironment.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .buttonSizing(.flexible)
            }
            FormRow("Color") { ColorPicker(color: $model.fields.color).centeredOnLabel() }
            FieldRow("Group", .group, of: model) {
                HStack(spacing: Spacing.xSmall) {
                    RowTextField("Group", text: $model.fields.group, prompt: "Optional").focused(focus, equals: .group)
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

    private var database: some View {
        let isNumber = model.kind == .redis
        return FieldRow("Database", .database, of: model) {
            RowTextField(isNumber ? "Database number" : "Database", text: $model.fields.server.database, prompt: isNumber ? "0" : "Optional")
                .focused(focus, equals: .database)
                .frame(maxWidth: isNumber ? 80 : .infinity)
        }
    }
}

extension View {
    /// For the grid of services, whose label goes next to the icons at the top.
    fileprivate func centeredOnFirstRow() -> some View { alignmentGuide(.firstTextBaseline) { _ in 24 } }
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
