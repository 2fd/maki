import Foundation

/// JSON in pasted text, with the comments and the commas at the end that `wrangler.jsonc` has.
enum PastedJSON {
    /// The object that the text is, or the one inside of it: a variable, or what a command prints. `nil` when there is none.
    static func object(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        let body = String(text[start...end])
        // JSON in a string of another one, as in some variables.
        return object(body) ?? (body.contains("\\\"") ? object(body.replacing("\\\"", with: "\"").replacing("\\\\n", with: "\\n")) : nil)
    }

    /// Foundation limits how deep it goes.
    static func object(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.json5Allowed]) as? [String: Any]
    }

    static func object(base64 text: String) -> [String: Any]? {
        let standard = text.replacing("-", with: "+").replacing("_", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "="))
        let padded = standard + String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        return Data(base64Encoded: padded).flatMap { object(String(decoding: $0, as: UTF8.self)) }
    }
}
