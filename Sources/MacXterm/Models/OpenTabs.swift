import Foundation

/// Вкладки прошлого сеанса: `open-tabs.json` рядом со списком сессий. Паролей здесь нет.
struct SavedTab: Codable, Sendable {
    var session: Session
    /// Сессия была в списке сохранённых: берём её актуальную версию, а удалённую не открываем.
    var isSaved: Bool
    var title: String?
    var color: String?
    var active: Bool

    @MainActor private static var fileURL: URL { SessionStore.directory.appendingPathComponent("open-tabs.json") }

    @MainActor static func load() -> [SavedTab] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([SavedTab].self, from: data)) ?? []
    }

    @MainActor static func save(_ tabs: [SavedTab]) {
        guard let data = try? JSONEncoder().encode(tabs) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
