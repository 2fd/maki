import DBCore
import DBDesign
import SwiftUI

/// The form for new and saved connections (CON-5). `ConnectionsView` shows it as a sheet.
public struct ConnectionForm: View {
    @Bindable private var model: ConnectionFormModel
    @FocusState private var focus: FormField?

    public init(_ model: ConnectionFormModel) { self.model = model }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.large) {
                        GeneralFields(model: model, focus: $focus)
                        if model.kind != .sqlite, model.kind != .d1 {
                            Divider()
                            TransportFields(model: model, focus: $focus)
                        }
                        Divider()
                        AgentFields(model: model, focus: $focus)
                    }
                    .padding(Spacing.large)
                }
                .onChange(of: model.focusRequest, initial: true) { _, field in
                    guard let field else { return }
                    model.focusRequest = nil
                    focus = field
                    if field != .connectionString { withAnimation { scroll.scrollTo(field) } }
                }
            }
            Divider()
            ConnectionFormFooter(model: model)
        }
        .background(PasteShortcut { model.handlePasteShortcut(in: focus, isEditingText: $0) })
        .dropDestination(for: DroppedItem.self) { items, _ in
            guard let item = items.first else { return false }
            model.take(item)
            return true
        }
        .onChange(of: focus) { old, _ in
            if old == .connectionString { model.finishPasteText() }
        }
        .disabled(model.isSaving)
        .frame(width: 600)
        .frame(minHeight: 420, idealHeight: 720)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            Text(model.isNew ? "New connection" : "Edit connection")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            PasteSection(model: model, focus: $focus)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.large)
    }
}
