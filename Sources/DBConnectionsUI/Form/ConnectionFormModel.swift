import DBCore
import DBStore
import Foundation
import Observation

/// One use of the connection form: a new connection, or changes to a saved one.
@MainActor @Observable
public final class ConnectionFormModel: Identifiable {
    enum Test: Hashable {
        case idle, running
        case succeeded(ServerReport)
        case failed(FailureText)
    }

    /// What happened with the last connection string.
    enum Paste: Hashable {
        case none
        /// Notes of the parser, for the user to check.
        case applied(notes: [String])
        case failed(String)
    }

    var fields: ConnectionFields {
        didSet { if let testedServer, testedServer != fields.server { cancelTest() } }
    }
    /// Text in the field for connection strings. It may hold a password: it is emptied as soon as it was read.
    private(set) var pasteText = ""
    /// False hides text that was pasted but could not be read.
    var isPasteTextVisible = true
    private(set) var paste = Paste.none
    private(set) var isSaving = false
    /// Why the last save did not work.
    private(set) var saveFailure: FailureText?
    /// Set to move the focus. The view sets it back to `nil`.
    var focusRequest: FormField?
    var isPasswordVisible = false

    /// `nil` for a new connection.
    let original: ConnectionConfig?

    private var showsProblems = false
    private var test = Test.idle
    @ObservationIgnored private var testedServer: ServerFields?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var pastedName: String?
    @ObservationIgnored private let connectionID: UUID
    @ObservationIgnored private let repository: ConnectionRepository
    @ObservationIgnored private let sessions: any SessionProviding
    @ObservationIgnored private let clipboard: Clipboard
    @ObservationIgnored private let onFinish: @MainActor (_ saved: ConnectionConfig?, _ opens: Bool) -> Void

    /// - Parameter onFinish: called once, with `nil` when the user cancels.
    init(editing original: ConnectionConfig? = nil, repository: ConnectionRepository, sessions: any SessionProviding, clipboard: Clipboard,
         onFinish: @escaping @MainActor (_ saved: ConnectionConfig?, _ opens: Bool) -> Void) {
        self.original = original
        self.repository = repository
        self.sessions = sessions
        self.clipboard = clipboard
        self.onFinish = onFinish
        connectionID = original?.id ?? UUID()
        fields = original.map(ConnectionFields.init) ?? ConnectionFields()
        focusRequest = original == nil ? .connectionString : .name
    }

    // MARK: What the form shows

    var isNew: Bool { original == nil }
    var groups: [String] { repository.groups }
    var effectiveAlias: String { fields.effectiveAlias(among: otherAliases) }
    /// Empty until the user tries to test or save, so that nothing complains about a form that is still being filled in.
    var problems: [FormField: String] { showsProblems ? fields.problems(among: otherAliases) : [:] }
    var testState: Test { test }
    /// The user will have to confirm it with Touch ID on save (SEC-2).
    var raisesAgentAccess: Bool { fields.agentAccess.privilege > (original?.agentAccess ?? .readOnly).privilege }

    private var otherAliases: [String] { repository.all.filter { $0.id != connectionID }.map(\.alias) }

    // MARK: Connection strings

    /// Call it for every change of the field. Typing fills in the form live; pasted text is read and removed at once.
    func editPasteText(_ text: String) {
        let isPasted = isPaste(from: pasteText, to: text)
        pasteText = text
        guard !trimmed(text).isEmpty else {
            paste = .none
            isPasteTextVisible = true
            return
        }
        if isPasted { return read(text) }
        guard let parsed = try? ConnectionStringParser.parse(text) else { return }
        if case .failed = paste { read(text) } else { apply(parsed) }
    }

    /// The user finished typing in the field: Return, or the focus went elsewhere.
    func finishPasteText() {
        if !trimmed(pasteText).isEmpty { fill(from: pasteText) }
    }

    /// Fills in the form from pasted or dropped text, or says why it cannot.
    func read(_ text: String) {
        focusRequest = fill(from: text) ? .name : .connectionString
    }

