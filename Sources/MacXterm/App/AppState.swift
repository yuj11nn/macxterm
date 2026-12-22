import AppKit
import Observation
import SwiftUI
import UserNotifications

/// Корневое состояние окна: хранилище, вкладки, очередь передач, тосты.
@MainActor @Observable
final class AppState {
    let store = SessionStore()
    let transfers = TransferQueue()
    let editors = RemoteEditWatcher()
    let snippets = SnippetStore()
    let agent = AgentController()
    @ObservationIgnored private(set) var mcp: MCPServer?
    var tabs: [TerminalSession] = []
    var activeTabID: UUID? {
        didSet {
            for t in tabs { t.isActiveTab = t.id == activeTabID }
            if activeTabID != oldValue { rememberTabs() }
        }
    }

    var showQuickConnect = false
    var sidebarTab: SidebarTab = .sessions
    /// Ввод с клавиатуры уходит во все подключённые вкладки.
    var multiExec = false
    var focusCommands = 0
    var renamingTab: TerminalSession?
    var editorTarget: EditorTarget?
    var focusSearch = 0
    var toast: Toast?
    @ObservationIgnored private var tabsRestored = false
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    struct EditorTarget: Identifiable {
        let id = UUID()
        var session: Session
        var isNew: Bool
    }

    init() {
        editors.transfers = transfers
        editors.onUploaded = { [weak self] name in self?.showToast("Загружено: \(name)", icon: "checkmark.icloud") }
        editors.onRemoteChanged = { [weak self] session, dir in
            for t in self?.tabs ?? [] where t.session.sharesConnection(with: session) && t.fs.path == dir { t.fs.refresh() }
        }
        editors.onError = { [weak self] msg in self?.showToast(msg, icon: "exclamationmark.triangle", isError: true) }
        transfers.onError = { [weak self] msg in self?.showToast(msg, icon: "exclamationmark.triangle", isError: true) }
        store.onError = { [weak self] msg in self?.showToast(msg, icon: "exclamationmark.triangle", isError: true) }
        agent.app = self
        let server = MCPServer(agent: agent)
        server.start()
        mcp = server
    }

    var activeTab: TerminalSession? { tabs.first { $0.id == activeTabID } }

    // MARK: - Запуск и завершение

    /// Вызывается, когда появилось окно: сообщает о восстановлении списка и открывает вкладки прошлого сеанса.
    func windowReady() {
        guard !tabsRestored else { return }
        tabsRestored = true
        TempDirs.cleanUp()
        if let n = store.launchNotice { showToast(n, icon: "clock.arrow.circlepath") }
        guard UserDefaults.standard.bool(forKey: Prefs.restoreTabs) else { rememberTabs(); return }
        let opened = tabs  // агент мог успеть открыть вкладки раньше окна
        var active: UUID?
        for saved in SavedTab.load() {
            guard let s = saved.isSaved ? store.session(saved.session.id) : saved.session,
                  !opened.contains(where: { $0.session.sharesConnection(with: s) }) else { continue }
            let t = connect(s)
            t.customTitle = saved.title
            t.tabColor = saved.color
            if saved.active { active = t.id }
        }
        if let active { activeTabID = active }
        rememberTabs()
    }

    /// Запоминает открытые вкладки, чтобы вернуть их при следующем запуске (в том числе после сбоя).
    private func rememberTabs() {
        guard tabsRestored, !closing else { return }
        SavedTab.save(tabs.map {
            SavedTab(session: $0.session, isSaved: store.session($0.session.id) != nil, title: $0.customTitle,
                     color: $0.tabColor, active: $0.id == activeTabID)
        })
    }

    func shutdown() {
        rememberTabs()
        closing = true
        store.saveNow()
        transfers.cancelAll()
        mcp?.stop()
        closeAll()
    }

    // MARK: - Tabs

    @discardableResult
    func connect(_ s: Session) -> TerminalSession {
        if store.session(s.id) != nil { store.touch(s.id) }
        let t = TerminalSession(session: s)
        t.onInput = { [weak self, weak t] data in
            guard let self, let t, self.multiExec else { return }
            for other in self.tabs where other !== t { other.receiveBroadcast(data) }
        }
        t.onDisconnected = { [weak self, weak t] in
            guard let self, let t else { return }
            self.connectionLost(t)
        }
        t.onConnected = { [weak self, weak t] in
            guard let self, let t else { return }
            t.tunnels.connectionReady(self.tunnels(of: t))
        }
        t.onAppearanceChanged = { [weak self] in self?.rememberTabs() }
        t.visibleSize = { [weak self] in self?.activeTab.flatMap { $0.view.window == nil ? nil : $0.view.frame.size } }
        t.isConnectionShared = { [weak self, weak t] in
            guard let self, let t else { return false }
            return self.tabs.contains { $0 !== t && $0.session.sharesConnection(with: t.session) && $0.state != .disconnected }
        }
        tabs.append(t)
        activeTabID = t.id
        sidebarTab = .sftp
        t.start()
        return t
    }

