import AppKit
import DBCore
import DBStore
import Foundation
import Observation
import SwiftUI

/// The connections window (CON-1, CON-7): search, selection, and everything that can be done with a connection.
///
/// Menus and other windows can call the same methods. Those that need the form show it in the window.
@MainActor @Observable
public final class ConnectionsModel {
    struct Section: Identifiable {
        /// `nil` for the connections without a group.
        let group: String?
        let connections: [ConnectionConfig]
        var id: String { group.map { "group:\($0)" } ?? "" }
    }

    /// Questions that wait for an answer.
    enum Question: Hashable {
        case delete(ConnectionConfig)
        case copyWithPassword(ConnectionConfig)
    }

    public var searchText = "" {
        didSet { selectVisible() }
    }
    public var selection: ConnectionConfig.ID?
    public private(set) var form: ConnectionFormModel?
    var question: Question?
    /// Why the last action did not work.
    var failure: String?
    /// A short confirmation that disappears by itself.
    private(set) var notice: String?

    /// A new order that is not saved yet.
    private var moved: (group: String?, ids: [ConnectionConfig.ID])?

    @ObservationIgnored let repository: ConnectionRepository
    @ObservationIgnored private let sessions: any SessionProviding
    @ObservationIgnored private let clipboard: Clipboard
    @ObservationIgnored private let onOpen: @MainActor (ConnectionConfig) -> Void
    @ObservationIgnored private let onDelete: @MainActor (ConnectionConfig.ID) async -> Void
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// - Parameters:
    ///   - repository: its authorizer confirms with biometrics when the user gives agents more access (SEC-2).
    ///   - sessions: opens the session of the Test button.
    ///   - onOpen: shows the window of a connection.
    ///   - onDelete: called after a connection was deleted. It must close the window of the connection and delete its saved
    ///     queries, as the question to the user says.
    public convenience init(repository: ConnectionRepository, sessions: any SessionProviding,
                            onOpen: @escaping @MainActor (ConnectionConfig) -> Void,
                            onDelete: @escaping @MainActor (ConnectionConfig.ID) async -> Void) {
        self.init(repository: repository, sessions: sessions, clipboard: .system, onOpen: onOpen, onDelete: onDelete)
    }

    init(repository: ConnectionRepository, sessions: any SessionProviding, clipboard: Clipboard,
         onOpen: @escaping @MainActor (ConnectionConfig) -> Void, onDelete: @escaping @MainActor (ConnectionConfig.ID) async -> Void) {
        self.repository = repository
        self.sessions = sessions
        self.clipboard = clipboard
        self.onOpen = onOpen
        self.onDelete = onDelete
    }

    // MARK: List

    /// Connections that match the search, by group, in the order that the user gave them. Those without a group go first.
    var sections: [Section] {
        let words = searchText.split(whereSeparator: \.isWhitespace)
        let matches = repository.all.filter { connection in words.allSatisfy { connection.matches($0) } }
        return Dictionary(grouping: matches, by: \.group)
            .map { group, connections in Section(group: group, connections: moved?.group == group ? connections.sorted(like: moved?.ids ?? []) : connections) }
            .sorted { first, second in
                guard let firstGroup = first.group, let secondGroup = second.group else { return first.group == nil && second.group != nil }
                return firstGroup.localizedStandardCompare(secondGroup) == .orderedAscending
            }
    }

    /// The window appeared. Reads the connections unless something else already did.
    func start() async {
        if repository.state == .idle { await load() } else { selectVisible() }
    }

    func load() async {
        await repository.load()
        selectVisible()
    }

    /// Moves the selection while the focus stays in the search field.
    func moveSelection(by step: Int) {
        let visible = sections.flatMap(\.connections).map(\.id)
        guard !visible.isEmpty else { return }
        let index = selection.flatMap(visible.firstIndex(of:)).map { $0 + step } ?? 0
        selection = visible[min(max(index, 0), visible.count - 1)]
    }

    private func selectVisible() {
        let visible = sections.flatMap(\.connections).map(\.id)
        if selection.map({ !visible.contains($0) }) ?? true { selection = visible.first }
    }

    /// Part of a group does not say where the rest goes.
    var canReorder: Bool { searchText.allSatisfy(\.isWhitespace) }

    /// The user dropped rows of a group in another place of it.
    @discardableResult
    func move(_ rows: IndexSet, to destination: Int, in section: Section) -> Task<Void, Never> {
        var ids = section.connections.map(\.id)
        ids.move(fromOffsets: rows, toOffset: destination)
        // The list has to change now: without this, the row would go back to its place until the order is saved.
        moved = (section.group, ids)
        return Task {
            await perform { try await repository.reorder(ids) }
            if moved?.ids == ids { moved = nil }
        }
    }

    // MARK: Actions

    public func open(_ id: ConnectionConfig.ID?) {
        if let connection = id.flatMap(repository.connection) { onOpen(connection) }
    }

    public func newConnection() { showForm() }

    public func edit(_ id: ConnectionConfig.ID) {
        if let connection = repository.connection(id) { showForm(editing: connection) }
    }

    public func duplicate(_ id: ConnectionConfig.ID) async {
        await perform { selection = try await repository.duplicate(id).id }
    }

    /// The repository confirms with biometrics when agents get more access (SEC-2).
    public func setPermission(_ permission: AgentPermission, for action: AgentAction, of id: ConnectionConfig.ID) async { await change(id) { $0.agentAccess[action] = permission } }

    /// An open window of the connection follows it at once.
    public func setSafeMode(_ mode: SafeMode, of id: ConnectionConfig.ID) async { await change(id) { $0.safeMode = mode } }

