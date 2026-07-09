import SwiftUI

// Auto-pause preferences. Stored in UserDefaults so both the Settings pane
// (@AppStorage) and the Store (static reads) see the same values, no plumbing.
enum DocketSettings {
    enum Key {
        static let idle = "autoPauseIdle"
        static let sleep = "autoPauseSleep"
        static let lock = "autoPauseLock"
        static let idleMinutes = "idleThresholdMinutes"
    }

    // Defaults are registered at launch, so an unset key reads as "on" / 5 min.
    static let defaults: [String: Any] = [
        Key.idle: true, Key.sleep: true, Key.lock: true, Key.idleMinutes: 5.0,
    ]

    static var idleEnabled: Bool { UserDefaults.standard.bool(forKey: Key.idle) }
    static var sleepEnabled: Bool { UserDefaults.standard.bool(forKey: Key.sleep) }
    static var lockEnabled: Bool { UserDefaults.standard.bool(forKey: Key.lock) }
    static var idleThreshold: TimeInterval {
        max(60, UserDefaults.standard.double(forKey: Key.idleMinutes) * 60)   // floor at 1 min
    }
}

struct SettingsView: View {
    @AppStorage(DocketSettings.Key.idle) private var idle = true
    @AppStorage(DocketSettings.Key.sleep) private var sleep = true
    @AppStorage(DocketSettings.Key.lock) private var lock = true
    @AppStorage(DocketSettings.Key.idleMinutes) private var idleMinutes = 5.0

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
        }
        .formStyle(.grouped)
        .frame(width: 400, height: 240)
    }
}
