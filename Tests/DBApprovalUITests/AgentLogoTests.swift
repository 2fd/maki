import AppKit
import DBAgent
import SwiftUI
import Testing
@testable import DBApprovalUI

struct AgentLogoTests {
    private func title(_ name: String) -> String? { AgentLogo(PeerProcess(pid: 1, name: name))?.title }

    @Test(arguments: [
        ("claude", "Claude"), ("claude (2.1.0)", "Claude"), ("Claude (node)", "Claude"), ("node gemini", "Gemini"), ("node gemini.js", "Gemini"), ("bun opencode", "OpenCode"),
        ("cursor-agent", "Cursor"), ("node copilot", "GitHub Copilot"), ("cline", "Cline"), ("codex", "Codex"), ("python3.12 hermes", "Hermes Agent"), ("kilo", "Kilo Code"), ("agy", "Antigravity"),
        // Another program, or nothing that says which one.
        ("not-claude", nil), ("claude-helper", nil), ("node index.js", nil), ("node", nil), ("python3.12", nil), ("python3.12 -m pytest", nil), ("pip", nil), ("zsh", nil), ("", nil), (" ", nil),
    ] as [(String, String?)])
    func aLogoIsForTheWholeName(_ name: String, _ expected: String?) { #expect(title(name) == expected) }

    /// macOS misreads the short form of the arcs, `a1 1 0 011 1`, and draws something else without saying so.
    @Test(arguments: AgentLogo.known.keys.sorted())
    func theArcsAreWrittenInFull(_ name: String) throws {
        let paths = try #require(AgentLogo.known[name]).paths
        for arc in paths.matches(of: /[aA]([^a-zA-Z|]*)/) {
            let numbers = arc.1.split { $0 == " " || $0 == "," }
            #expect(!numbers.isEmpty && numbers.count.isMultiple(of: 7), "\(arc.0)")
            for (index, number) in numbers.enumerated() where [3, 4].contains(index % 7) { #expect(number == "0" || number == "1", "\(arc.0)") }
        }
    }

    /// A text that is not a drawing gives an empty image, or none.
    @MainActor @Test(arguments: AgentLogo.known.keys.sorted())
    func eachLogoIsDrawn(_ name: String) throws {
        let image = try #require(AgentLogo(PeerProcess(pid: 1, name: name))?.image), side = 48
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        let drawn = (0..<side * side).count { (bitmap.colorAt(x: $0 % side, y: $0 / side)?.alphaComponent ?? 0) > 0.5 }
        #expect(drawn > side * side / 10 && drawn < side * side * 9 / 10, "\(name) covers \(drawn) of \(side * side)")
    }
}

extension WindowTests {
    /// The icons of the apps are the ones of this Mac. In a sandbox they are empty.
    @MainActor @Suite
    struct AgentLogoSnapshotTests {
        private func app(_ name: String) -> PeerProcess { PeerProcess(pid: 2, name: name, path: "/Applications/\(name).app/Contents/MacOS/\(name)") }

        @Test func allOfThem() async throws {
            // Two names can have the same logo.
            let names = Dictionary(grouping: AgentLogo.known.keys, by: { AgentLogo.known[$0]?.title ?? "" }).sorted { $0.key.lowercased() < $1.key.lowercased() }.compactMap { $0.value.min() }
            try await snapshot("agent-logos", size: CGSize(width: 640, height: 260)) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(70)), count: 8), spacing: 14) {
                    ForEach(names, id: \.self) { name in
                        VStack(spacing: 4) {
                            ProcessIcon(process: PeerProcess(pid: 1, name: name), host: nil, size: 44)
                            Text(AgentLogo.known[name]?.title ?? "").font(.system(size: 9)).lineLimit(1).fixedSize()
                        }
                    }
                }
                .padding(16)
            }
        }

        @Test func whereTheyRun() async throws {
            let claude = PeerProcess(pid: 1, name: "claude"), codex = PeerProcess(pid: 1, name: "codex")
            let pairs: [(PeerProcess, PeerProcess?)] = [
                (claude, app("Orca")), (claude, app("Conductor")), (codex, app("ChatGPT")), (codex, app("Ghostty")), (app("Orca"), app("Orca")), (app("Conductor"), app("Conductor")), (app("ChatGPT"), app("ChatGPT")),
                (PeerProcess(pid: 1, name: "my-script"), nil),
            ]
            try await snapshot("agent-hosts", size: CGSize(width: 500, height: 80)) {
                HStack(spacing: 16) { ForEach(pairs.indices, id: \.self) { ProcessIcon(process: pairs[$0].0, host: pairs[$0].1, size: 44) } }.padding(16)
            }
        }
    }
}
