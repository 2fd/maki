import DBCore
import Foundation

public enum SkillInstallerError: Error, Sendable, Hashable {
    /// Somebody changed the file after it was installed.
    case edited(path: String)
    /// Something that this app did not put there has the name of the skill.
    case blocked(path: String)
    case failed(path: String, reason: String)
}

extension SkillInstallerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .edited(let path): "“\(path)” was edited after it was installed. Nothing was changed."
        case .blocked(let path): "“\(path)” already exists, and \(AppIdentity.appName) did not install it. Nothing was changed."
        case .failed(let path, let reason): "“\(path)” could not be used: \(reason)."
        }
    }
}

/// Puts the skill for agents where they look for it (CLI-8). It changes and deletes only what it wrote itself.
///
/// The folder of skills may be anywhere, also behind a link of the user, but the links inside of it are never followed.
public struct SkillInstaller: Sendable {
    public enum State: Sendable, Hashable {
        case notInstalled
        case installed
        /// Nobody edited it, but it is not what this version installs: another version did it, or its link is missing.
        case outdated
        /// Installed by this app, and changed by somebody since then.
        case edited
        /// Something else has the name of the skill, or the folder cannot be read. The path says where.
        case blocked(path: String)
    }

    public enum Outcome: Sendable, Hashable { case installed, updated, unchanged }

    /// What agents read.
    public let file: URL
    /// The link for an agent that looks in another folder. `nil` when there is none, as in a folder that the user chose.
    public let link: URL?

    private let folder: URL
    private let linkFolder: URL?

    /// In `~/.agents/skills`, which several agents read, with a link in `~/.claude/skills`.
    public init(home: URL = .homeDirectory) { self.init(home: home, agent: .claudeCode) }

    /// - Parameter agent: the one of the link. `nil` for the file alone.
    init(home: URL, agent: SkillAgent?) {
        self.init(folder: home.appending(path: ".agents/skills", directoryHint: .isDirectory),
                  linkFolder: agent?.skills.map { home.appending(path: $0, directoryHint: .isDirectory) })
    }

    /// - Parameter folder: the one that has a folder for each skill, such as `.claude/skills` in a project.
    public init(folder: URL) { self.init(folder: folder.absoluteURL, linkFolder: nil) }

    private init(folder: URL, linkFolder: URL?) {
        self.folder = folder
        self.linkFolder = linkFolder
        file = folder.appending(path: AgentSkill.name, directoryHint: .isDirectory).appending(path: SkillFolder.fileName, directoryHint: .notDirectory)
        link = linkFolder?.appending(path: AgentSkill.name, directoryHint: .notDirectory)
    }

    public var state: State {
        do {
            let found = try inspect()
            return switch found.origin {
            case nil: .notInstalled
            case .edited: .edited
            case .otherVersion: .outdated
            case .current: found.link == .missing ? .outdated : .installed
            }
        } catch { return Self.state(error) }
    }

    /// For the agent of the link, which has nothing without it.
    var linkState: State {
        do {
            let found = try inspect()
            guard let origin = found.origin, found.link != .missing else { return .notInstalled }
            return switch origin {
            case .edited: .edited
            case .otherVersion: .outdated
            case .current: .installed
            }
        } catch { return Self.state(error) }
    }

    /// Both folders are the same one.
    var isJoined: Bool { linkFolder != nil && (try? inspect())?.link == .notNeeded }

    private static func state(_ error: SkillInstallerError) -> State {
        switch error {
        case .edited(let path), .blocked(let path), .failed(let path, _): .blocked(path: path)
        }
    }

    /// Creates the folders that do not exist. When it throws `edited` or `blocked`, nothing was changed.
    @discardableResult
    public func install(replacingEdits: Bool = false) throws(SkillInstallerError) -> Outcome {
        let found = try inspect()
        if found.origin == .edited, !replacingEdits { throw .edited(path: SkillFolder.path(file)) }
        guard found.origin != .current || found.link == .missing else { return .unchanged }

        let place = try SkillFolder(creating: folder), links = try createLinkFolder()
        if found.origin != .current { try place.write(SealedSkill.seal(AgentSkill.text), replacing: found.origin != nil) }
        if let links { try makeLink(in: links, to: place) }
        return found.origin == nil ? .installed : .updated
    }

    /// The link needs the file, but an edited one is as good as any other.
    func installLink() throws(SkillInstallerError) {
        guard try inspect().origin == .edited else {
            try install()
            return
        }
        if let links = try createLinkFolder() { try makeLink(in: links, to: try SkillFolder(creating: folder)) }
    }

    func removeLink() throws(SkillInstallerError) { if try inspect().link == .ours, let linkFolder { try SkillFolder(linkFolder)?.removeLink() } }

    private func createLinkFolder() throws(SkillInstallerError) -> SkillFolder? { if let linkFolder { try SkillFolder(creating: linkFolder) } else { nil } }

    /// It looks first, because creating the folders may have completed a link of the user.
    private func makeLink(in links: SkillFolder, to place: SkillFolder) throws(SkillInstallerError) { if try links.link(to: place, at: folder) == .missing { try links.createLink(to: place) } }

    /// Leaves the files that somebody else put in the folder of the skill.
    public func remove(discardingEdits: Bool = false) throws(SkillInstallerError) {
        let found = try inspect()
        if found.origin == .edited, !discardingEdits { throw .edited(path: SkillFolder.path(file)) }
        if found.link == .ours, let linkFolder { try SkillFolder(linkFolder)?.removeLink() }
        if found.origin != nil { try SkillFolder(folder)?.remove() }
    }

    private struct Found {
        /// `nil` when there is no file.
        var origin: SealedSkill.Origin?
        var link: SkillFolder.Link
    }

    /// Throws `blocked` when something else is there.
    private func inspect() throws(SkillInstallerError) -> Found {
        let place = try SkillFolder(folder), origin = try place?.origin()
        guard let linkFolder else { return Found(origin: origin, link: .notNeeded) }
        return Found(origin: origin, link: try SkillFolder(linkFolder)?.link(to: place, at: folder) ?? .missing)
    }
}
