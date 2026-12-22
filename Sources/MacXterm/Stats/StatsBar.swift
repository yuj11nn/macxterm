import SwiftUI

/// Нижняя строка состояния: подключение и метрики сервера активной вкладки.
struct StatsBar: View {
    let tab: TerminalSession?

    var body: some View {
        HStack(spacing: 8) {
            if let tab {
                ConnectionLabel(tab: tab).fixedSize().layoutPriority(1)
                Group {
                    if tab.state == .connected { MetricsRow(poller: tab.stats) } else { Color.clear }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .clipped()
            } else {
                Text("Не подключено").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct ConnectionLabel: View {
    let tab: TerminalSession

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(destination).font(.system(size: 11, design: .monospaced)).lineLimit(1)
            if tab.state != .connected {
                Text(tab.state == .connecting ? "подключение…" : "отключено")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .help(tab.session.destination + (tab.session.port != 22 ? ":\(tab.session.port)" : ""))
    }

    private var destination: String {
        let s = tab.session
        var d = s.destination + (s.port != 22 ? ":\(s.port)" : "")
        if let h = tab.stats.stats?.hostname, !h.isEmpty, h != s.host, !s.host.hasPrefix(h + ".") {
            d += "  (\(h))"
        }
        return d
    }

    private var color: Color {
        switch tab.state { case .connected: .green; case .connecting: .yellow; case .disconnected: .red }
    }
}

private enum Metric: Hashable { case cpu, mem, disk, load, net, uptime }

private struct MetricsRow: View {
    let poller: StatsPoller
    @State private var open: Metric?
    @AppStorage(Prefs.statsEnabledKey) private var enabled = true

    var body: some View {
        if !enabled {
            EmptyView()
        } else if poller.unavailable {
            Label("stats unavailable", systemImage: "chart.line.downtrend.xyaxis")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .help("Сервер не отдаёт /proc (не Linux) — метрики недоступны")
        } else if let st = poller.stats {
            // Если окно узкое — менее важные метрики прячутся (всё равно доступны в поповерах).
            ViewThatFits(in: .horizontal) {
                metrics(st, level: 0)
                metrics(st, level: 1)
                metrics(st, level: 2)
                metrics(st, level: 3)
            }
        } else {
            ProgressView().controlSize(.mini)
        }
    }

    /// level 0 — всё; 1 — без uptime; 2 — ещё без load; 3 — только CPU, RAM, диск.
    private func metrics(_ st: ServerStats, level: Int) -> some View {
        HStack(spacing: 2) {
            chip(.cpu, help: "Загрузка процессора") {
                let cpu = st.cpu ?? 0
                Image(systemName: "cpu").foregroundStyle(.secondary)
                Sparkline(values: poller.cpuHistory, color: .load(cpu)).frame(width: level >= 3 ? 36 : 60, height: 14)
                Text(st.cpu.map { String(format: "%3.0f%%", $0) } ?? " —").monospacedDigit()
                    .frame(minWidth: 30, alignment: .trailing)
            }
            chip(.mem, help: "Память: занято / всего") {
                Image(systemName: "memorychip").foregroundStyle(.secondary)
                Text(level >= 3 ? String(format: "%.0f%%", st.memPercent) : "\(Fmt.bytes(st.memUsed)) / \(Fmt.bytes(st.memTotal))").monospacedDigit()
                    .foregroundStyle(st.memPercent >= 90 ? Color.red : Color.primary)
            }
            chip(.disk, help: "Заполнение корневого раздела") {
                Image(systemName: "internaldrive").foregroundStyle(.secondary)
                Text("\(st.diskPercent)%").monospacedDigit()
                    .foregroundStyle(st.diskPercent >= 90 ? Color.red : Color.primary)
            }
            if level < 2 {
                chip(.load, help: "Load average (1, 5, 15 мин)") {
                    Image(systemName: "gauge.with.dots.needle.33percent").foregroundStyle(.secondary)
                    Text(st.load.map { String(format: "%.2f", $0) }.joined(separator: " ")).monospacedDigit()
                        .foregroundStyle((st.load.first ?? 0) > Double(st.cores) ? Color.orange : Color.primary)
                }
            }
            if level < 3 {
                chip(.net, help: "Сеть: приём / передача") {
                    Text("↓ \(Fmt.rate(st.rxRate))  ↑ \(Fmt.rate(st.txRate))").monospacedDigit()
                }
            }
            if level < 1 {
                chip(.uptime, help: "Время работы сервера") {
                    Image(systemName: "clock").foregroundStyle(.secondary)
                    Text(Fmt.uptime(st.uptime))
                }
            }
        }
        .font(.system(size: 11))
        .fixedSize()
    }

    private func chip<C: View>(_ m: Metric, help: String, @ViewBuilder _ content: () -> C) -> some View {
        Button { open = m } label: {
            HStack(spacing: 4) { content() }
                .padding(.horizontal, 6).frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(open == m ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .popover(isPresented: Binding(get: { open == m }, set: { if !$0, open == m { open = nil } }), arrowEdge: .top) {
            StatsDetail(poller: poller, metric: m)
        }
    }
}

/// Поповер с подробностями по метрике. Размер не должен меняться после открытия: macOS растягивает
/// открытый поповер вниз, и он накрывает строку метрик и уходит под Dock.
private struct StatsDetail: View {
    let poller: StatsPoller
    let metric: Metric
    @State private var processes: [ProcessUsage]?
    @State private var partitions: [Partition]

    init(poller: StatsPoller, metric: Metric) {
        self.poller = poller
        self.metric = metric
        _partitions = State(initialValue: Array((poller.knownPartitions ?? []).prefix(10)))
    }

    var body: some View {
        if let st = poller.stats {
            VStack(alignment: .leading, spacing: 10) {
                switch metric {
                case .cpu:
                    header("Процессор", "cpu")
                    Sparkline(values: poller.cpuHistory, color: .load(st.cpu ?? 0))
                        .frame(width: 260, height: 60)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                    row("Сейчас", st.cpu.map { String(format: "%.1f %%", $0) } ?? "—")
                    row("Среднее за период", avg.map { String(format: "%.1f %%", $0) } ?? "—")
                    row("Пик за период", poller.cpuHistory.max().map { String(format: "%.1f %%", $0) } ?? "—")
                    row("Ядер", "\(st.cores)")
                    processList
                case .mem:
                    header("Память", "memorychip")
                    bar(st.memPercent)
                    row("Занято", "\(Fmt.bytes(st.memUsed)) из \(Fmt.bytes(st.memTotal))")
                    row("Доступно", Fmt.bytes(st.memTotal - st.memUsed))
                    if st.swapTotal > 0 {
                        row("Swap", "\(Fmt.bytes(st.swapUsed)) из \(Fmt.bytes(st.swapTotal))")
                    } else {
                        row("Swap", "нет")
                    }
                    processList
                case .disk:
                    header("Диск /", "internaldrive")
                    bar(Double(st.diskPercent))
                    row("Занято", "\(Fmt.bytes(st.diskUsed)) из \(Fmt.bytes(st.diskTotal))")
                    row("Свободно", Fmt.bytes(st.diskTotal > st.diskUsed ? st.diskTotal - st.diskUsed : 0))
                    if !partitions.isEmpty {
                        Divider()
                        ForEach(partitions) { p in
                            row(p.mount, "\(Fmt.bytes(p.used)) из \(Fmt.bytes(p.total))  ·  \(p.percent)%")
                        }
                    }
                case .load:
                    header("Load average", "gauge.with.dots.needle.33percent")
                    ForEach(Array(zip(["1 мин", "5 мин", "15 мин"], st.load)), id: \.0) { name, v in
                        row(name, String(format: "%.2f  (%.0f%% от %d %@)", v, v / Double(st.cores) * 100, st.cores,
                                         st.cores % 10 == 1 && st.cores % 100 != 11 ? "ядра" : "ядер"))
                    }
                case .net:
                    header("Сеть (физические интерфейсы)", "network")
                    row("Приём", Fmt.rate(st.rxRate))
                    row("Передача", Fmt.rate(st.txRate))
                case .uptime:
                    header("Сервер", "server.rack")
                    row("Хост", st.hostname.isEmpty ? "—" : st.hostname)
                    row("Работает", Fmt.uptime(st.uptime, long: true))
                    row("Запущен", Date(timeIntervalSinceNow: -st.uptime).formatted(date: .abbreviated, time: .shortened))
                }
                Text("Обновление каждые \(Int(Prefs.statsInterval)) с").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(14)
            .frame(width: 288, alignment: .leading)
            .task { await loadDetails() }
        }
    }

    /// Место под все строки занято сразу, ещё до ответа сервера.
    @ViewBuilder
    private var processList: some View {
        Divider()
        ZStack(alignment: .topLeading) {
            VStack(spacing: 10) {
                ForEach(0..<StatsPoller.processLimit, id: \.self) { _ in processRow("…", "0", "0") }
            }
            .hidden()
            if let processes, !processes.isEmpty {
                VStack(spacing: 10) {
                    ForEach(processes) { p in processRow(p.name, "\(p.id)", String(format: "%.1f %%", p.percent)) }
                }
            } else {
                Text(processes == nil ? "Загружаю процессы…" : "Сервер не отдал список процессов")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func processRow(_ name: String, _ pid: String, _ value: String) -> some View {
        HStack {
            Text(name).lineLimit(1).truncationMode(.middle)
            Text(pid).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            Spacer(minLength: 16)
            Text(value).monospacedDigit().lineLimit(1)
        }
        .font(.callout)
    }

    private func loadDetails() async {
        while !Task.isCancelled {
            switch metric {
            case .cpu, .mem: processes = await poller.topProcesses(byMemory: metric == .mem)
            case .disk:
                // Обновляем числа; новые разделы появятся при следующем открытии.
                let fresh = await poller.loadPartitions()
                partitions = partitions.map { old in fresh.first { $0.id == old.id } ?? old }
            default: return
            }
            try? await Task.sleep(for: .seconds(max(3, Prefs.statsInterval)))
        }
    }

    private var avg: Double? {
        poller.cpuHistory.isEmpty ? nil : poller.cpuHistory.reduce(0, +) / Double(poller.cpuHistory.count)
    }

    private func header(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon).font(.headline)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 16)
            Text(v).monospacedDigit().lineLimit(1).textSelection(.enabled).layoutPriority(1)
        }
        .font(.callout)
    }

    private func bar(_ p: Double) -> some View {
        ProgressView(value: max(0, min(100, p)), total: 100).tint(.load(p))
    }
}

/// Форматирование размеров, скоростей и времени работы.
enum Fmt {
    /// «1 объект», «2 объекта», «5 объектов».
    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let d = n % 10, h = n % 100
        return "\(n) " + (d == 1 && h != 11 ? one : (2...4).contains(d) && !(12...14).contains(h) ? few : many)
    }

    static func bytes(_ b: UInt64) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ", "ПБ"]
        var v = Double(b), i = 0
        while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
        return i == 0 ? "\(b) Б" : String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[i])
    }

    static func rate(_ r: Double?) -> String {
        guard let r else { return "—" }
        let kb = r / 1024
        if kb >= 1024 { return String(format: "%.1f МБ/с", kb / 1024) }
        return String(format: kb >= 100 ? "%.0f КБ/с" : "%.1f КБ/с", kb)
    }

    static func uptime(_ t: TimeInterval, long: Bool = false) -> String {
        let s = Int(t)
        let d = s / 86400, h = s % 86400 / 3600, m = s % 3600 / 60
        if long { return "\(d) д \(h) ч \(m) мин" }
        if d > 0 { return "\(d)д \(h)ч" }
        if h > 0 { return "\(h)ч \(m)м" }
        return "\(m)м"
    }
}
