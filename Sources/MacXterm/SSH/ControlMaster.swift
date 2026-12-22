import Foundation

/// Управление мультиплексором ssh (`-O check` / `-O exit`).
enum ControlMaster {
    static func isReady(_ s: Session) async -> Bool {
        let r = try? await ProcessRunner.run(SSHCommandBuilder.ssh, SSHCommandBuilder.controlArgs(s, "check"))
        return r?.code == 0
    }

    /// Опрос, пока пользователь логинится в терминале: каждые 300 мс, через минуту — раз в секунду.
    /// Без `timeout` ждёт до отмены задачи (процесс ssh завершился или вкладку закрыли).
    static func waitReady(_ s: Session, timeout: Duration? = nil) async -> Bool {
        let start = ContinuousClock.now
        while !Task.isCancelled {
            let elapsed = ContinuousClock.now - start
            if let timeout, elapsed >= timeout { return false }
            if await isReady(s) { return !Task.isCancelled }
            try? await Task.sleep(for: .milliseconds(elapsed < .seconds(60) ? 300 : 1000))
        }
        return false
    }

    static func exit(_ s: Session) {
        Task.detached { await exitAndWait(s) }
    }

    static func exitAndWait(_ s: Session) async {
        _ = try? await ProcessRunner.run(SSHCommandBuilder.ssh, SSHCommandBuilder.controlArgs(s, "exit"), timeout: 3)
    }

    /// Открыть или закрыть проброс порта на живом соединении. Возвращает текст ошибки.
    static func forward(_ s: Session, _ t: Tunnel, open: Bool) async -> String? {
        do {
            let r = try await ProcessRunner.run(SSHCommandBuilder.ssh,
                                                SSHCommandBuilder.controlArgs(s, open ? "forward" : "cancel", forward: t.sshArgs), timeout: 15)
            if r.code == 0 { return nil }
            return r.stderr.isEmpty ? "ssh: код \(r.code)" : r.stderr
        } catch { return error.localizedDescription }
    }
}
