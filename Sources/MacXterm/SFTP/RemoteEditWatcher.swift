import AppKit
import Foundation

/// «Открыть в редакторе»: скачиваем во временный каталог, следим за ним и заливаем файл обратно после сохранения.
/// Раз в секунду смотрим на время изменения: так ловятся и атомарное сохранение (TextEdit), и запись «на месте» (VS Code, nano).
@MainActor
final class RemoteEditWatcher {
    private final class Watch {
        let session: Session
        let remotePath: String
        let local: URL
        /// Версия, которая сейчас на сервере.
        var syncedMod: Date?
        /// Время изменения на прошлой проверке: заливаем, когда файл перестал меняться.
        var seenMod: Date?
        /// Версия, которую не удалось залить: повторим после следующего сохранения.
        var failedMod: Date?
        var uploading = false
        init(session: Session, remotePath: String, local: URL) {
            self.session = session; self.remotePath = remotePath; self.local = local
        }
    }

    weak var transfers: TransferQueue?
    var onUploaded: ((String) -> Void)?
    var onError: ((String) -> Void)?
    /// Файл на сервере обновлён: сессия и каталог.
    var onRemoteChanged: ((Session, String) -> Void)?
    private var watches: [String: Watch] = [:]
    private var pollTask: Task<Void, Never>?

    func open(_ s: Session, item: FileItem, with appURL: URL? = nil) {
        let key = s.id.uuidString + "|" + s.destination + "|" + item.path
        // Копию используем повторно, только если на сервере всё ещё та же версия файла.
        if let w = watches[key], let local = Self.mtime(w.local),
           w.uploading || local != w.syncedMod || Self.isSame(item, w.local, local) {
            openInEditor(w.local, with: appURL)
            return
        }
        let dir = TempDirs.make("edit")
        transfers?.download(s, remote: item.path, isDir: false, size: item.size, to: dir) { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let url):
                let w = Watch(session: s, remotePath: item.path, local: url)
                w.syncedMod = Self.mtime(url)
                w.seenMod = w.syncedMod
                self.watches[key] = w
                self.startPolling()
                self.openInEditor(url, with: appURL)
            case .failure(let e):
                if !(e is CancellationError) { self.onError?("Не удалось открыть \(item.name): \(e.localizedDescription)") }
            }
        }
    }

    private func openInEditor(_ url: URL, with appURL: URL? = nil) {
        let ws = NSWorkspace.shared
        if let appURL {
            ws.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        var app = ws.urlForApplication(toOpen: url)
        let unsafe = ["com.apple.Terminal", "com.googlecode.iterm2", "com.apple.ScriptEditor2", "com.apple.installer"]
        if let a = app, let bid = Bundle(url: a)?.bundleIdentifier,
           unsafe.contains(bid) || bid == Bundle.main.bundleIdentifier { app = nil }
        let editor = app ?? ws.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
        guard let editor else { ws.open(url); return }
        ws.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.watches.values.forEach(self.check)
            }
        }
    }

    private func check(_ w: Watch) {
        guard !w.uploading, let m = Self.mtime(w.local) else { return }
        defer { w.seenMod = m }
        if m != w.syncedMod, m != w.failedMod, m == w.seenMod { upload(w, mod: m) }
    }

    private func upload(_ w: Watch, mod: Date) {
        w.uploading = true
        w.syncedMod = mod
        // Если файл сохранят ещё раз во время заливки, следующая проверка увидит новое время.
        transfers?.upload(w.session, local: w.local, toRemotePath: w.remotePath) { [weak self, weak w] r in
            guard let self, let w else { return }
            w.uploading = false
            switch r {
            case .success:
                self.onUploaded?(w.local.lastPathComponent)
                self.onRemoteChanged?(w.session, FileItem.parent(of: w.remotePath))
            case .failure(let e):
                w.syncedMod = nil
                w.failedMod = mod
                if !(e is CancellationError) { self.onError?("Не удалось загрузить \(w.local.lastPathComponent): \(e.localizedDescription)") }
            }
        }
    }

    private static func isSame(_ item: FileItem, _ url: URL, _ localTime: Date) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
        guard size == item.size, let remote = item.mtime else { return false }
        return abs(remote.timeIntervalSince(localTime)) < 2
    }

    private static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
