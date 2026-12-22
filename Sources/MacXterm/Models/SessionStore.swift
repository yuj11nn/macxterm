import Foundation
import Observation

/// Хранилище сессий и папок: `~/Library/Application Support/MacXterm/sessions.json`.
/// Раз в день хорошая версия файла копируется в `backups/`; если основной файл пропал или повреждён,
/// список восстанавливается из последней копии, а повреждённый файл сохраняется рядом.
@MainActor @Observable
final class SessionStore {
    private struct FileFormat: Codable {
        var folders: [Folder]
        var sessions: [Session]
    }

    struct Backup: Identifiable, Hashable {
        let url: URL
        let title: String
        var id: URL { url }
    }

    var folders: [Folder] = [] { didSet { scheduleSave() } }
    var sessions: [Session] = [] { didSet { scheduleSave() } }
    private(set) var backups: [Backup] = []
    /// Что показать пользователю после запуска (восстановление из копии).
    @ObservationIgnored private(set) var launchNotice: String?
    @ObservationIgnored var onError: ((String) -> Void)?

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var loading = false
    private static let keepBackups = 14

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacXterm", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var fileURL: URL { directory.appendingPathComponent("sessions.json") }
    private static var backupDir: URL { directory.appendingPathComponent("backups", isDirectory: true) }

    init() { load() }

    // MARK: - Загрузка и сохранение

    private func load() {
        loading = true
        defer { loading = false }
        reloadBackups()
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: Self.fileURL.path)
        if exists, let f = Self.read(Self.fileURL) {
            folders = f.folders
            sessions = f.sessions
            backupToday()
            return
        }
        if exists {
            // Не разобрали файл — ни в коем случае не затираем его пустым списком.
            let stamp = Int(Date().timeIntervalSince1970)
            try? fm.copyItem(at: Self.fileURL, to: Self.directory.appendingPathComponent("sessions.damaged-\(stamp).json"))
        }
        if let (backup, f) = backups.lazy.compactMap({ b in Self.read(b.url).map { (b, $0) } }).first {
            folders = f.folders
            sessions = f.sessions
            saveNow()
            launchNotice = "Список сессий восстановлен из копии (\(backup.title))"
        } else if exists {
            launchNotice = "Файл сессий повреждён, его копия сохранена в папке MacXterm"
        }
    }

    private static func read(_ url: URL) -> FileFormat? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(FileFormat.self, from: data)
    }

    private func scheduleSave() {
        guard !loading else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        do {
            try enc.encode(FileFormat(folders: folders, sessions: sessions)).write(to: Self.fileURL, options: .atomic)
        } catch {
            onError?("Не удалось сохранить сессии: \(error.localizedDescription)")
        }
    }

    // MARK: - Резервные копии

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Первая за день хорошая версия файла; храним последние 14.
    private func backupToday() {
        guard !sessions.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.backupDir, withIntermediateDirectories: true)
        let url = Self.backupDir.appendingPathComponent("sessions-\(Self.stampFormatter.string(from: Date())).json")
        if !fm.fileExists(atPath: url.path) { try? fm.copyItem(at: Self.fileURL, to: url) }
        reloadBackups()
        for old in backups.dropFirst(Self.keepBackups) { try? fm.removeItem(at: old.url) }
        backups = Array(backups.prefix(Self.keepBackups))
    }

    private func reloadBackups() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.backupDir, includingPropertiesForKeys: nil)) ?? []
        backups = files.filter { $0.lastPathComponent.hasPrefix("sessions-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { url in
                let stamp = String(url.deletingPathExtension().lastPathComponent.dropFirst("sessions-".count))
                let title = Self.stampFormatter.date(from: stamp)?.formatted(date: .long, time: .omitted) ?? stamp
                return Backup(url: url, title: title)
            }
    }

    /// Возвращает из копии недостающие папки и сессии; существующие не меняет. Результат — сколько сессий вернулось.
    func restore(from backup: Backup) -> Int? {
        guard let f = Self.read(backup.url) else { return nil }
        let missingFolders = f.folders.filter { b in !folders.contains { $0.id == b.id } }
        let missing = f.sessions.filter { b in !sessions.contains { $0.id == b.id } }
        if !missingFolders.isEmpty { folders += missingFolders }
        if !missing.isEmpty { sessions += missing }
        return missing.count
    }

    // MARK: - CRUD

    func session(_ id: UUID) -> Session? { sessions.first { $0.id == id } }

    /// Сохранённая сессия с тем же адресом — чтобы быстрый ввод `user@host` подхватил её пароль и настройки.
    func matching(_ s: Session) -> Session? {
        sessions.first { $0.sharesConnection(with: s) }
    }

    func upsert(_ s: Session) {
        if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s } else { sessions.append(s) }
    }

    func delete(sessionID: UUID) {
        sessions.removeAll { $0.id == sessionID }
        Keychain.deleteAll(for: sessionID)
    }

    func duplicate(_ id: UUID) {
        guard var s = session(id) else { return }
        let old = s.id
        s.id = UUID()
        s.name += " копия"
        s.createdAt = Date()
        s.lastUsed = nil
        sessions.append(s)
        if let p = Keychain.get(old, kind: .password) { Keychain.set(p, for: s.id, kind: .password) }
        if let p = Keychain.get(old, kind: .passphrase) { Keychain.set(p, for: s.id, kind: .passphrase) }
    }

    func touch(_ id: UUID) {
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].lastUsed = Date() }
    }

    func renameFolder(_ id: UUID, to name: String) {
        if let i = folders.firstIndex(where: { $0.id == id }) { folders[i].name = name }
    }

    func setExpanded(_ id: UUID, _ value: Bool) {
        if let i = folders.firstIndex(where: { $0.id == id }), folders[i].expanded != value { folders[i].expanded = value }
    }

    /// Удаляет папку; сессии переезжают в корень.
    func deleteFolder(_ id: UUID) {
        for i in sessions.indices where sessions[i].folderId == id { sessions[i].folderId = nil }
        folders.removeAll { $0.id == id }
    }

    func move(sessionID: UUID, toFolder folderID: UUID?) {
        if let i = sessions.firstIndex(where: { $0.id == sessionID }) { sessions[i].folderId = folderID }
    }
}