    func connect(sessionID: UUID) {
        if let s = store.session(sessionID) { connect(s) }
    }

    /// Быстрое подключение: если такой адрес уже сохранён, берём сессию с её паролем.
    func quickConnect(_ s: Session, save: Bool) {
        let plain = s.keyPath == nil && s.extraSSHArgs == nil
        if plain, let saved = store.matching(s) { connect(saved); return }
        if save { store.upsert(s) }
        connect(s)
    }

    func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let t = tabs[idx]
        t.close(masterStillUsed: t.isConnectionShared?() ?? false)
        tabs.remove(at: idx)
        if activeTabID == id {
            activeTabID = tabs.isEmpty ? nil : tabs[min(idx, tabs.count - 1)].id
        }
        if tabs.isEmpty {
            multiExec = false
            if sidebarTab == .sftp || sidebarTab == .tunnels { sidebarTab = .sessions }
        }
        rememberTabs()
    }

    /// ⌘W: в главном окне закрывает вкладку, в остальных (настройки, просмотр) — само окно.
    func closeActiveTabOrWindow() {
        guard let window = NSApp.keyWindow else { return }
        if window.isSheet || window.attachedSheet != nil { NSSound.beep(); return }
        let isMain = window.identifier?.rawValue.hasPrefix("main") == true
        if isMain, let id = activeTabID { closeTab(id) } else { window.performClose(nil) }
    }

    func selectTab(index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeTabID = tabs[index].id
    }

    func selectAdjacentTab(_ delta: Int) {
        guard !tabs.isEmpty, let i = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        activeTabID = tabs[(i + delta + tabs.count) % tabs.count].id
    }

    func moveTab(_ id: UUID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }), from != index else { return }
        let t = tabs.remove(at: from)
        tabs.insert(t, at: min(index, tabs.count))
        rememberTabs()
    }

    func closeOtherTabs(_ keep: UUID) {
        for t in tabs where t.id != keep { closeTab(t.id) }
    }

    func closeAll() {
        for t in tabs { t.close(masterStillUsed: false) }
        tabs.removeAll()
    }

    func duplicateTab(_ t: TerminalSession) {
        connect(store.session(t.session.id) ?? t.session).tabColor = t.tabColor
    }

    func reconnectAll() {
        for t in tabs where t.state == .disconnected { t.reconnect() }
    }

    func focusSessionSearch() {
        sidebarTab = .sessions
        focusSearch += 1
    }

    func showCommands() {
        sidebarTab = .commands
        focusCommands += 1
    }

    // MARK: - Туннели

    /// У сохранённой сессии туннели лежат в списке сессий, у быстрой — только во вкладке.
    func tunnels(of t: TerminalSession) -> [Tunnel] {
        (store.session(t.session.id) ?? t.session).tunnels ?? []
    }

    private func setTunnels(_ list: [Tunnel], of t: TerminalSession) {
        if var s = store.session(t.session.id) {
            s.tunnels = list.isEmpty ? nil : list
            store.upsert(s)
        } else {
            t.setTunnels(list)
            rememberTabs()
        }
    }

    /// Добавляет или меняет туннель и сразу включает его.
    func saveTunnel(_ tunnel: Tunnel, in t: TerminalSession) {
        var list = tunnels(of: t)
        if let i = list.firstIndex(where: { $0.id == tunnel.id }) {
            t.tunnels.stop(list[i])
            list[i] = tunnel
        } else { list.append(tunnel) }
        setTunnels(list, of: t)
        if t.state == .connected { t.tunnels.start(tunnel) }
    }

    func deleteTunnel(_ tunnel: Tunnel, in t: TerminalSession) {
        t.tunnels.stop(tunnel)
        setTunnels(tunnels(of: t).filter { $0.id != tunnel.id }, of: t)
    }

    // MARK: - Загрузка файлов

    /// Заливает файлы на сервер; если такие имена там уже есть, сначала спрашивает.
    func upload(_ urls: [URL], to dir: String, fs: RemoteFS) {
        let files = urls.filter { $0.isFileURL && !TempDirs.contains($0) }
        guard !files.isEmpty else { return }
        Task {
            var toSend = files
            let existing = await fs.existing(files.map(\.lastPathComponent), in: dir)
            if !existing.isEmpty {
                let alert = NSAlert()
                alert.messageText = existing.count == 1 ? "«\(existing.first!)» уже есть на сервере" : "Уже есть на сервере: \(existing.count)"
                alert.informativeText = "Папка \(dir). Заменённые файлы нельзя будет вернуть."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Заменить").hasDestructiveAction = true
                if existing.count < files.count { alert.addButton(withTitle: "Пропустить существующие") }
                alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1B}"
                let answer = alert.runModal()
                if answer == .alertSecondButtonReturn, existing.count < files.count {
                    toSend = files.filter { !existing.contains($0.lastPathComponent) }
                } else if answer != .alertFirstButtonReturn { return }
            }
            for u in toSend {
                transfers.upload(fs.session, local: u, toRemoteDir: dir) { [fs] r in
                    guard case .success = r, fs.path == dir else { return }
                    fs.pendingSelection = (u.lastPathComponent, false)
                    fs.refresh()
                }
            }
        }
    }

    // MARK: - Terminal: поиск, вывод, команды

    /// ⌘F: поиск по выводу терминала; без вкладок — поиск сессий.
    func find() {
        if let t = activeTab { t.find(.showFindPanel) } else { focusSessionSearch() }
    }

    func saveOutput() {
        guard let t = activeTab else { return }
        let panel = NSSavePanel()
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(t.session.displayName) \(stamp).log"
        panel.allowedContentTypes = [.plainText, .log]
        panel.allowsOtherFileTypes = true
        let text = t.outputText()
        panel.begin { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                do {
                    try text.write(to: url, atomically: true, encoding: .utf8)
                    self?.showToast("Вывод сохранён: \(url.lastPathComponent)", icon: "square.and.arrow.down")
                } catch {
                    self?.showToast(error.localizedDescription, icon: "exclamationmark.triangle", isError: true)
                }
            }
        }
    }

    func useSnippet(_ s: Snippet, execute: Bool) {
        guard let t = activeTab, t.state == .connected else { return }
        snippets.markUsed(s)
        let back = s.cursorBack
        // Через send(), чтобы в multi-exec команда ушла во все вкладки.
        t.send(s.plainCommand + (execute && back == 0 ? "\r" : ""))
        if !execute, back > 0 { t.send(String(repeating: "\u{1B}[D", count: back)) }
        t.focus()
    }

    // MARK: - Обрыв соединения

    private func connectionLost(_ t: TerminalSession) {
        // 255 — ошибка самого ssh; другой код — это код последней команды перед обычным exit.
        guard tabs.contains(where: { $0 === t }), t.connectionBroken else { return }
        let name = t.displayTitle
        if NSApp.isActive {
            if t.id != activeTabID { showToast("Соединение «\(name)» разорвано", icon: "bolt.slash", isError: true) }
            return
        }
        NSApp.requestUserAttention(.informationalRequest)
        let code = t.exitCode.map { " (код \($0))" } ?? ""
        let dest = t.session.destination
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let c = UNMutableNotificationContent()
            c.title = "Соединение разорвано"
            c.body = "\(name) — \(dest)\(code)"
            c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
    }

    // MARK: - Settings

    func applyTerminalSettings() { tabs.forEach { $0.applySettings() } }

    func applyStatsSettings() { tabs.forEach { $0.restartStats() } }

    func changeFontSize(_ delta: Double) {
        let d = UserDefaults.standard
        let v = delta == 0 ? 13 : max(8, min(32, d.double(forKey: Prefs.fontSize) + delta))
        d.set(v, forKey: Prefs.fontSize)
        applyTerminalSettings()
    }

    // MARK: - Sessions

    func newSession(folder: UUID? = nil) {
        editorTarget = EditorTarget(session: Session(name: "", host: "", folderId: folder), isNew: true)
    }

    func edit(_ id: UUID) {
        if let s = store.session(id) { editorTarget = EditorTarget(session: s, isNew: false) }
    }

    func copySSHCommand(_ id: UUID) {
        guard let s = store.session(id) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(SSHCommandBuilder.shellCommand(s), forType: .string)
        showToast("Команда скопирована", icon: "doc.on.doc")
    }

    func restoreSessions(from b: SessionStore.Backup) {
        switch store.restore(from: b) {
        case nil: showToast("Не удалось прочитать копию", icon: "exclamationmark.triangle", isError: true)
        case 0?: showToast("Все сессии из этой копии уже в списке")
        case let n?: showToast("Восстановлено сессий: \(n). Удалённые пароли введите заново", icon: "clock.arrow.circlepath"); sidebarTab = .sessions
        }
    }

    // MARK: - Toast

    func showToast(_ text: String, icon: String = "checkmark.circle", isError: Bool = false) {
        toast = Toast(text: text, icon: icon, isError: isError)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 4 : 2.5))
            guard !Task.isCancelled else { return }
            withAnimation { self?.toast = nil }
        }
    }
}
