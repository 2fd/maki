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
    /// The link for Claude Code. `nil` when the user chose the folder.
    public let link: URL?

    private let folder: URL
    private let linkFolder: URL?

    /// In `~/.agents/skills`, which several agents read, with a link in `~/.claude/skills`.
    public init(home: URL = .homeDirectory) {
        self.init(folder: home.appending(path: ".agents/skills", directoryHint: .isDirectory),
                  linkFolder: home.appending(path: ".claude/skills", directoryHint: .isDirectory))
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
        } catch {
            return switch error {
            case .edited(let path), .blocked(let path), .failed(let path, _): .blocked(path: path)
            }
        }
    }

    /// Creates the folders that do not exist. When it throws `edited` or `blocked`, nothing was changed.
    @discardableResult
    public func install(replacingEdits: Bool = false) throws(SkillInstallerError) -> Outcome {
        let found = try inspect()
        if found.origin == .edited, !replacingEdits { throw .edited(path: SkillFolder.path(file)) }
        guard found.origin != .current || found.link == .missing else { return .unchanged }

        let place = try SkillFolder(creating: folder)
        let links: SkillFolder? = if let linkFolder { try SkillFolder(creating: linkFolder) } else { nil }
        if found.origin != .current { try place.write(SealedSkill.seal(AgentSkill.text), replacing: found.origin != nil) }
        // Asked again, because the first folder may have completed a link of the user to it.
        if let links, try links.link(to: place, at: folder) == .missing { try links.createLink(to: place) }
        return found.origin == nil ? .installed : .updated
    }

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