    @discardableResult
    private func fill(from text: String) -> Bool {
        do {
            let parsed = try ConnectionStringParser.parse(text)
            apply(parsed)
            pasteText = ""
            paste = .applied(notes: notes(of: parsed))
            return true
        } catch {
            // Anything else may be a password or a private text that was in the clipboard by chance.
            pasteText = text.contains("://") && text.utf8.count <= 4096 ? text : ""
            isPasteTextVisible = false
            paste = .failed(FailureText(error).message)
            return false
        }
    }

    /// ⌘V anywhere in the form. False leaves the event to the focused text field.
    func handlePasteShortcut(in field: FormField?, isEditingText: Bool) -> Bool {
        let text = clipboard.read() ?? ""
        guard field == .connectionString || (ConnectionStringParser.canParse(text) && (text.contains("://") || !isEditingText)) else { return false }
        read(text)
        return true
    }

    func pasteAnother() {
        paste = .none
        focusRequest = .connectionString
    }

    func editHost(_ text: String) {
        let isPasted = isPaste(from: fields.server.host, to: text)
        // A connection string pasted here would leave its password in sight.
        if isPasted, text.contains("://") { return read(text) }
        fields.server.host = text
        if isPasted { fields.server.separatePort() }
    }

    /// Typing adds one character at a time.
    private func isPaste(from old: String, to new: String) -> Bool {
        let start = new.commonPrefix(with: old).count
        let end = zip(new.dropFirst(start).reversed(), old.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        return new.count - start - end > 1
    }

    private func apply(_ parsed: ParsedConnection) {
        var fields = fields
        fields.server = ServerFields(parsed.config)
        // A connection string cannot carry the tunnel, so its absence says nothing.
        fields.server.copyTunnel(from: self.fields.server)
        if trimmed(fields.name).isEmpty || fields.name == pastedName {
            fields.name = parsed.config.name
            pastedName = parsed.config.name
        }
        self.fields = fields
    }

    /// The parser does not know that the user already chose an environment.
    private func notes(of parsed: ParsedConnection) -> [String] {
        guard fields.environment != nil else { return parsed.notes }
        return parsed.notes.filter { !$0.contains("It is set to \(parsed.config.environment.displayName)") }
    }

    // MARK: Test

    func runTest() {
        guard let config = validated() else { return }
        cancelTest()
        testedServer = fields.server
        test = .running
        testTask = Task { [sessions] in
            let outcome: Test
            do { outcome = .succeeded(try await ConnectionTest.run(config, with: sessions)) } catch { outcome = .failed(FailureText(error)) }
            // Cancelled when the user stopped it or changed the server, maybe to start another one.
            if !Task.isCancelled { test = outcome }
        }
    }

    func cancelTest() {
        testTask?.cancel()
        testTask = nil
        testedServer = nil
        test = .idle
    }

    // MARK: End

    /// - Parameter opens: also opens the connection.
    @discardableResult
    func save(opens: Bool = false) -> Task<Void, Never> {
        guard !isSaving, let config = validated() else { return Task {} }
        isSaving = true
        return Task {
            defer { isSaving = false }
            do {
                let saved = isNew ? try await repository.add(config) : try await repository.update(config)
                cancelTest()
                onFinish(saved, opens)
            } catch {
                saveFailure = FailureText(error)
            }
        }
    }

    func cancel() {
        guard !isSaving else { return }
        cancelTest()
        onFinish(nil, false)
    }

    /// The connection, or `nil` after pointing at the first problem.
    private func validated() -> ConnectionConfig? {
        saveFailure = nil
        if paste == .none, !trimmed(pasteText).isEmpty {
            // Return in that field would otherwise use values that the user has not seen yet.
            read(pasteText)
            return nil
        }
        showsProblems = true
        let problems = problems
        focusRequest = FormField.allCases.first { problems[$0] != nil }
        return fields.config(id: connectionID, among: otherAliases)
    }
}

extension ServerFields {
    fileprivate mutating func copyTunnel(from other: ServerFields) {
        usesSSH = other.usesSSH
        sshHost = other.sshHost
        sshPort = other.sshPort
        sshUsername = other.sshUsername
        sshIdentityFile = other.sshIdentityFile
    }
}
