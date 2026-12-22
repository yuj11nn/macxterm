import SwiftUI

struct SettingsView: View {
    @AppStorage(Prefs.theme) private var theme = TerminalTheme.defaultDark.rawValue
    @AppStorage(Prefs.fontName) private var fontName = Prefs.systemMono
    @AppStorage(Prefs.fontSize) private var fontSize = 13.0
    @AppStorage(Prefs.copyOnSelect) private var copyOnSelect = false
    @AppStorage(Prefs.pasteOnRightClick) private var pasteOnRightClick = false
    @AppStorage(Prefs.statsEnabledKey) private var statsEnabled = true
    @AppStorage(Prefs.statsIntervalKey) private var statsInterval = 3.0
    @AppStorage(AgentController.enabledKey) private var agentEnabled = false
    @AppStorage(AgentController.confirmKey) private var agentConfirm = true
    @AppStorage(Prefs.restoreTabs) private var restoreTabs = true
    @State private var fonts = Prefs.monospacedFonts

    var body: some View {
        // Одним списком окно не помещается на экран небольшого MacBook.
        TabView {
            general.tabItem { Label("Основные", systemImage: "gearshape") }
            agent.tabItem { Label("Агент", systemImage: "sparkles") }
        }
        .frame(width: 440)
    }

    private var general: some View {
        Form {
            Section("Запуск") {
                Toggle("Открывать вкладки прошлого сеанса", isOn: $restoreTabs)
            }
            Section("Терминал") {
                Picker("Тема", selection: $theme) {
                    ForEach(TerminalTheme.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Picker("Шрифт", selection: $fontName) {
                    ForEach(fonts, id: \.self) { Text($0).tag($0) }
                }
                Stepper(value: $fontSize, in: 8...32, step: 1) {
                    LabeledContent("Размер", value: "\(Int(fontSize)) pt")
                }
            }
            Section("Мышь") {
                Toggle("Копировать выделенный текст", isOn: $copyOnSelect)
                Toggle("Вставка правой кнопкой", isOn: $pasteOnRightClick)
            }
            Section("Монитор сервера") {
                Toggle("Показывать метрики в строке состояния", isOn: $statsEnabled)
                Picker("Интервал опроса", selection: $statsInterval) {
                    ForEach([1.0, 2, 3, 5, 10, 30], id: \.self) { Text("\(Int($0)) с").tag($0) }
                }
                .disabled(!statsEnabled)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var agent: some View {
        Form {
            Section {
                Toggle("Разрешить ИИ-агентам (MCP) работать с серверами", isOn: $agentEnabled)
                Toggle("Спрашивать перед командами и записью файлов", isOn: $agentConfirm)
                    .disabled(!agentEnabled)
                AgentSetupCard().disabled(!agentEnabled)
            } footer: {
                Text("Любой MCP-клиент (Claude, Cursor, Codex, VS Code и другие) подключается к MacXterm локально и работает с сохранёнными сессиями. Пароли остаются в Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}
