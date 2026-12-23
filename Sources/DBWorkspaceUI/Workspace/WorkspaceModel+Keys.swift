import DBCore
import Foundation

/// Tabs of Redis and Memcached.
extension WorkspaceModel {
    /// Shows a key by its name. If it is already open, goes to its tab.
    public func openKey(_ name: String) {
        open(LoadedKey(KeyInfo(name: name, rawKey: Data(name.utf8), type: .string), isExpiryKnown: false))
    }

    func open(_ key: LoadedKey, isPreview: Bool = false) {
        if let tab = tabs.first(where: { $0.key?.key.id == key.id }) {
            if !isPreview { tab.pin() }
            return selectTab(tab.id)
        }
        insert(isPreview: isPreview) { .key(KeyTabModel(key, context: context)) }
    }

    /// Asks about a key of the sidebar, without opening it.
    func ask(_ kind: KeyChange.Kind, about key: LoadedKey) {
        // The tab may know more, and have a value that is not saved.
        if let tab = tabs.first(where: { $0.key?.key.id == key.id })?.key { tab.ask(kind) } else { context.keyChange = KeyChange(kind, key: key, context: context) }
    }

    func showStatistics() {
        if let tab = tabs.first(where: { if case .statistics = $0.content { true } else { false } }) { return selectTab(tab.id) }
        insert(isPreview: false) { .statistics(StatisticsTabModel(context: context)) }
    }

    func keyChanged(_ mutation: KeyMutation) {
        if case .delete(let keys) = mutation {
            context.keys.remove(keys)
            return removeTabs(Set(tabs.filter { tab in tab.key.map { keys.contains($0.key.id) } ?? false }.map(\.id)))
        }
        let tab = tabs.first { $0.key?.key.id == mutation.key }?.key
        tab?.changed(mutation)
        if case .rename(let old, let name) = mutation {
            context.keys.renamed(old, to: name)
        } else if tab == nil {
            context.keys.refresh(mutation.key)
        }
    }
}
