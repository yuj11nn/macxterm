import AppKit
import Observation
import SwiftTerm

enum ConnectionState: Sendable { case connecting, connected, disconnected }

/// Вкладка: владеет NSView терминала (живёт дольше SwiftUI-представлений), процессом ssh и SFTP-моделью.
@MainActor @Observable
final class TerminalSession: Identifiable {
    let id = UUID()
    private(set) var session: Session
    var state: ConnectionState = .connecting { didSet { if oldValue != state { updateStats() } } }
    /// Сколько действий агента сейчас идёт в этой вкладке (для индикатора).
    var agentWorking = 0
    /// Вкладка выбрана в окне — только для неё работает монитор сервера.
    var isActiveTab = false { didSet { if oldValue != isActiveTab { updateStats() } } }
    var title: String
    /// Имя, заданное пользователем («Переименовать»); перекрывает заголовок от терминала.
    var customTitle: String? { didSet { if oldValue != customTitle { onAppearanceChanged?() } } }
    /// Цвет вкладки, если задан вручную; иначе цвет сессии.
    var tabColor: String? { didSet { if oldValue != tabColor { onAppearanceChanged?() } } }
    var exitCode: Int32?
    /// Соединение оборвалось (а не закрыто командой exit): ssh в этом случае возвращает 255.
    var connectionBroken: Bool { state == .disconnected && (exitCode == nil || exitCode == 255) }
    @ObservationIgnored let view: MXTerminalView
    let fs: RemoteFS
    let stats: StatsPoller
    let tunnels: TunnelManager
    @ObservationIgnored private var masterTask: Task<Void, Never>?
    @ObservationIgnored private var osc7Installed = false
    @ObservationIgnored private var exitWatcher: DispatchSourceProcess?
    @ObservationIgnored var onConnected: (() -> Void)?
    /// Ввод пользователя (для multi-exec).
    @ObservationIgnored var onInput: ((ArraySlice<UInt8>) -> Void)?
    /// Соединение закрылось само (не через закрытие вкладки).
    @ObservationIgnored var onDisconnected: (() -> Void)?
    /// Размер терминала, который сейчас на экране.
    @ObservationIgnored var visibleSize: (() -> NSSize?)?
    /// Имя или цвет вкладки изменились.
    @ObservationIgnored var onAppearanceChanged: (() -> Void)?
    /// Этим же соединением пользуется другая вкладка.
    @ObservationIgnored var isConnectionShared: (() -> Bool)?

    var displayTitle: String { customTitle ?? title }
    var colorName: String? { tabColor ?? session.color }

    init(session: Session) {
        self.session = session
        self.title = session.displayName
        self.view = MXTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        self.fs = RemoteFS(session: session)
        self.stats = StatsPoller(session: session)
        self.tunnels = TunnelManager(session: session)
        view.owner = self
        view.processDelegate = self
        fs.terminal = self
        view.installMouseMonitor()
        applySettings()
    }

    func start() {
        state = .connecting
        exitCode = nil
        osc7Installed = false
        masterTask?.cancel()
        let s = session
        masterTask = Task { [weak self] in
            await self?.waitForLayout()
            guard !Task.isCancelled else { return }
            self?.launch()
            // Ждём, пока жив ssh: пароль или код 2FA можно вводить сколько угодно.
            guard await ControlMaster.waitReady(s), let self, !Task.isCancelled, self.state == .connecting else { return }
            self.state = .connected
            self.fs.connectionReady()
            self.onConnected?()
        }
    }

    private func launch() {
        let env = SSHCommandBuilder.environment(session).map { "\($0.key)=\($0.value)" }
        view.startProcess(executable: SSHCommandBuilder.ssh, args: SSHCommandBuilder.terminalArgs(session),
                          environment: env, execName: "ssh", currentDirectory: NSHomeDirectory())
        watchExit()
    }

    /// Ждём, пока терминал получит окончательный размер (не дольше 0,4 с). Если размер меняется сразу
    /// после входа, bash перерисовывает первое приглашение и ставит курсор не туда.
    private func waitForLayout() async {
        var last = NSSize.zero
        for _ in 0..<10 {
            if view.window != nil, view.frame.size == last, last.width > 0 { return }
            last = view.window == nil ? .zero : view.frame.size
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { return }
        }
        // Вкладка открыта в фоне: берём размер той, что сейчас на экране.
        if view.window == nil, let size = visibleSize?(), size.width > 0 { view.setFrameSize(size) }
    }

