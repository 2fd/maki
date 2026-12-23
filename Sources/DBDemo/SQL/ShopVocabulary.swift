/// Words for the invented data of the demos.
enum ShopVocabulary {
    static let firstNames = [
        "Olivia", "Mateo", "Zoë", "Liam", "Aiko", "Noah", "Inés", "Lucas", "Freya", "Omar", "Clara", "Ravi", "Marta", "Hugo", "Leila",
        "Jonas", "Priya", "Theo", "Ana", "Felix", "Yuna", "Bruno", "Elif", "Samuel", "Nadia", "Oscar", "Iris", "Diego", "Maya", "Anton",
    ]
    static let lastNames = [
        "Martin", "García", "Okafor", "Lindqvist", "Tanaka", "Silva", "Müller", "Haddad", "Novak", "Rossi", "O'Brien", "Kowalski", "Fernández",
        "Dubois", "Patel", "Jensen", "Moreau", "Costa", "Ibrahim", "Sørensen", "Castillo", "Weber", "Nguyen", "Bauer", "Romero",
    ]
    static let categories: [(name: String, code: String, items: [String])] = [
        ("kitchen", "KIT", ["Pour-over kettle", "Cast iron pan", "Chef's knife", "Stoneware bowl", "Moka pot"]),
        ("office", "OFF", ["Desk lamp", "Felt organizer", "Standing mat", "Notebook set", "Monitor stand"]),
        ("outdoor", "OUT", ["Trail backpack", "Enamel mug", "Camp stove", "Wool blanket", "Headlamp"]),
        ("audio", "AUD", ["Bookshelf speaker", "Studio headphones", "Turntable", "USB microphone"]),
    ]
    static let colors = ["Graphite", "Sand", "Forest", "Cobalt"]
    static let materials = ["steel", "oak", "recycled plastic", "ceramic", "wool", "aluminium"]
    static let descriptions = [
        "%, made to last, with parts you can replace.",
        "One of our best sellers. Ships in plastic-free packaging.",
        "Light and simple, for everyday use.\nCare: wipe with a damp cloth and dry at once.",
        "Limited run, numbered by hand.",
    ]
    static let places: [(city: String, country: String, street: String, currency: String)] = [
        ("Lisbon", "PT", "Rua do Exemplo", "EUR"), ("Berlin", "DE", "Beispielstraße", "EUR"), ("Madrid", "ES", "Calle Ejemplo", "EUR"),
        ("London", "GB", "Example Road", "GBP"), ("New York", "US", "Sample Avenue", "USD"), ("Buenos Aires", "AR", "Avenida Ejemplo", "USD"),
        ("Kyoto", "JP", "Example-dori", "USD"), ("Paris", "FR", "Rue de l'Exemple", "EUR"),
    ]
    static let notes = ["", "", "Leave it with the neighbour", "Gift wrap, please", "Call before delivery", "Ring twice — the bell is quiet"]
}
