import DBCore
import Foundation
import Testing
@testable import DBUpdate

/// What may take the place of the app (UPD-5, UPD-6).
@Suite(.timeLimit(.minutes(2)))
final class RulesTests {
    private let folder: TemporaryFolder
    private var app: URL { folder.url.appending(path: "Maki.app", directoryHint: .isDirectory) }

    init() throws { folder = try TemporaryFolder() }

    private func problem(_ announced: String = "0.2.0", current: String = "0.1.0", _ rules: AppRules? = nil) -> UpdateError? {
        do throws(UpdateError) { try (rules ?? .sample(current: current)).check(app, is: version(announced)) } catch { return error }
        return nil
    }

    @Test func acceptsTheNewVersion() throws {
        try SampleApp.make("0.2.0", at: app)
        #expect(problem() == nil)
    }

    /// The real requirement: it needs a certificate of Apple, of the same team, for this app.
    @Test func aSignatureWithoutACertificateIsNotEnough() throws {
        let team = try #require(Team("ABCDE12345"))
        try SampleApp.make("0.2.0", at: app)
        #expect(problem(AppRules(team: team, current: version("0.1.0"))) == .notTrusted)
        #expect(SignatureCheck.app("dev.frami.maki", team: team).requirement
            == #"identifier "dev.frami.maki" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "ABCDE12345" and notarized"#)
        #expect(!SignatureCheck.diskImage(team: team).requirement.contains("identifier"))
    }

    private func problem(_ rules: AppRules) -> UpdateError? { problem("0.2.0", rules) }

    /// An app of Apple is well signed, but by somebody else.
    @Test func theTeamIsPartOfTheRequirement() throws {
        let calculator = URL(filePath: "/System/Applications/Calculator.app"), team = try #require(Team("ABCDE12345"))
        try SignatureCheck(requirement: #"identifier "com.apple.calculator" and anchor apple"#).withoutNetwork.check(calculator)
        #expect(throws: UpdateError.notTrusted) { try SignatureCheck.app("com.apple.calculator", team: team).withoutNetwork.check(calculator) }
    }

    @Test(arguments: ["", "ABCDE1234", "ABCDE123456", "abcde12345", "ABCDE1234\"", "not set", #"A" or tru"#]) func aTeamHasTenCharacters(text: String) { #expect(Team(text) == nil) }

    /// The tests have no certificate, like a build with `--adhoc`.
    @Test func anAppWithoutCertificateHasNoTeam() { #expect(Team.ofThisApp() == nil) }

    @Test func refusesAnUnsignedApp() throws {
        try SampleApp.make("0.2.0", at: app, isSigned: false)
        #expect(problem() == .notTrusted)
    }

    @Test func refusesAnotherIdentifier() throws {
        try SampleApp.make("0.2.0", at: app, identifier: "dev.frami.maki.nightly")
        #expect(problem() == .notTrusted)
    }

    enum Change: CaseIterable { case resource, newFile, information, executable, tool, removed }

    @Test(arguments: Change.allCases) func refusesAModifiedApp(change: Change) throws {
        try SampleApp.make("0.2.0", at: app)
        let contents = app.appending(path: "Contents")
        switch change {
        case .resource: try Data("other".utf8).write(to: contents.appending(path: "Resources/AppIcon.icns"))
        case .newFile: try Data("other".utf8).write(to: contents.appending(path: "Resources/extra"))
        case .information:
            let file = contents.appending(path: "Info.plist"), text = try String(contentsOf: file, encoding: .utf8)
            try Data(text.replacing("26.0", with: "25.0").utf8).write(to: file)
        case .executable, .tool:
            let file = contents.appending(path: change == .tool ? "Helpers/\(AppIdentity.cliName)" : "MacOS/Maki")
            var data = try Data(contentsOf: file)
            // The first instruction of the second architecture. Its place is in the header of the file.
            let start = data.dropFirst(36).prefix(4).reduce(0) { $0 << 8 | Int($1) }
            data[data.startIndex + start + 872] ^= 0xFF
            try data.write(to: file)
            chmod(file.path, 0o755)
        case .removed: try FileManager.default.removeItem(at: contents.appending(path: "Resources/AppIcon.icns"))
        }
        #expect(problem() == .modified)
    }

    /// Well signed by itself, but not the one that was sealed inside.
    @Test func refusesAnotherToolInside() throws {
        try SampleApp.make("0.2.0", at: app)
        try SampleApp.sign(["--force", "--sign", "-", "--identifier", "com.example.other", app.appending(path: "Contents/Helpers/\(AppIdentity.cliName)").path])
        #expect(problem() == .modified)
    }

    @Test func theVersionIsTheOneOfTheTag() throws {
        try SampleApp.make("0.2.0", at: app)
        #expect(problem("0.3.0") == .wrongVersion)
    }

    /// An old release published again with a new tag, or a list that lies.
    @Test func refusesADowngrade() throws {
        try SampleApp.make("0.2.0", at: app)
        #expect(problem("0.2.0", current: "0.10.0") == .notNewer && problem("0.2.0", current: "0.2.0") == .notNewer)
    }

    @Test func refusesAnAppThatWouldNotOpen() throws {
        try SampleApp.make("0.2.0", at: app, needs: "99.0")
        #expect(problem() == .needsNewerSystem("99.0"))
        let system = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        #expect(AppRules.runs("26.1", on: system) && AppRules.runs("26", on: system) && AppRules.runs("15.7.3", on: system))
        #expect(!AppRules.runs("26.2", on: system) && !AppRules.runs("27", on: system) && !AppRules.runs("", on: system) && !AppRules.runs("x", on: system))
    }

    @Test func refusesAnAppWithoutTheTool() throws {
        try SampleApp.make("0.2.0", at: app, withTool: false)
        #expect(problem() == .incomplete)
    }

    @Test func refusesALinkToAnApp() throws {
        try SampleApp.make("0.2.0", at: folder.url.appending(path: "Other.app"))
        try FileManager.default.createSymbolicLink(at: app, withDestinationURL: folder.url.appending(path: "Other.app"))
        #expect(problem() == .noAppInImage)
    }

    /// With something that Apple notarized, signed by another developer: MAKISQL_TEST_NOTARIZED=<file>|<identifier or empty>|<team>. It asks Apple.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAKISQL_TEST_NOTARIZED"] != nil)) func acceptsWhatAppleNotarized() throws {
        let parts = (ProcessInfo.processInfo.environment["MAKISQL_TEST_NOTARIZED"] ?? "").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        try #require(parts.count == 3)
        let file = URL(filePath: parts[0]), team = try #require(Team(parts[2])), other = try #require(Team("ABCDE12345"))
        func check(_ team: Team) -> SignatureCheck { parts[1].isEmpty ? .diskImage(team: team) : .app(parts[1], team: team) }
        try check(team).check(file)
        try check(team).withoutNetwork.check(file)
        #expect(throws: UpdateError.notTrusted) { try check(other).check(file) }
        #expect(throws: UpdateError.notTrusted) { try SignatureCheck.app("com.example.other", team: team).check(file) }
    }
}
