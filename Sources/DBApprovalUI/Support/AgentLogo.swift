import AppKit
import DBAgent
import SwiftUI

/// The logo of a known agent. It says as much as the name of the process: any program can call itself like that, so it proves nothing (APR-2).
///
/// Agents that are apps, or that run inside one, also have the icon of the app, which macOS knows (see `ProcessIcon`).
struct AgentLogo: Sendable, Hashable {
    let title: String
    /// Under the drawing, which is white.
    let color: UInt32
    private let isEvenOdd: Bool
    let paths: String

    /// The names are the ones of `PeerInspector`: `claude`, `claude (2.1.0)`, `node gemini`, `python3.12 hermes`, `node index.js`.
    init?(_ process: PeerProcess) {
        guard let logo = Self.program(process.name).flatMap({ Self.known[$0] }) else { return nil }
        self = logo
    }

    init(_ title: String, _ color: UInt32, isEvenOdd: Bool = false, _ paths: String) { (self.title, self.color, self.isEvenOdd, self.paths) = (title, color, isEvenOdd, paths) }

    private static let runtimes: Set = ["node", "bun", "deno", "python"]

    /// The whole name of the program, and not a part of it: `not-claude` is another one.
    static func program(_ name: String) -> String? {
        let words = name.lowercased().split(separator: " ")
        guard let first = words.first.map(String.init) else { return nil }
        guard runtimes.contains(first.prefix { !$0.isNumber && $0 != "." }.description), words.count > 1 else { return first }
        // `claude (node)` has the runtime last, and this is `node claude.js`.
        return words[1].split(separator: ".").first.map(String.init)
    }

    @MainActor var image: NSImage? {
        if let image = Self.images[self] { return image }
        let shapes = paths.split(separator: "|").map { "<path d=\"\($0)\"/>" }.joined()
        let image = NSImage(data: Data("""
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="#fff" fill-rule="\(isEvenOdd ? "evenodd" : "nonzero")">\(shapes)</svg>
            """.utf8))
        Self.images[self] = image
        return image
    }
    @MainActor private static var images: [AgentLogo: NSImage] = [:]

    /// By the name of the command.
    static let known: [String: AgentLogo] = [
        "claude": claude, "codex": codex, "gemini": gemini, "agy": antigravity, "antigravity": antigravity, "cursor-agent": cursor, "copilot": copilot, "opencode": openCode,
        "kilo": kilo, "kilocode": kilo, "pi": pi, "cline": cline, "hermes": hermes, "openclaw": openClaw, "openhands": openHands, "goose": goose, "qwen": qwen, "amp": amp,
        "kiro-cli": kiro, "junie": junie, "grok": grok, "kimi": kimi, "vibe": mistral, "devin": devin,
    ]
}