    func reconnect() {
        guard state == .disconnected else { return }
        view.feed(text: "\r\n\u{1B}[2m— переподключение —\u{1B}[0m\r\n")
        // После обрыва сети (сон Mac, смена Wi-Fi) может остаться мёртвый мастер: новый ssh завис бы на нём.
        guard connectionBroken, isConnectionShared?() != true else { start(); return }
        state = .connecting
        fs.phase = .waiting
        let s = session
        masterTask?.cancel()
        masterTask = Task { [weak self] in
            await ControlMaster.exitAndWait(s)
            guard let self, !Task.isCancelled else { return }
            self.start()
        }
    }

    func setTunnels(_ list: [Tunnel]) { session.tunnels = list.isEmpty ? nil : list }

    /// Закрывает процесс; мастер гасим, только если его больше никто не использует.
    func close(masterStillUsed: Bool) {
        exitWatcher?.cancel()
        exitWatcher = nil
        masterTask?.cancel()
        stats.stop()
        fs.shutdown()
        tunnels.connectionLost()
        if state != .disconnected {
            let pid = view.process.shellPid
            view.terminate()
            // Забираем код выхода, чтобы не копить процессы-зомби.
            if pid > 0 { DispatchQueue.global().async { var st: Int32 = 0; waitpid(pid, &st, 0) } }
        }
        view.teardown()
        if !masterStillUsed { ControlMaster.exit(session) }
    }

    func send(_ text: String) { view.send(txt: text) }

    /// SwiftTerm 1.11.2 теряет processTerminated, если EOF из pty приходит раньше события выхода
    /// (так бывает при обрыве сети или kill). Следим за процессом ssh сами.
    private func watchExit() {
        exitWatcher?.cancel()
        let pid = view.process.shellPid
        guard pid > 0 else { return }
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                var status: Int32 = 0
                let r = waitpid(pid, &status, WNOHANG)
                self?.handleExit(status: r == pid ? status : nil)
            }
        }
        src.activate()
        exitWatcher = src
    }

    private func handleExit(status: Int32?) {
        guard state != .disconnected else { return }
        exitWatcher?.cancel()
        exitWatcher = nil
        masterTask?.cancel()
        // Сырой wait-статус: код выхода в старшем байте, номер сигнала — в младших битах.
        exitCode = status.map { s in (s & 0x7F) != 0 ? 128 + (s & 0x7F) : (s >> 8) & 0xFF }
        state = .disconnected
        fs.connectionLost()
        tunnels.connectionLost()
        onDisconnected?()
    }

    /// Служебная отправка, которая не размножается в multi-exec.
    func sendInternal(_ text: String) {
        view.suppressBroadcast = true
        view.send(txt: text)
        view.suppressBroadcast = false
    }

    /// Ввод с другой вкладки в режиме multi-exec.
    func receiveBroadcast(_ data: ArraySlice<UInt8>) {
        guard state == .connected else { return }
        view.sendDirect(data)
    }

    // MARK: - Поиск и сохранение вывода

    func find(_ action: NSFindPanelAction) {
        let item = NSMenuItem()
        item.tag = Int(action.rawValue)
        view.performFindPanelAction(item)
    }

    /// Весь буфер (с прокруткой) как текст, без хвостовых пустых строк.
    func outputText() -> String { text(of: .normal) }

    /// То, что сейчас видно на экране: для vim, htop и других полноэкранных программ — их экран.
    func screenText() -> String { text(of: view.getTerminal().isCurrentBufferAlternate ? .alt : .normal) }

    private func text(of kind: Terminal.BufferKind) -> String {
        let data = view.getTerminal().getBufferAsData(kind: kind)
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Монитор работает только пока вкладка активна и подключена; новое подключение сбрасывает историю.
    func updateStats() {
        switch state {
        case .connecting: stats.reset()
        case .connected: isActiveTab ? stats.start() : stats.stop()
        case .disconnected: stats.stop()
        }
    }

    /// Перезапуск после смены настроек монитора.
    func restartStats() {
        stats.stop()
        updateStats()
    }

    func focus() { view.window?.makeFirstResponder(view) }

    func clear() {
        // В vim, htop и подобных сброс сломал бы экран — просим программу перерисоваться.
        if view.getTerminal().isCurrentBufferAlternate { sendInternal("\u{0C}"); return }
        view.getTerminal().resetToInitialState()
        view.needsDisplay = true
        if state == .connected || state == .connecting { sendInternal("\u{0C}") }
    }

    func applySettings() {
        let theme = Prefs.currentTheme
        view.font = Prefs.font
        view.installColors(theme.ansi)
        view.nativeBackgroundColor = theme.background
        view.nativeForegroundColor = theme.foreground
        view.caretColor = theme.cursor
        view.selectedTextBackgroundColor = theme.selection
        view.layer?.backgroundColor = theme.background.cgColor
        let d = UserDefaults.standard
        view.copyOnSelect = d.bool(forKey: Prefs.copyOnSelect)
        view.pasteOnRightClick = d.bool(forKey: Prefs.pasteOnRightClick)
    }

    // MARK: - Follow terminal (OSC 7)

    /// Однократно подсовываем bash/zsh хук, печатающий OSC 7 с текущим каталогом.
    func installOSC7Hook() {
        guard !osc7Installed, state == .connected else { return }
        osc7Installed = true
        let hook = #" __mx7(){ printf '\033]7;file://%s%s\007' "${HOSTNAME:-$HOST}" "$PWD"; }; if [ -n "$ZSH_VERSION" ]; then precmd_functions+=(__mx7); elif [ -n "$BASH_VERSION" ]; then PROMPT_COMMAND="__mx7${PROMPT_COMMAND:+;$PROMPT_COMMAND}"; fi; clear"#
        sendInternal(hook + "\r")
    }

    static func path(fromOSC7 s: String) -> String? {
        var rest = Substring(s)
        if rest.hasPrefix("file://") {
            rest = rest.dropFirst(7)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            rest = rest[slash...]
        }
        guard rest.hasPrefix("/") else { return nil }
        let raw = String(rest)
        return raw.removingPercentEncoding ?? raw
    }

    func cdInTerminal(_ path: String) {
        sendInternal(" cd \(SSHCommandBuilder.quote(path))\r")
        focus()
    }
}

