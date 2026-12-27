import DBCore
import Foundation

/// An agent that the settings know by its name, and where it looks for skills (CLI-8).
public struct SkillAgent: Sendable, Hashable, Identifiable {
    public let name: String
    /// A folder of its own in the home folder, which says that the user has it.
    let home: String
    /// `nil` when it reads the shared one, `~/.agents/skills`.
    let skills: String?

    public var id: String { name }

    static let claudeCode = SkillAgent(name: "Claude Code", home: ".claude", skills: ".claude/skills")

    /// As their documentations say in December 2026.
    static let all = [
        claudeCode,
        SkillAgent(name: "Cline", home: ".cline", skills: ".cline/skills"),
        SkillAgent(name: "Codex", home: ".codex", skills: nil),
        SkillAgent(name: "Cursor", home: ".cursor", skills: nil),
        SkillAgent(name: "Gemini CLI", home: ".gemini", skills: nil),
        SkillAgent(name: "Antigravity", home: ".gemini/config", skills: nil),
        SkillAgent(name: "OpenCode", home: ".config/opencode", skills: nil),
        SkillAgent(name: "GitHub Copilot", home: ".copilot", skills: nil),
        SkillAgent(name: "Goose", home: ".config/goose", skills: nil),
        SkillAgent(name: "Kiro", home: ".kiro", skills: nil),
        SkillAgent(name: "Devin", home: ".config/devin", skills: nil),
    ]
}

/// The skill for all the agents of the user: a single file in `~/.agents/skills`, which most of them read, and a link to it for each one of the others.
public struct SkillPlaces: Sendable {
    public enum Place: Sendable, Hashable, Identifiable {
        /// The file.
        case shared
        case link(SkillAgent)
        public var id: Self { self }
    }

    /// What agents read.
    public var file: URL { shared.file }
    private let home: URL
    private let shared: SkillInstaller

    public init(home: URL = .homeDirectory) {
        self.home = home
        shared = SkillInstaller(home: home, agent: nil)
    }

    /// The ones of this Mac. Claude Code is always there, because `makisql skill install` makes its link too.
    public var all: [Place] { [.shared] + SkillAgent.all.filter { $0.skills != nil && ($0 == .claudeCode || isHere($0)) }.map(Place.link) }

    /// The agents of this Mac that read the shared folder.
    public var readers: [String] { SkillAgent.all.filter { $0.skills == nil && isHere($0) }.map(\.name) }

    /// Where the skill is, or would be.
    public func folder(of place: Place) -> URL { installer(place).link ?? file.deletingLastPathComponent() }

    public func state(of place: Place) -> SkillInstaller.State {
        switch place {
        case .shared: shared.state
        case .link: installer(place).linkState
        }
    }

    /// The user joined both folders, so there is no link to make or to remove.
    public func isJoined(_ place: Place) -> Bool { place != .shared && installer(place).isJoined }

    /// A link needs the file, so it is written or updated too. One that somebody edited stays as it is, unless the user says so in its own place.
    public func install(at place: Place, replacingEdits: Bool = false) throws(SkillInstallerError) {
        switch place {
        case .shared: try shared.install(replacingEdits: replacingEdits)
        case .link: try installer(place).installLink()
        }
    }

    /// Without the file, the links lead nowhere, so they go with it.
    public func remove(from place: Place, discardingEdits: Bool = false) throws(SkillInstallerError) {
        guard place == .shared else { return try installer(place).removeLink() }
        if shared.state != .edited || discardingEdits {
            // Something of somebody else that is in the place of a link stays, and does not matter for the file.
            for agent in SkillAgent.all where agent.skills != nil { try? installer(.link(agent)).removeLink() }
        }
        try shared.remove(discardingEdits: discardingEdits)
    }

    private func isHere(_ agent: SkillAgent) -> Bool { FileManager.default.fileExists(atPath: SkillFolder.path(home.appending(path: agent.home))) }

    private func installer(_ place: Place) -> SkillInstaller {
        switch place {
        case .shared: shared
        case .link(let agent): SkillInstaller(home: home, agent: agent)
        }
    }
}
