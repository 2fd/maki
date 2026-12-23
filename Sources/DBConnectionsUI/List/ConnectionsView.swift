import DBCore
import DBDesign
import DBStore
import SwiftUI

/// The content of the connections window: what to do on the left, the saved connections on the right.
///
/// Meant for one window with a hidden title bar. It loads the connections when it appears for the first time.
public struct ConnectionsView: View {
    @Bindable private var model: ConnectionsModel
    @State private var isDropTarget = false

    public init(_ model: ConnectionsModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            BrandPanel(model: model).frame(width: 224)
            Divider().ignoresSafeArea()
            ConnectionList(model: model)
        }
        .frame(minWidth: 720, minHeight: 420)
        .background(PasteShortcut(action: model.handlePasteShortcut))
        .dropDestination(for: DroppedItem.self) { items, _ in
            guard let item = items.first else { return false }
            model.newConnection(from: item)
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay { if isDropTarget { DropHint() } }
        .task { await model.start() }
        .sheet(item: Binding(get: { model.form }, set: { if $0 == nil { model.form?.cancel() } })) { ConnectionForm($0) }
        .modifier(Questions(model: model))
    }
}

/// Alerts of the window. They keep the standard look, because they stop the user.
private struct Questions: ViewModifier {
    @Bindable var model: ConnectionsModel

    func body(content: Content) -> some View {
        content
            .alert(model.question?.title ?? "", isPresented: Binding(get: { model.question != nil }, set: { if !$0 { model.question = nil } }),
                   presenting: model.question) { question in
                Button(question.confirmation, role: question.isDestructive ? .destructive : nil) { Task { await model.confirm(question) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .alert("The change was not made", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
                   presenting: model.failure) { _ in } message: { Text($0) }
    }
}

extension ConnectionsModel.Question {
    var title: String {
        switch self {
        case .delete(let connection): "Delete “\(connection.name)”?"
        case .copyWithPassword(let connection): "Copy “\(connection.name)” with its \(connection.serviceKind.secretName)?"
        }
    }

    var message: String {
        switch self {
        case .delete: "Its settings, login and saved queries are deleted from this Mac. The database does not change."
        case .copyWithPassword(let connection): "Every app on this Mac can read the clipboard. The \(connection.serviceKind.secretName) stays there until you copy something else."
        }
    }

    var confirmation: String {
        switch self {
        case .delete: "Delete connection"
        case .copyWithPassword(let connection): "Copy with \(connection.serviceKind.secretName)"
        }
    }

    var isDestructive: Bool { if case .delete = self { true } else { false } }
}

/// The name of the app and the two ways to add a connection.
private struct BrandPanel: View {
    let model: ConnectionsModel

    var body: some View {
        VStack(spacing: Spacing.large) {
            Spacer()
            VStack(spacing: Spacing.xSmall) {
                Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage()).resizable().frame(width: 88, height: 88).accessibilityHidden(true)
                Text(AppIdentity.appName).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                Text("Version \(AppIdentity.version)").font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
            }
            VStack(spacing: Spacing.small) {
                Button("New connection", systemImage: "plus", action: model.newConnection)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("n", modifiers: .command)
                Button("Paste connection string", systemImage: "doc.on.clipboard", action: model.pasteConnectionString)
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .buttonSizing(.flexible)
            Spacer()
            Text("Press ⌘V to paste a connection string, or drop a database file, a key or a .env file in this window")
                .font(.system(size: 11))
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(Spacing.large)
        .frame(maxHeight: .infinity)
        .background(Palette.surfaceBar)
    }
}

struct DropHint: View {
    var body: some View {
        Label("Drop to fill in a new connection", systemImage: "arrow.down.doc")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Palette.text)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.surface)
            .overlay { Rectangle().strokeBorder(.tint, lineWidth: 3).ignoresSafeArea() }
            .allowsHitTesting(false)
    }
}
