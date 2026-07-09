import AppKit
import UserNotifications

// Local, opt-in reminders for overdue/due tasks. Authorization is requested only
// when the user enables the feature in Settings — never at launch.
extension Store {
    private var center: UNUserNotificationCenter { .current() }

    // Dock badge = overdue count (all workspaces). Works without notification permission.
    func updateDockBadge() {
        let n = overdueTasks(todos, now: Date()).count
        NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    // Register the actionable category and reschedule if already authorized. Never prompts.
    func configureNotifications() {
        let start = UNNotificationAction(identifier: NotificationID.startAction, title: "Começar agora", options: [.foreground])
        let snooze = UNNotificationAction(identifier: NotificationID.snoozeAction, title: "Adiar 1 dia", options: [])
        let category = UNNotificationCategory(identifier: NotificationID.category, actions: [start, snooze], intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
        scheduleNotificationsIfEnabled()
    }

    // First-time enable from Settings → this is where the permission prompt happens.
    func enableNotifications() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
            if granted {
                notificationsDenied = false
                await rescheduleNotifications()
            } else {
                UserDefaults.standard.set(false, forKey: DocketSettings.Key.notify)
                notificationsDenied = true
            }
        } catch {
            UserDefaults.standard.set(false, forKey: DocketSettings.Key.notify)
        }
    }

    func disableNotifications() {
        center.removeAllPendingNotificationRequests()
    }

    func scheduleNotificationsIfEnabled() {
        guard DocketSettings.notifyEnabled else { return }
        Task {
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            await rescheduleNotifications()
        }
    }

    // Replace all pending Docket notifications with a fresh set from current tasks.
    // Rescheduling on every task change keeps ≤1 pending reminder per task and drops
    // completed tasks automatically — so no separate per-task anti-spam bookkeeping.
    func rescheduleNotifications() async {
        center.removeAllPendingNotificationRequests()
        guard DocketSettings.notifyEnabled else { return }
        let now = Date()
        let minutes = DocketSettings.summaryMinutes
        let cal = Calendar.current
        var requests: [UNNotificationRequest] = []

        // 1. Daily summary of overdue + due-today tasks (only when there are any).
        let overdue = overdueTasks(todos, now: now)
        let dueToday = dueTodayTasks(todos, now: now)
        if !overdue.isEmpty || !dueToday.isEmpty {
            var parts: [String] = []
            if !overdue.isEmpty { parts.append(overdue.count == 1 ? "1 vencida" : "\(overdue.count) vencidas") }
            if !dueToday.isEmpty { parts.append(dueToday.count == 1 ? "1 vence hoje" : "\(dueToday.count) vencem hoje") }
            let c = UNMutableNotificationContent()
            c.title = "Tarefas pendentes"
            c.body = parts.joined(separator: " · ")
            c.sound = .default
            var comps = DateComponents(); comps.hour = minutes / 60; comps.minute = minutes % 60
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
            requests.append(UNNotificationRequest(identifier: NotificationID.summary, content: c, trigger: trigger))
        }

        // 2. A "due today" reminder per task, on its due day at the summary time.
        // Docket deadlines are date-only, so we fire at the summary time rather than a spurious time-of-day.
        let due = todos
            .filter { $0.completedAt == nil }
            .compactMap { t -> (Todo, Date)? in
                guard let d = t.deadline else { return nil }
                let fire = cal.startOfDay(for: d).addingTimeInterval(Double(minutes * 60))
                return fire > now ? (t, fire) : nil
            }
            .sorted { $0.1 < $1.1 }
            .prefix(60)   // ponytail: the system caps pending requests at 64; keep the soonest
        for (t, fire) in due {
            let c = UNMutableNotificationContent()
            c.title = t.text
            c.body = "Vence hoje"
            c.sound = .default
            c.categoryIdentifier = NotificationID.category
            c.userInfo = ["taskID": t.id.uuidString]
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            requests.append(UNNotificationRequest(identifier: NotificationID.due(t.id), content: c, trigger: trigger))
        }

        for r in requests { try? await center.add(r) }
    }
}

enum NotificationID {
    static let category = "OVERDUE"
    static let startAction = "START_TIMER"
    static let snoozeAction = "SNOOZE_1D"
    static let summary = "docket.summary"
    static func due(_ id: UUID) -> String { "docket.due.\(id.uuidString)" }
}
