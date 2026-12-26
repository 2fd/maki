import Foundation
import Testing
@testable import DBUpdate

/// Which release is offered (UPD-2).
struct ReleaseTests {
    private func asset(_ version: String, name: String? = nil, size: Any = 1_000, digest: String? = nil, state: String = "uploaded") -> [String: Any] {
        var asset: [String: Any] = ["name": name ?? "maki-\(version)-arm64.dmg", "size": size, "state": state, "browser_download_url": "https://evil.example/\(version)"]
        asset["digest"] = digest
        return asset
    }

    private func release(_ version: String, tag: String? = nil, draft: Bool = false, prerelease: Bool = false, assets: [[String: Any]]? = nil) -> [String: Any] {
        ["tag_name": tag ?? "v\(version)", "draft": draft, "prerelease": prerelease, "assets": assets ?? [asset(version)], "html_url": "https://evil.example", "body": "<b>notes</b>"]
    }

    private func newest(_ releases: [Any], after current: String = "0.1.0") throws -> String? {
        try ReleaseList.newest(in: JSONSerialization.data(withJSONObject: releases), after: version(current))?.version.description
    }

    @Test func takesTheHighestAndNotTheFirst() throws {
        #expect(try newest([release("0.2.0"), release("0.10.0"), release("0.9.0")]) == "0.10.0")
        #expect(try newest([release("0.10.0")], after: "0.9.0") == "0.10.0")
        #expect(try newest([release("0.9.0")], after: "0.10.0") == nil)
    }

    @Test func offersNothingOlderOrEqual() throws {
        #expect(try newest([release("0.1.0"), release("0.0.9")]) == nil)
        #expect(try newest([]) == nil)
    }

    @Test func skipsWhatIsNotARelease() throws {
        #expect(try newest([release("0.3.0", draft: true), release("0.4.0", prerelease: true), release("0.2.0")]) == "0.2.0")
        // As v0.1.0 was: without the app, because Apple had not finished.
        #expect(try newest([release("0.3.0", assets: []), release("0.2.0")]) == "0.2.0")
        #expect(try newest([release("0.3.0", assets: [asset("0.2.0")]), release("0.4.0", assets: [asset("0.4.0", name: "maki-0.4.0.zip")])]) == nil)
        #expect(try newest([release("0.3.0", assets: [asset("0.3.0", state: "starter")])]) == nil)
        #expect(try newest([release("0.3.0", assets: [asset("0.3.0", size: 0)]), release("0.4.0", assets: [asset("0.4.0", size: 600 << 20)])]) == nil)
    }

    @Test(arguments: ["0.2.0", "V0.2.0", "v0.2", "v0.2.0.1", "v0.2.0-beta", "v00.2.0", "v+0.2.0", "v0.2.0 ", "v-1.2.0", "v0.2.٣", "v../../x", "nightly", "", "v99999999999999999999.0.0"])
    func skipsTagsThatAreNotAVersion(tag: String) throws { #expect(try newest([release("0.2.0", tag: tag)]) == nil) }

    @Test func aBadElementDoesNotHideTheOthers() throws {
        #expect(try newest([["tag_name": 3], "text", NSNull(), release("0.2.0", assets: [["name": 1], asset("0.2.0")]), release("0.3.0", assets: [asset("0.3.0", size: "big")])]) == "0.2.0")
    }

    @Test(arguments: ["", "[", "{}", #"{"message":"Not Found"}"#, "<html>", "null", #"[{"tag_name":"v0.2.0""#])
    func whatIsNotAListIsAnError(text: String) { #expect(throws: UpdateError.unreadableList) { try ReleaseList.newest(in: Data(text.utf8), after: version("0.1.0")) } }

    /// UPD-2: no address of the list is used.
    @Test func makesItsAddresses() throws {
        let list = try JSONSerialization.data(withJSONObject: [release("0.2.0")]), found = try #require(try ReleaseList.newest(in: list, after: version("0.1.0")))
        #expect(found.page.absoluteString == "https://github.com/2fd/maki/releases/tag/v0.2.0")
        #expect(found.image.absoluteString == "https://github.com/2fd/maki/releases/download/v0.2.0/maki-0.2.0-arm64.dmg")
        #expect([found.page, found.image, Release.list, Release.pages].allSatisfy(GitHubTransfer.allows))
    }
}
