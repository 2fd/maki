import CryptoKit
import DBCore
import Foundation
import RegexBuilder

/// The skill that teaches agents to use the tool (CLI-8). `skills/makisql/SKILL.md` is the only place where it is written: `makisql guide` prints
/// the same text without its front matter, for agents that do not have the skill.
enum AgentSkill {
    static let name = AppIdentity.cliName
    static let text = text(for: AppIdentity.channel)

    static func text(for channel: AppIdentity.Channel) -> String { channel == .prod ? source : swappingChannels(in: source) }

    /// What follows the front matter.
    static let guide = String(text[(text.firstRange(of: "\n---\n\n")?.upperBound ?? text.startIndex)...])

    /// Each name of a channel becomes the one of the other, so a sentence about both is right in both.
    private static func swappingChannels(in text: String) -> String {
        text.replacing(/\b(?<name>makisql|Maki|dev\.frami\.maki)(?<suffix>-nightly| Nightly|\.nightly)?\b/) { match in
            guard match.output.suffix == nil else { return String(match.output.name) }
            return match.output.name + (match.output.name == "makisql" ? "-nightly" : match.output.name == "Maki" ? " Nightly" : ".nightly")
        }
    }
}

/// The text that is installed, with a mark in its front matter that tells later if somebody changed it.
enum SealedSkill {
    enum Origin { case current, otherVersion, edited }

    /// Every version has to read the marks of the others, so its form cannot change.
    private static var mark: Regex<(Substring, Substring)> {
        Regex {
            "metadata:\n  installed-by: \(AgentSkill.name)\n  sha256: \""
            Capture { Repeat(count: 64) { CharacterClass("0"..."9", "a"..."f") } }
            "\"\n"
        }
    }

    static func seal(_ text: String) -> String {
        guard let end = text.firstRange(of: "\n---\n") else { return text }
        let place = text.index(after: end.lowerBound)
        return text[..<place] + "metadata:\n  installed-by: \(AgentSkill.name)\n  sha256: \"\(digest(text))\"\n" + text[place...]
    }

    /// `nil` when it is not from this app.
    static func origin(of contents: String) -> Origin? {
        // A copy made by hand. There is nothing to lose in it, and it needs the mark.
        if contents == AgentSkill.text { return .otherVersion }
        guard let mark = contents.firstMatch(of: mark) else { return nil }
        let text = String(contents[..<mark.range.lowerBound] + contents[mark.range.upperBound...])
        guard digest(text) == mark.output.1 else { return .edited }
        return text == AgentSkill.text ? .current : .otherVersion
    }

    private static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}
