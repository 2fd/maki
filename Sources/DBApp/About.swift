import AppKit
import DBCore
import SwiftUI

struct AboutItem: View {
    let services: AppServices

    var body: some View { Button("About \(AppIdentity.appName)", action: AboutPanel.show).disabled(services.lock.isContentHidden) }
}

/// Says which build this is (BLD-2).
@MainActor
private enum AboutPanel {
    static func show() {
        let info = Bundle.main.infoDictionary ?? [:]
        let commit = info["DBGitCommit"] as? String
        let channel = AppIdentity.channel == .nightly ? "Nightly channel" : "Production channel"
        let credits = NSAttributedString(string: [channel, commit.map { "Commit \($0)" }].compactMap(\.self).joined(separator: "\n"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: { let style = NSMutableParagraphStyle(); style.alignment = .center; return style }(),
        ])
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: AppIdentity.appName, .applicationVersion: AppIdentity.version, .version: info["CFBundleVersion"] as? String ?? "", .credits: credits,
        ])
        NSApplication.shared.activate()
    }
}
