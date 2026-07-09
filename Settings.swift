import SwiftUI

// Auto-pause preferences. Stored in UserDefaults so both the Settings pane
// (@AppStorage) and the Store (static reads) see the same values, no plumbing.
enum DocketSettings {
    enum Key {
        static let idle = "autoPauseIdle"
        static let sleep = "autoPauseSleep"
        static let lock = "autoPauseLock"
        static let idleMinutes = "idleThresholdMinutes"
        static let focus = "collectAppFocus"
        static let notify = "notifyOverdue"
        static let summaryMinutes = "overdueSummaryMinutes"   // minutes since midnight; default 09:00
    }

    // Defaults are registered at launch, so an unset key reads as "on" / 5 min.
    // Notifications default OFF: they must not prompt for permission until the user opts in.
    static let defaults: [String: Any] = [
        Key.idle: true, Key.sleep: true, Key.lock: true, Key.idleMinutes: 5.0, Key.focus: true,
        Key.notify: false, Key.summaryMinutes: 540,
    ]

    static var idleEnabled: Bool { UserDefaults.standard.bool(forKey: Key.idle) }
    static var sleepEnabled: Bool { UserDefaults.standard.bool(forKey: Key.sleep) }
    static var lockEnabled: Bool { UserDefaults.standard.bool(forKey: Key.lock) }
    static var focusEnabled: Bool { UserDefaults.standard.bool(forKey: Key.focus) }
    static var notifyEnabled: Bool { UserDefaults.standard.bool(forKey: Key.notify) }
    static var summaryMinutes: Int {
        let m = UserDefaults.standard.integer(forKey: Key.summaryMinutes)
        return (0..<1440).contains(m) ? m : 540
    }
    static var idleThreshold: TimeInterval {
        max(60, UserDefaults.standard.double(forKey: Key.idleMinutes) * 60)   // floor at 1 min
    }
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @AppStorage(DocketSettings.Key.idle) private var idle = true
    @AppStorage(DocketSettings.Key.sleep) private var sleep = true
    @AppStorage(DocketSettings.Key.lock) private var lock = true
    @AppStorage(DocketSettings.Key.idleMinutes) private var idleMinutes = 5.0
    @AppStorage(DocketSettings.Key.focus) private var focus = true
    @AppStorage(DocketSettings.Key.notify) private var notify = false
    @AppStorage(DocketSettings.Key.summaryMinutes) private var summaryMinutes = 540
    @State private var confirmClear = false

    // Bridges the minutes-since-midnight Int to a DatePicker.
    private var summaryTime: Binding<Date> {
        Binding(
            get: { Calendar.current.startOfDay(for: Date()).addingTimeInterval(Double(summaryMinutes * 60)) },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                summaryMinutes = (c.hour ?? 9) * 60 + (c.minute ?? 0)
            }
        )
    }

    var body: some View {
        Form {
            Section("Pausar o timer automaticamente quando…") {
                Toggle("…eu ficar ocioso", isOn: $idle)
                if idle {
                    Stepper(value: $idleMinutes, in: 1...120, step: 1) {
                        Text("Após \(Int(idleMinutes)) min sem atividade")
                    }
                }
                Toggle("…o Mac entrar em repouso", isOn: $sleep)
                Toggle("…a tela for bloqueada", isOn: $lock)
            }
            Section("Foco por app") {
                Toggle("Registrar o app em foco durante o timer", isOn: $focus)
                Text("Guarda apenas o nome do app em primeiro plano (ex.: Xcode, Slack), e só enquanto um timer está rodando. Nunca coleta títulos de janela, URLs ou conteúdo. Fica só neste Mac, em focus.json — o app não faz nenhuma conexão de rede.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Apagar todos os dados de foco", role: .destructive) { confirmClear = true }
                    .confirmationDialog("Apagar todos os dados de foco?", isPresented: $confirmClear, titleVisibility: .visible) {
                        Button("Apagar", role: .destructive) { store.clearFocusData() }
                        Button("Cancelar", role: .cancel) {}
                    }
            }
            Section("Notificações") {
                Toggle("Avisar sobre tarefas vencidas", isOn: $notify)
                    .onChange(of: notify) { _, on in
                        if on { Task { await store.enableNotifications() } }
                        else { store.disableNotifications() }
                    }
                if notify {
                    DatePicker("Resumo diário às", selection: summaryTime, displayedComponents: .hourAndMinute)
                        .onChange(of: summaryMinutes) { _, _ in store.scheduleNotificationsIfEnabled() }
                }
                if store.notificationsDenied {
                    Text("Permissão negada. Ative o Docket em Ajustes do Sistema › Notificações para receber avisos.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 430, height: 560)
    }
}
