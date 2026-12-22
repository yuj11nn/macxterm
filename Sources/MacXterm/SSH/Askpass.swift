import AppKit
import Foundation

/// Режим `--askpass`: ssh вызывает нас через `Resources/askpass.sh` и ждёт секрет в stdout.
enum Askpass {
    static func run(arguments: [String]) -> Never {
        let prompt = arguments.joined(separator: " ")
        let env = ProcessInfo.processInfo.environment
        guard let sid = env["MACXTERM_SID"], let id = UUID(uuidString: sid) else { exit(1) }
        if let kind = secretKind(prompt, sessionHost: env["MACXTERM_HOST"] ?? "") {
            guard let secret = Keychain.get(id, kind: kind) else { exit(1) }
            answer(secret)
        }
        // Код 2FA, пароль промежуточного хоста и т.п.: сохранённый пароль сюда отдавать нельзя — спрашиваем.
        guard let typed = MainActor.assumeIsolated({ ask(prompt) }) else { exit(1) }
        answer(typed)
    }

    private static func answer(_ s: String) -> Never {
        FileHandle.standardOutput.write(Data((s + "\n").utf8))
        exit(0)
    }

    /// Какой сохранённый секрет подходит к запросу; nil — никакой, нужно спросить пользователя.
    static func secretKind(_ prompt: String, sessionHost: String, resolve: (String) -> String? = resolvedHostName) -> Keychain.Kind? {
        let p = prompt.lowercased()
        if p.contains("passphrase") { return .passphrase }
        guard p.contains("password") || p.contains("пароль") else { return nil }
        if ["one-time", "verification", "new password", "current password", "otp"].contains(where: p.contains) { return nil }
        // «root@host's password:» или «(root@host) Password:»; другой хост — это ProxyJump.
        guard let host = promptHost(p) else { return .password }
        let own = sessionHost.lowercased()
        return host == own || resolve(sessionHost)?.lowercased() == host ? .password : nil
    }

    static func promptHost(_ prompt: String) -> String? {
        for pattern in [#"^\(\S*@([^\s)]+)\)"#, #"^\S*@(\S+)'s password"#] {
            guard let r = try? NSRegularExpression(pattern: pattern),
                  let m = r.firstMatch(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)),
                  let g = Range(m.range(at: 1), in: prompt) else { continue }
            return String(prompt[g])
        }
        return nil
    }

    /// HostName алиаса из ~/.ssh/config.
    static func resolvedHostName(_ host: String) -> String? {
        guard Session.isValidAddress(host: host, user: "") else { return nil }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: SSHCommandBuilder.ssh)
        p.arguments = ["-G", host]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(separator: "\n").first { $0.hasPrefix("hostname ") }.map { String($0.dropFirst(9)) }
    }

    @MainActor
    private static func ask(_ prompt: String) -> String? {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let alert = NSAlert()
        alert.messageText = "Сервер запрашивает данные для входа"
        alert.informativeText = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Продолжить")
        alert.addButton(withTitle: "Отмена")
        alert.window.initialFirstResponder = field
        alert.window.level = .floating
        app.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    /// Путь к askpass.sh внутри бандла (nil при запуске не из .app).
    static var scriptPath: String? {
        let p = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/askpass.sh").path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }
}
