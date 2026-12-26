import DBAgent
import DBCore
import Foundation

/// Who asks, in words for the user (APR-2). The names prove nothing: a process can call itself anything.
struct Requester: Sendable, Hashable {
    private static let shells: Set = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh"]
    private static let maximumSpokenLength = 40

    /// The program behind the request, for example `claude`: the closest one that is not a plain shell.
    let name: String
    /// The process with that name.
    let process: PeerProcess?
    /// From that program out to the app: `claude › zsh › Terminal`. `nil` when it would only repeat the name.
    let chain: String?
    /// Every process, with the CLI and the shells that started it.
    let fullChain: String
    /// The outermost process, usually an app with a window.
    let outermost: PeerProcess?
    let folder: String?

    /// Where the name cannot be cut by its width. A process can call itself a whole sentence.
    var shortName: String { Self.short(name) }
    static func short(_ name: String) -> String { name.count > maximumSpokenLength ? "\(name.prefix(maximumSpokenLength - 1))…" : name }

    init(_ peer: PeerIdentity) {
        // Everyone asks through the CLI, so its name says nothing.
        let asksThroughCLI = peer.chain.count > 1 && peer.chain[0].name == AppIdentity.cliName
        let processes = asksThroughCLI ? Array(peer.chain.dropFirst()) : peer.chain
        let start = processes.firstIndex { !Self.shells.contains($0.name) } ?? max(processes.count - 1, 0)
        let visible = processes.dropFirst(start)
        process = visible.first
        name = process?.name ?? "An unknown process"
        chain = visible.count > 1 ? Self.joined(visible) : nil
        fullChain = Self.joined(peer.chain[...])
        outermost = processes.last
        folder = peer.workingDirectory.map { ($0 as NSString).abbreviatingWithTildeInPath }
    }

    private static func joined(_ processes: ArraySlice<PeerProcess>) -> String { processes.map(\.name).joined(separator: " › ") }
}
