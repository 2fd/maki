import AppKit
import DBCore
import Foundation

/// Draws the main screens of the app with invented data, without showing any window (SPEC section 8). Also draws the icon. The other sheets and
/// states come from the tests of each module, in the `snapshots` folder of DEV_OUT.
///
///     uisnap <folder> [text]                        all of them, or those with the text in their name, in light and dark
///     uisnap --icon <prod|nightly> <file.icns>      the icon of a channel
@MainActor
func run(_ arguments: [String]) async throws {
    switch arguments.first {
    case "--icon" where arguments.count == 3:
        guard let channel = AppIdentity.Channel(rawValue: arguments[1]) else { throw Problem("The channel is prod or nightly.") }
        try AppIcon(channel: channel).write(to: URL(filePath: arguments[2]))
    case let folder? where !folder.hasPrefix("-") && arguments.count <= 2:
        let studio = try Studio(folder: URL(filePath: folder, directoryHint: .isDirectory), only: arguments.count == 2 ? arguments[1] : nil)
        try await drawConnections(in: studio)
        try await drawAgents(in: studio)
        try await drawTransfers(in: studio)
        try await drawTables(in: studio)
        try await drawQueries(in: studio)
        try await drawKeysAndDocuments(in: studio)
        try await drawServices(in: studio)
        guard studio.count > 0 else { throw Problem("No screen has “\(arguments[1])” in its name.") }
        print("\(studio.count) images in \(folder)")
    default:
        throw Problem("Usage: uisnap <folder> [text]\n       uisnap --icon <prod|nightly> <file.icns>")
    }
}

struct Problem: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// The screens must neither depend on what the user has in the home folder nor show its name. Foundation reads this only once, and this home
// does not exist.
setenv("CFFIXED_USER_HOME", "/Users/ada", 1)
NSApplication.shared.setActivationPolicy(.prohibited)
do {
    // Without a bundle there is no icon. The windows ask for it in two ways.
    let icon = NSImage(cgImage: try AppIcon(channel: AppIdentity.channel).image(pixels: 512), size: NSSize(width: 256, height: 256))
    NSApplication.shared.applicationIconImage = icon
    NSImage(named: NSImage.applicationIconName)?.setName(nil)
    icon.setName(NSImage.applicationIconName)
    try await run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
