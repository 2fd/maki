import DBCore
import DBNet
import Foundation
import Testing

@Suite struct HTTPExchangeTests {
    @Test func aRequestNeverPrintsItsToken() throws {
        let url = try #require(URL(string: "https://api.example.com/v1?key=query-secret"))
        let request = HTTPRequest(.post, url, headers: ["X-Key": "header-secret"], bearerToken: "token-secret", body: Data("body-secret".utf8))
        var dumped = ""
        dump(request, to: &dumped)
        let text = "\(request) \(String(reflecting: request)) \(dumped)"
        #expect(!text.contains("secret") && text.contains("POST"))
    }
}
