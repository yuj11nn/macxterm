import AppKit
import SwiftUI

/// Вкладка «Туннели»: порты сервера, доступные на Mac (и наоборот), включаются на живом соединении.
struct TunnelsPanel: View {
    @Environment(AppState.self) private var app

    var body: some View {
        if let tab = app.activeTab {
            TunnelList(tab: tab, manager: tab.tunnels).id(tab.id)
        } else {
            placeholder("Подключитесь к серверу, чтобы открывать его порты на этом Mac", icon: "arrow.left.arrow.right")
        }
    }
}

private struct TunnelList: View {
    @Environment(AppState.self) private var app
    let tab: TerminalSession
    let manager: TunnelManager
    @State private var editing: Tunnel?

    private var tunnels: [Tunnel] { app.tunnels(of: tab) }
    private var connected: Bool { tab.state == .connected }

    /// Порты сервера без своего туннеля; порт самого ssh не предлагаем.
    private var suggestions: [TunnelManager.ServerPort] {
        let used = Set(tunnels.filter { $0.kind == .local }.map(\.targetPort))
        return manager.serverPorts.filter { !used.contains($0.port) && $0.port != tab.session.port && $0.process != "sshd" }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            List {
                Section {
                    if tunnels.isEmpty {
                        Text("Туннель открывает порт сервера на вашем Mac: базу данных, веб-панель или приложение, закрытое от интернета.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(tunnels) { t in
                        TunnelRow(tab: tab, tunnel: t, state: manager.state(t), connected: connected) { editing = t }
                    }
                } header: { Text("Туннели") }

                if connected {
                    Section {
                        if suggestions.isEmpty {
                            Text(manager.isScanning ? "Ищем открытые порты…" : "Других портов не найдено")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        ForEach(suggestions) { p in
                            ServerPortRow(port: p) { open(p) }
                        }
                    } header: {
                        HStack {
                            Text("Порты сервера")
                            Spacer()
                            Button { manager.scan() } label: { Image(systemName: "arrow.clockwise") }
                                .buttonStyle(.borderless).disabled(manager.isScanning)
                                .padding(.trailing, 10).help("Найти заново").accessibilityLabel("Найти порты заново")
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .sheet(item: $editing) { t in
            TunnelEditor(tunnel: t, isNew: !tunnels.contains { $0.id == t.id }) { app.saveTunnel($0, in: tab) }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(tab.session.displayName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            if !connected { Text("не подключено").font(.system(size: 11)).foregroundStyle(.secondary) }
            Spacer()
            Button {
                editing = Tunnel(listenPort: TunnelManager.suggestLocalPort(for: 8080, avoiding: usedPorts), targetPort: 80)
            } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless).help("Новый туннель").accessibilityLabel("Новый туннель")
        }
        .padding(.horizontal, 12).frame(height: 34)
    }

    private var usedPorts: Set<Int> { Set(tunnels.filter { $0.kind != .remote }.map(\.listenPort)) }

    private func open(_ p: TunnelManager.ServerPort) {
        let local = TunnelManager.suggestLocalPort(for: p.port, avoiding: usedPorts)
        app.saveTunnel(Tunnel(name: p.process, listenPort: local, targetPort: p.port), in: tab)
        app.showToast("\(p.title) теперь на localhost:\(local)", icon: "arrow.left.arrow.right")
    }
}

private struct TunnelRow: View {
    @Environment(AppState.self) private var app
    let tab: TerminalSession
    let tunnel: Tunnel
    let state: TunnelManager.State
    let connected: Bool
    let onEdit: () -> Void

    private var color: Color {
        switch state { case .on: .green; case .starting: .yellow; case .failed: .red; case .off: .secondary.opacity(0.4) }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(tunnel.displayName).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(tunnel.summary).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if case .failed(let m) = state {
                    Text(m).font(.system(size: 10)).foregroundStyle(.red).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if state == .on, let url = tunnel.browserURL {
                Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "safari") }
                    .buttonStyle(.borderless).help("Открыть \(url.absoluteString)").accessibilityLabel("Открыть в браузере")
            }
            Toggle("", isOn: Binding(get: { state == .on || state == .starting },
                                     set: { $0 ? tab.tunnels.start(tunnel) : tab.tunnels.stop(tunnel) }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden().disabled(!connected)
                .accessibilityLabel(tunnel.displayName)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .help(tunnel.summary)
        .contextMenu {
            if let url = tunnel.browserURL {
                Button("Открыть в браузере") { NSWorkspace.shared.open(url) }.disabled(state != .on)
            }
            if tunnel.kind != .remote {
                Button("Копировать адрес") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tunnel.localAddress, forType: .string)
                    app.showToast("Адрес скопирован", icon: "doc.on.doc")
                }
            }
            Button("Изменить…", action: onEdit)
            Divider()
            Button("Удалить", role: .destructive) { app.deleteTunnel(tunnel, in: tab) }
        }
    }
}

private struct ServerPortRow: View {
    let port: TunnelManager.ServerPort
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(port.port)").font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 42, alignment: .trailing)
            Text(port.title).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            Button("Открыть", action: action).controlSize(.small)
                .help("Сделать порт \(port.port) сервера доступным на этом Mac")
        }
    }
}

private struct TunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var tunnel: Tunnel
    let isNew: Bool
    let onSave: (Tunnel) -> Void
    @State private var listen: String
    @State private var target: String

    init(tunnel: Tunnel, isNew: Bool, onSave: @escaping (Tunnel) -> Void) {
        _tunnel = State(initialValue: tunnel)
        _listen = State(initialValue: String(tunnel.listenPort))
        _target = State(initialValue: String(tunnel.targetPort))
        self.isNew = isNew
        self.onSave = onSave
    }

    private var result: Tunnel? {
        var t = tunnel
        t.name = t.name.trimmingCharacters(in: .whitespaces)
        t.targetHost = t.targetHost.trimmingCharacters(in: .whitespaces)
        guard let l = Int(listen), Tunnel.isValidPort(l) else { return nil }
        t.listenPort = l
        if t.kind != .dynamic {
            guard let p = Int(target), Tunnel.isValidPort(p), Tunnel.isValidHost(t.targetHost) else { return nil }
            t.targetPort = p
        }
        return t
    }

    private var hint: String {
        switch tunnel.kind {
        case .local: "Порт сервера откроется на вашем Mac. Хост — как он виден с сервера: 127.0.0.1 или адрес во внутренней сети."
        case .remote: "Порт вашего Mac станет доступен на сервере — например, чтобы показать локальный сайт или принять вебхук."
        case .dynamic: "Прокси SOCKS5 на этом Mac: программы, где он указан, выходят в сеть через сервер."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Направление", selection: $tunnel.kind) {
                        ForEach(Tunnel.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    TextField("Название", text: $tunnel.name, prompt: Text("необязательно"))
                    TextField(tunnel.kind == .remote ? "Порт на сервере" : "Порт на Mac", text: $listen)
                    if tunnel.kind != .dynamic {
                        TextField(tunnel.kind == .remote ? "Хост со стороны Mac" : "Хост со стороны сервера", text: $tunnel.targetHost)
                        TextField(tunnel.kind == .remote ? "Порт на Mac" : "Порт на сервере", text: $target)
                    }
                    Toggle("Включать при подключении", isOn: $tunnel.autoStart)
                } footer: {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Добавить" : "Сохранить") {
                    if let r = result { onSave(r); dismiss() }
                }
                .keyboardShortcut(.defaultAction).disabled(result == nil)
            }
            .padding(14)
        }
        .frame(width: 420)
    }
}
