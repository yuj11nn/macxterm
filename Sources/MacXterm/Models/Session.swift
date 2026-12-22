import Foundation

enum AuthType: String, Codable, CaseIterable, Identifiable, Sendable {
    case password, key, agent
    var id: String { rawValue }
    var title: String {
        switch self {
        case .password: "Пароль"
        case .key: "Ключ"
        case .agent: "SSH-агент / config"
        }
    }
}

/// Сохранённая SSH-сессия. Пароли сюда никогда не попадают — только в Keychain.
struct Session: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var port: Int = 22
    var user: String = ""
    var authType: AuthType = .password
    var keyPath: String?
    var folderId: UUID?
    var color: String?
    var initialRemoteDir: String?
    var extraSSHArgs: String?
    var tunnels: [Tunnel]?
    var createdAt: Date = Date()
    var lastUsed: Date?

    /// `user@host` или просто `host`.
    var destination: String { user.isEmpty ? host : "\(user)@\(host)" }
    var displayName: String { name.isEmpty ? destination : name }
    /// Одно и то же подключение: ControlPath ssh зависит только от пользователя, хоста и порта.
    func sharesConnection(with o: Session) -> Bool { user == o.user && host == o.host && port == o.port }

    /// Адрес, который нельзя перепутать с опцией ssh (`-oProxyCommand=…`).
    static func isValidAddress(host: String, user: String) -> Bool {
        !host.isEmpty && !host.hasPrefix("-") && !user.hasPrefix("-")
            && !(host + user).contains { $0.isWhitespace || $0.isNewline }
    }

    /// Разбор быстрого ввода: `user@host:port`, `ssh://…`, `[::1]:22`.
    /// С `allowOptions` принимает и целую команду: `ssh -p 2222 -i ~/.ssh/key user@host`.
    /// Для агента опции запрещены: `-o ProxyCommand=…` выполнил бы команду на Mac без подтверждения.
    static func parse(quick: String, allowOptions: Bool = false) -> Session? {
        var tokens = SSHCommandBuilder.splitArgs(quick)[...]
        if tokens.first == "ssh" { tokens.removeFirst() }
        var dest: String?, port: Int?, user: String?, key: String?, extra: [String] = []
        while let t = tokens.popFirst() {
            guard t.hasPrefix("-"), t.count > 1 else {
                guard dest == nil else { return nil }  // удалённая команда после адреса не поддерживается
                dest = t
                continue
            }
            guard allowOptions else { return nil }
            let flag = t[t.index(after: t.startIndex)]
            guard SSHCommandBuilder.optionsWithValue.contains(flag) else { extra.append(t); continue }
            guard let value = t.count > 2 ? String(t.dropFirst(2)) : tokens.popFirst() else { return nil }
            switch flag {
            case "p":
                guard let p = Int(value) else { return nil }
                port = p
            case "l": user = value
            case "i": key = value
            default: extra += ["-\(flag)", value]
            }
        }
        guard var s = dest else { return nil }
        if s.hasPrefix("ssh://") { s.removeFirst(6); if s.hasSuffix("/") { s.removeLast() } }
        if let at = s.lastIndex(of: "@") {
            user = String(s[..<at]); s = String(s[s.index(after: at)...])
        }
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let tail = s[s.index(after: close)...]
            if tail.hasPrefix(":") {
                guard let p = Int(tail.dropFirst()) else { return nil }
                port = p
            } else if !tail.isEmpty { return nil }
            s = String(s[s.index(after: s.startIndex)..<close])
        } else if s.filter({ $0 == ":" }).count == 1, let colon = s.firstIndex(of: ":") {
            guard let p = Int(s[s.index(after: colon)...]) else { return nil }
            port = p; s = String(s[..<colon])
        }
        guard isValidAddress(host: s, user: user ?? ""), Tunnel.isValidPort(port ?? 22) else { return nil }
        return Session(name: s, host: s, port: port ?? 22, user: user ?? "", authType: key == nil ? .agent : .key, keyPath: key,
                       extraSSHArgs: extra.isEmpty ? nil : SSHCommandBuilder.joinArgs(extra))
    }
}

enum SessionColor: String, CaseIterable, Identifiable {
    case none, red, orange, yellow, green, blue, purple, gray
    var id: String { rawValue }
}
