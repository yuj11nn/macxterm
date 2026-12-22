import Foundation

/// SSH-туннель (проброс порта), сохраняется вместе с сессией.
struct Tunnel: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case local, remote, dynamic
        var id: String { rawValue }
        var title: String {
            switch self {
            case .local: "С сервера на Mac"
            case .remote: "С Mac на сервер"
            case .dynamic: "SOCKS-прокси"
            }
        }
    }

    var id: UUID = UUID()
    var name: String = ""
    var kind: Kind = .local
    /// Порт, который слушаем: на Mac (local, dynamic) или на сервере (remote).
    var listenPort: Int
    var targetHost: String = "127.0.0.1"
    var targetPort: Int
    /// Включать сразу после подключения.
    var autoStart: Bool = true

    /// Аргументы ssh. Слушаем только loopback — туннель не виден из сети.
    var sshArgs: [String] {
        let host = targetHost.contains(":") ? "[\(targetHost)]" : targetHost
        switch kind {
        case .local: return ["-L", "127.0.0.1:\(listenPort):\(host):\(targetPort)"]
        case .remote: return ["-R", "127.0.0.1:\(listenPort):\(host):\(targetPort)"]
        case .dynamic: return ["-D", "127.0.0.1:\(listenPort)"]
        }
    }

    var localAddress: String { "localhost:\(listenPort)" }

    var summary: String {
        let target = (targetHost == "127.0.0.1" || targetHost == "localhost") ? ":\(targetPort)" : "\(targetHost):\(targetPort)"
        switch kind {
        case .local: return "\(localAddress) → \(target)"
        case .remote: return "сервер:\(listenPort) → Mac \(target)"
        case .dynamic: return "SOCKS5 \(localAddress)"
        }
    }

    var displayName: String {
        if !name.isEmpty { return name }
        return kind == .dynamic ? "SOCKS-прокси" : (Self.knownPorts[targetPort] ?? "Порт \(targetPort)")
    }

    /// Адрес для браузера; для баз данных и прокси не показываем.
    var browserURL: URL? {
        guard kind == .local, !Self.nonWebPorts.contains(targetPort) else { return nil }
        let scheme = targetPort == 443 || targetPort == 8443 ? "https" : "http"
        return URL(string: "\(scheme)://\(localAddress)")
    }

    static let knownPorts: [Int: String] = [
        21: "FTP", 25: "SMTP", 53: "DNS", 80: "HTTP", 443: "HTTPS", 1433: "SQL Server", 3000: "Веб-приложение", 3306: "MySQL",
        3389: "RDP", 5432: "PostgreSQL", 5900: "VNC", 6379: "Redis", 8080: "HTTP", 8443: "HTTPS", 9000: "Веб-панель",
        9090: "Prometheus", 9200: "Elasticsearch", 11211: "Memcached", 27017: "MongoDB",
    ]
    private static let nonWebPorts: Set<Int> = [21, 22, 25, 53, 1433, 3306, 3389, 5432, 5900, 6379, 11211, 27017]

    static func isValidPort(_ p: Int) -> Bool { (1...65535).contains(p) }

    /// Имя хоста без пробелов, управляющих символов и ведущего дефиса.
    static func isValidHost(_ h: String) -> Bool {
        !h.isEmpty && !h.hasPrefix("-") && !h.contains { $0.isWhitespace || $0 == "/" || $0 == "@" || $0 == "[" || $0 == "]" }
    }
}