extension TerminalSession: @preconcurrency LocalProcessTerminalViewDelegate {
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let t = title.trimmingCharacters(in: .whitespaces)
        self.title = t.isEmpty ? session.displayName : t
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let d = directory, let p = Self.path(fromOSC7: d) else { return }
        fs.terminalDirectoryChanged(p)
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        handleExit(status: exitCode)
    }
}

/// Терминал с опциями copy-on-select / paste-on-right-click и клавишей R для переподключения.
final class MXTerminalView: LocalProcessTerminalView {
    weak var owner: TerminalSession?
    var copyOnSelect = false
    var pasteOnRightClick = false
    var suppressBroadcast = false

    private var mouseUpMonitor: Any?

    /// mouseUp в SwiftTerm не open, поэтому copy-on-select ловим локальным монитором событий.
    func installMouseMonitor() {
        guard mouseUpMonitor == nil else { return }
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            if let self, self.copyOnSelect, event.window === self.window, self.window != nil {
                DispatchQueue.main.async {
                    if self.selectionActive, self.window?.firstResponder === self { self.copy(self) }
                }
            }
            return event
        }
    }

    func teardown() {
        if let m = mouseUpMonitor { NSEvent.removeMonitor(m) }
        mouseUpMonitor = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        if pasteOnRightClick { paste(self) } else { super.rightMouseDown(with: event) }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let owner, owner.state == .disconnected {
            // «к» — та же клавиша в русской раскладке.
            if ["r", "R", "к", "К"].contains(String(decoding: data, as: UTF8.self)) { owner.reconnect() }
            return
        }
        if !suppressBroadcast { owner?.onInput?(data) }
        super.send(source: source, data: data)
    }

    /// Ответы самого терминала на запросы программ (позиция курсора, тип терминала) — не ввод пользователя.
    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        let previous = suppressBroadcast
        suppressBroadcast = true
        super.send(source: source, data: data)
        suppressBroadcast = previous
    }

    func sendDirect(_ data: ArraySlice<UInt8>) { super.send(source: self, data: data) }
}
