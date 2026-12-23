import CoreTransferable
import Foundation

/// What can be dropped to make a connection.
enum DroppedItem: Transferable, Hashable {
    case text(String)
    case file(URL)

    init(_ url: URL) { self = url.isFileURL ? .file(url) : .text(url.absoluteString) }

    static var transferRepresentation: some TransferRepresentation {
        // Finder gives the name of the file as text too, so the file goes first.
        ProxyRepresentation(importing: { (url: URL) in DroppedItem(url) })
        ProxyRepresentation(importing: { (text: String) in DroppedItem.text(text) })
    }
}