    /// The server only lets the user of `connection` read, so the agents that log in as that user stop having write access. It changes nothing if the
    /// connection was edited meanwhile and is not that one any more.
    public func limitAgents(of connection: ConnectionConfig) async {
        func isConcerned(_ current: ConnectionConfig) -> Bool {
            current.agentAccess.canChange && current.agentCredentials == nil && current.isSameTarget(as: connection) && current.hasSameLogin(as: connection)
        }
        guard let current = repository.connection(connection.id), isConcerned(current) else { return }
        await change(connection.id) { $0.agentAccess[.update] = .deny }
    }

    /// Asks the user first.
    public func delete(_ id: ConnectionConfig.ID) { question = repository.connection(id).map(Question.delete) }

    /// Leaves the password out, and says so.
    public func copyConnectionString(_ id: ConnectionConfig.ID) {
        guard let connection = repository.connection(id) else { return }
        clipboard.write(ConnectionStringFormatter.string(from: connection, includePassword: false), false)
        let missing = [connection.hasSecrets ? "the \(connection.serviceKind.secretName)" : nil, connection.ssh != nil ? "the SSH tunnel" : nil,
                       connection.tls.clientIdentity != nil ? "the client certificate" : nil].compactMap(\.self)
        show(notice: missing.isEmpty ? "Connection string copied"
            : "Connection string copied without \(missing.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))")
    }

    /// Asks the user first.
    public func copyConnectionStringWithPassword(_ id: ConnectionConfig.ID) {
        question = repository.connection(id).map(Question.copyWithPassword)
    }

    /// The user said yes.
    func confirm(_ question: Question) async {
        self.question = nil
        switch question {
        case .delete(let connection):
            await perform {
                try await repository.delete(connection.id)
                selectVisible()
                await onDelete(connection.id)
            }
        case .copyWithPassword(let connection):
            clipboard.write(ConnectionStringFormatter.string(from: connection, includePassword: true), true)
            show(notice: "Connection string copied with its \(connection.serviceKind.secretName)")
        }
    }

    // MARK: Paste

    /// Opens the form with the connection string of the clipboard, or with the reason why there is none (CON-1).
    public func pasteConnectionString() { newConnection(from: clipboard.read() ?? "") }

    /// Opens the form filled in from pasted text, or with the reason why it cannot be read.
    public func newConnection(from text: String) { showForm().read(text) }

    /// The same with something dropped: a text, a database file, the key of a service account, or a file such as `.env`.
    @discardableResult
    func newConnection(from item: DroppedItem) -> Task<Void, Never> { showForm().take(item) }

    /// ⌘V anywhere in the window. False leaves the event to the focused text field.
    func handlePasteShortcut(isEditingText: Bool) -> Bool {
        let text = clipboard.read() ?? ""
        if ConnectionStringParser.canParse(text) || (!isEditingText && text.contains("://")) {
            newConnection(from: text)
        } else if isEditingText {
            return false
        } else {
            show(notice: "The clipboard has no connection string")
        }
        return true
    }

    // MARK: -

    @discardableResult
    private func showForm(editing connection: ConnectionConfig? = nil) -> ConnectionFormModel {
        // What the user typed in an open form is not thrown away.
        if let form { return form }
        let form = ConnectionFormModel(editing: connection, repository: repository, sessions: sessions, clipboard: clipboard) { [weak self] saved, opens in
            guard let self else { return }
            form = nil
            guard let saved else { return }
            // The new connection must be in sight.
            if !sections.contains(where: { $0.connections.contains { $0.id == saved.id } }) { searchText = "" }
            selection = saved.id
            if opens { onOpen(saved) }
        }
        self.form = form
        return form
    }

    /// Changes one setting and leaves the rest as it is stored.
    private func change(_ id: ConnectionConfig.ID, _ edit: (inout ConnectionConfig) -> Void) async {
        guard let stored = repository.connection(id) else { return }
        var connection = stored
        edit(&connection)
        guard connection != stored else { return }
        do {
            try await repository.update(connection)
        } catch ConnectionRepositoryError.accessNotAuthorized {
            // The user has just said no, so an alert would only be in the way.
            show(notice: "\(stored.name) was not changed")
        } catch {
            failure = displayable(error.localizedDescription, limit: 1000)
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        do { try await action() } catch { failure = displayable(error.localizedDescription, limit: 1000) }
    }

    private func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }
}

private extension [ConnectionConfig] {
    func sorted(like ids: [ConnectionConfig.ID]) -> [ConnectionConfig] {
        let positions = Dictionary(ids.enumerated().map { ($1, $0) }) { first, _ in first }
        return sorted { positions[$0.id, default: .max] < positions[$1.id, default: .max] }
    }
}

extension ConnectionConfig {
    /// Place and database in one line, to tell connections apart.
    var address: String {
        var text = placeName
        if hosts.count > 1 { text += " and \(hosts.count - 1) more" }
        guard let database, !database.isEmpty else { return text }
        return engine == .redis ? "\(text), database \(database)" : "\(text) / \(database)"
    }

    /// True when a full connection string says more than the one without the password.
    var hasSecrets: Bool {
        ConnectionStringFormatter.string(from: self, includePassword: true) != ConnectionStringFormatter.string(from: self, includePassword: false)
    }

    fileprivate func matches(_ word: some StringProtocol) -> Bool {
        let texts = [name, group ?? "", alias, database ?? "", serviceKind.displayName, environment.displayName] + hosts.map(\.host) + [placeDetail]
        return texts.contains { $0.localizedStandardContains(word) }
    }
}
