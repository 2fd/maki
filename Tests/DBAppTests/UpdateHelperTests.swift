import DBCore
import Foundation
import Testing
@testable import DBApp
@testable import DBUpdate

/// The process that replaces the app (UPD-7). The signatures are tested in DBUpdate; here nothing is signed.
@Suite(.timeLimit(.minutes(1)))
final class UpdateHelperTests {
    private let folder: TemporaryFolder
    private let installed: URL
    private let update: PreparedUpdate
    private var support: URL { folder.url.appending(path: "support", directoryHint: .isDirectory) }
    private var report: UpdateReport { UpdateReport(folder: support) }

    init() throws {
        folder = try TemporaryFolder()
        installed = folder.url.appending(path: "Applications/Maki.app", directoryHint: .isDirectory)
        update = PreparedUpdate(app: folder.url.appending(path: "staging/Maki.app", directoryHint: .isDirectory), version: ReleaseVersion("0.2.0")!)
        try make("0.1.0", at: installed)
        try make("0.2.0", at: update.app)
    }

    private func make(_ version: String, at app: URL) throws {
        for file in ["MacOS/Maki", "Helpers/\(AppIdentity.cliName)"] {
            let executable = app.appending(path: "Contents/\(file)")
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: executable)
        }
        let info = ["CFBundleIdentifier": AppIdentity.bundleIdentifier, "CFBundleShortVersionString": version, "CFBundleExecutable": "Maki"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appending(path: "Contents/Info.plist"))
        // Signed by `codesign` as an app without a certificate.
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/codesign")
        process.arguments = ["--force", "--deep", "--sign", "-", "--identifier", AppIdentity.bundleIdentifier, app.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    private var version: String? { NSDictionary(contentsOf: installed.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String }

    private func install(limit: Duration = .seconds(10), rules: String = AppIdentity.bundleIdentifier, open: (URL) -> Bool) -> Bool {
        let rules = AppRules(signature: SignatureCheck(requirement: #"identifier "\#(rules)""#), current: ReleaseVersion("0.1.0")!)
        return UpdateHelper.install(Replacement(installed: installed, update: update, rules: rules), of: update, at: installed, folder: support, limit: limit, open: open)
    }

    /// The new one can take the lock when it opens, and not before.
    @Test func waitsForTheOldAppAndOpensTheNewOne() throws {
        guard case .claimed(let old) = InstanceLock.attempt(in: support) else { Issue.record("The lock was taken"); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [installed] in
            #expect(NSDictionary(contentsOf: installed.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String == "0.1.0")
            old.release()
        }
        var opened: [String?] = []
        #expect(install { _ in
            opened.append(version)
            return InstanceLock.claim(in: support) == .claimed
        })
        #expect(opened == ["0.2.0"] && version == "0.2.0" && report.take() == nil)
        #expect(!FileManager.default.fileExists(atPath: update.app.path))
    }

    @Test func anAppThatDoesNotEndIsNotReplaced() {
        #expect(InstanceLock.claim(in: support) == .claimed)
        #expect(!install(limit: .milliseconds(100)) { _ in Issue.record("It opened"); return true })
        #expect(version == "0.1.0" && report.take()?.contains("did not close") == true && !FileManager.default.fileExists(atPath: update.app.path))
    }

    @Test func aProblemOpensTheOldOneAgain() {
        var opened: [String?] = []
        // The same as an app of another team: the requirement does not hold.
        #expect(!install(rules: "com.example.other") { _ in
            opened.append(version)
            return InstanceLock.claim(in: support) == .claimed
        })
        #expect(opened == ["0.1.0"] && version == "0.1.0")
        #expect(report.take() == UpdateError.notTrusted.localizedDescription && report.take() == nil)
    }

    @Test func aNewOneThatDoesNotOpenIsTakenOut() {
        var opened: [String?] = []
        #expect(!install { _ in
            opened.append(version)
            return version == "0.1.0"
        })
        #expect(opened == ["0.2.0", "0.1.0"] && version == "0.1.0" && report.take() == UpdateError.notOpened.localizedDescription)
        #expect(!FileManager.default.fileExists(atPath: update.app.path))
    }

    /// It has the lock, so it is open, even if macOS answered something else.
    @Test func aNewOneThatIsOpenStays() {
        var isClaimed = false
        #expect(install { _ in
            isClaimed = InstanceLock.claim(in: support) == .claimed
            return false
        })
        #expect(isClaimed)
        #expect(version == "0.2.0" && report.take() == nil)
    }

    @Test func aCopyThatDoesNotKnowItsSignatureComesBack() {
        var opened: [String?] = []
        #expect(!UpdateHelper.install(nil, of: update, at: installed, folder: support, limit: .seconds(5)) { _ in opened.append(version); return true })
        #expect(opened == ["0.1.0"] && report.take() != nil && !FileManager.default.fileExists(atPath: update.app.path))
    }

    @Test func understandsOnlyItsArguments() {
        #expect(UpdateHelper.request(in: ["Maki"] + UpdateHelper.arguments(for: update)) == PreparedUpdate(app: update.app.standardizedFileURL, version: update.version))
        for arguments in [[], ["Maki"], ["Maki", "--install-update"], ["Maki", "--install-update", "/tmp/Maki.app"], ["Maki", "--install-update", "/tmp/Maki.app", "x"], ["Maki", "--install-update", "Maki.app", "0.2.0"],
                          ["Maki", "--install-update", "/Users/ada/Documents", "0.2.0"], ["Maki", "--install-update", "/tmp/Maki.app/..", "0.2.0"], ["Maki", "-NSDocumentRevisionsDebugMode", "YES", "0.2.0"]] {
            #expect(UpdateHelper.request(in: arguments) == nil, "\(arguments)")
        }
    }

    @Test func aReportIsAShortText() throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        #expect(report.take() == nil)
        report.write(String(repeating: "x", count: 5_000))
        #expect(report.take()?.count == 1_000)
        report.write(" \n")
        #expect(report.take() == nil && !FileManager.default.fileExists(atPath: report.file.path))
    }
}
