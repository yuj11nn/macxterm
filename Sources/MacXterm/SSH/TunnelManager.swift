import Foundation
import Observation

/// Туннели одной вкладки: открываются и закрываются на живом соединении через ControlMaster.
@MainActor @Observable
final class TunnelManager {
    enum State: Equatable { case off, starting, on, failed(String) }

    /// Порт, который слушает сервер (для подсказок «открыть на Mac»).
    struct ServerPort: Identifiable, Hashable, Sendable {
        let port: Int
        let process: String
        var id: Int { port }
        var title: String { process.isEmpty ? (Tunnel.knownPorts[port] ?? "Порт \(port)") : process }
    }

    private(set) var states: [UUID: State] = [:]
    private(set) var serverPorts: [ServerPort] = []
    private(set) var isScanning = false
    @ObservationIgnored private let session: Session
    /// Меняется при каждом обрыве: ответы от прошлого соединения игнорируются.
    @ObservationIgnored private var generation = 0

    init(session: Session) { self.session = session }

    func state(_ t: Tunnel) -> State { states[t.id] ?? .off }
    var activeCount: Int { states.values.filter { $0 == .on }.count }

    func connectionReady(_ tunnels: [Tunnel]) {
        for t in tunnels where t.autoStart { start(t) }
        scan()
    }

    func connectionLost() {
        generation += 1
        states = [:]
        serverPorts = []
        isScanning = false
    }

    func start(_ t: Tunnel) {
        let current = state(t)
        guard current != .on, current != .starting else { return }
        states[t.id] = .starting
        let gen = generation
        Task {
            let error = await ControlMaster.forward(session, t, open: true)
            guard gen == generation else { return }
            // Пока открывали, туннель успели выключить или удалить.
            guard states[t.id] == .starting else {
                if error == nil { _ = await ControlMaster.forward(session, t, open: false) }
                return
            }
            states[t.id] = error.map { .failed(Self.explain($0, t)) } ?? .on
        }
    }

    func stop(_ t: Tunnel) {
        let wasOn = state(t) == .on
        states[t.id] = nil
        guard wasOn else { return }
        Task { _ = await ControlMaster.forward(session, t, open: false) }
    }

    private static func explain(_ error: String, _ t: Tunnel) -> String {
        if t.kind != .remote, !isLocalPortFree(t.listenPort) { return "Порт \(t.listenPort) на этом Mac уже занят" }
        if t.kind == .remote { return "Сервер не открыл порт \(t.listenPort): он занят или пробросы запрещены (AllowTcpForwarding)" }
        return error.split(separator: "\n").first.map(String.init) ?? error
    }

    // MARK: - Порты сервера

    /// Какие TCP-порты слушает сервер (ss, а если его нет — netstat).
    func scan() {
        guard !isScanning else { return }
        isScanning = true
        let gen = generation
        Task {
            let script = "ss -Htlnp 2>/dev/null || ss -Htln 2>/dev/null || netstat -tln 2>/dev/null | grep LISTEN"
            let r = try? await SSHRunner(session: session).run("sh -s", stdin: Data(script.utf8), timeout: 15)
            guard gen == generation else { return }
            serverPorts = Self.parsePorts(r?.stdout ?? "")
            isScanning = false
        }
    }

    /// Строки `LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=1,fd=6))` или `tcp 0 0 0.0.0.0:80 0.0.0.0:* LISTEN`.
    nonisolated static func parsePorts(_ text: String) -> [ServerPort] {
        var found: [Int: String] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 5, let colon = f[3].lastIndex(of: ":"),
                  let port = Int(f[3][f[3].index(after: colon)...]), Tunnel.isValidPort(port) else { continue }
            var name = ""
            if let a = line.range(of: "((\""), let b = line[a.upperBound...].firstIndex(of: "\"") { name = String(line[a.upperBound..<b]) }
            if (found[port] ?? "").isEmpty { found[port] = name }
        }
        return found.map { ServerPort(port: $0.key, process: $0.value) }.sorted { $0.port < $1.port }
    }

    // MARK: - Порты Mac

    nonisolated static func isLocalPortFree(_ port: Int) -> Bool {
        guard Tunnel.isValidPort(port) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(port).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// Свободный порт на Mac для порта сервера: тот же номер, для системных (< 1024) — 80 → 8080, 443 → 8443.
    nonisolated static func suggestLocalPort(for port: Int, avoiding used: Set<Int>) -> Int {
        let start = port < 1024 ? port + 8000 : port
        return (start...min(65535, start + 200)).first { !used.contains($0) && isLocalPortFree($0) } ?? start
    }
}
