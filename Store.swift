import SwiftUI
import AppKit
import CoreGraphics

// MARK: - Store (JSON persistence, immutable mutations, auto-pause)

@MainActor final class Store: ObservableObject {
    @Published private(set) var todos: [Todo] = []
    @Published private(set) var workspaces: [Workspace] = []
    @Published private(set) var intervals: [TrackedInterval] = []   // source of truth for tracked time
    @Published private(set) var focus: [AppFocusSample] = []         // which app was frontmost during each interval
    @Published var migrationError: String? = nil                     // non-nil freezes writes + shows a blocking alert
    @Published var prompt: PausePrompt? = nil                        // non-blocking "welcome back" banner
    @Published var jumpToOverdue = false                             // set when a notification tap should open the Overdue tab
    @Published var notificationsDenied = false                       // set when the user declined the permission prompt
    @Published var showExport = false                                // File → Export… menu command

    private let tasksURL, wsURL, intervalsURL, runtimeURL, v1BakURL, focusURL: URL
    private var heartbeat: Timer?
    private var idleTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var pendingGap: IdleGap? = nil        // idle truncation awaiting the user's return
    private var suspended: Suspension? = nil       // sleep/lock/switch pause awaiting the matching resume event

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Docket", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tasksURL = dir.appendingPathComponent("tasks.json")
        wsURL = dir.appendingPathComponent("workspaces.json")
        intervalsURL = dir.appendingPathComponent("intervals.json")
        runtimeURL = dir.appendingPathComponent("runtime.json")
        v1BakURL = dir.appendingPathComponent("tasks.json.v1.bak")
        focusURL = dir.appendingPathComponent("focus.json")

        let fm = FileManager.default
        // One-time migration from the "Tarefas" prototype folder.
        let legacy = base.appendingPathComponent("Tarefas/tasks.json")
        if !fm.fileExists(atPath: tasksURL.path), fm.fileExists(atPath: legacy.path) {
            try? fm.copyItem(at: legacy, to: tasksURL)
        }

        if let data = try? Data(contentsOf: wsURL),
           let decoded = try? JSONDecoder().decode([Workspace].self, from: data) {
            workspaces = decoded
        }
        // Existing interval log (empty on a machine that never migrated).
        if let data = try? Data(contentsOf: intervalsURL),
           let decoded = try? JSONDecoder().decode([TrackedInterval].self, from: data) {
            intervals = decoded
        }
        if let data = try? Data(contentsOf: focusURL),
           let decoded = try? JSONDecoder().decode([AppFocusSample].self, from: data) {
            focus = decoded
        }

        // tasks.json: v2 is an object; v1 was a bare array.
        var loadedVersion = 2
        if let data = try? Data(contentsOf: tasksURL) {
            if let file = try? JSONDecoder().decode(TasksFile.self, from: data) {
                todos = file.tasks
                loadedVersion = file.schemaVersion
            } else if let bare = try? JSONDecoder().decode([Todo].self, from: data) {
                todos = bare
                loadedVersion = 1   // bare array → needs migration
            }
        }

        if loadedVersion < 2 { runMigration(now: Date()) }

        let runtime = (try? Data(contentsOf: runtimeURL)).flatMap { try? JSONDecoder().decode(Runtime.self, from: $0) }
        // Close intervals a crash / hard quit left open, using the last heartbeat.
        if intervals.contains(where: { $0.end == nil && !$0.isSynthetic }) {
            intervals = recoverOpenIntervals(intervals, lastHeartbeat: runtime?.lastHeartbeat, now: Date())
            saveIntervals()
        }
        if focus.contains(where: { $0.end == nil }) {
            focus = recoverOpenFocus(focus, lastHeartbeat: runtime?.lastHeartbeat, now: Date())
            saveFocus()
        }
        // A gap left pending by a quit-during-idle: default is to discard (interval already truncated).
        if runtime?.pendingGap != nil { persistRuntime(heartbeat: Date()) }

        startActivityMonitoring()
        updateDockBadge()
        configureNotifications()
    }

    // MARK: Persistence

    // ponytail: `.atomic` writes a temp file then renames — the required no-truncate semantics, from stdlib.
    private func atomicSave<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: [.atomic])
    }
    private func saveIntervals() { try? atomicSave(intervals, to: intervalsURL) }
    private func saveWorkspaces() { try? atomicSave(workspaces, to: wsURL) }
    private func saveFocus() { try? atomicSave(focus, to: focusURL) }
    private func persistRuntime(heartbeat: Date) {
        try? atomicSave(Runtime(lastHeartbeat: heartbeat, pendingGap: pendingGap), to: runtimeURL)
    }

    private func apply(_ transform: ([Todo]) -> [Todo]) {
        guard migrationError == nil else { return }
        todos = transform(todos)
        try? atomicSave(TasksFile(schemaVersion: 2, tasks: todos), to: tasksURL)
        updateDockBadge()
        scheduleNotificationsIfEnabled()   // deadlines/completion changed → refresh pending reminders
    }

    // v1 → v2: back up, synthesize intervals, then commit both files. Abort atomically on any error.
    private func runMigration(now: Date) {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: tasksURL.path), !fm.fileExists(atPath: v1BakURL.path) {
                try fm.copyItem(at: tasksURL, to: v1BakURL)   // never deleted
            }
            let synthetic = migrationIntervals(from: todos, now: now)
            try atomicSave(synthetic, to: intervalsURL)
            do {
                try atomicSave(TasksFile(schemaVersion: 2, tasks: todos), to: tasksURL)
            } catch {
                try? fm.removeItem(at: intervalsURL)   // roll back so the next launch retries cleanly
                throw error
            }
            intervals = synthetic
        } catch {
            migrationError = "Falha ao migrar seus dados (tasks.json v1 → v2):\n\(error.localizedDescription)\n\nNada foi apagado e seu tasks.json original está intacto. Feche o app e tente novamente."
        }
    }

    // MARK: Interval helpers

    // Workspace for a leaf: its own (top-level) or its parent's (subtask). nil = Inbox.
    private func ownerWorkspace(of leafID: UUID) -> UUID? {
        for t in todos {
            if t.id == leafID { return t.workspaceId }
            if t.subtasks.contains(where: { $0.id == leafID }) { return t.workspaceId }
        }
        return nil
    }
    private func node(_ id: UUID) -> Todo? {
        for t in todos {
            if t.id == id { return t }
            if let s = t.subtasks.first(where: { $0.id == id }) { return s }
        }
        return nil
    }
    // The node's own id plus its subtasks' ids (completing/deleting a parent covers its subtasks).
    private func leafIDs(of id: UUID) -> [UUID] {
        guard let n = node(id) else { return [id] }
        return [id] + n.subtasks.map(\.id)
    }
    private func openInterval(for id: UUID, at start: Date) {
        guard node(id) != nil, !hasOpenInterval(intervals, id) else { return }
        let iv = TrackedInterval(id: UUID(), taskID: id, workspaceID: ownerWorkspace(of: id),
                                 start: start, end: nil, stopReason: nil, isSynthetic: false)
        intervals = intervals + [iv]
        openFocus(for: iv.id, at: start)
    }
    // Close every open interval among `ids`. end is clamped so it can never precede start.
    private func closeOpen(for ids: [UUID], reason: StopReason, now: Date = Date()) {
        guard migrationError == nil else { return }
        let set = Set(ids)
        let closingIntervalIDs = Set(intervals.filter { $0.end == nil && set.contains($0.taskID) }.map(\.id))
        intervals = closeOpenIntervals(intervals, taskIDs: set, at: now, reason: reason)
        closeFocus(for: closingIntervalIDs, at: now)
        saveIntervals()
        updateMonitors()
    }
    private var openTaskIDs: [UUID] { intervals.filter { $0.end == nil }.map(\.taskID) }

    // MARK: Mutations

    func add(text: String, deadline: Date?, workspaceId: UUID? = nil) {
        apply { [Todo(text: text, deadline: deadline, workspaceId: workspaceId)] + $0 }
    }

    func addSub(parentId: UUID, text: String) {
        guard migrationError == nil else { return }
        // Gaining its first subtask, a task stops self-tracking, so close its own timer.
        closeOpen(for: [parentId], reason: .manual)
        apply { modify(parentId, in: $0) { copy($0) { $0.subtasks = $0.subtasks + [Todo(text: text)] } } }
    }

    // Starts a task or subtask. Multiple timers may run at once (no auto-pause of others).
    func start(_ id: UUID) {
        guard migrationError == nil else { return }
        openInterval(for: id, at: Date())
        saveIntervals()
        updateMonitors()
    }

    func pause(_ id: UUID) { closeOpen(for: [id], reason: .manual) }

    func complete(_ id: UUID) {
        guard migrationError == nil else { return }
        let now = Date()
        closeOpen(for: leafIDs(of: id), reason: .completed, now: now)
        apply { modify(id, in: $0) { t in
            copy(t) {
                $0.completedAt = now
                $0.subtasks = $0.subtasks.map { copy($0) { if $0.completedAt == nil { $0.completedAt = now } } }
            }
        } }
    }

    func reopen(_ id: UUID) { apply { modify(id, in: $0) { copy($0) { $0.completedAt = nil } } } }
    func setText(_ id: UUID, _ text: String) { apply { modify(id, in: $0) { copy($0) { $0.text = text } } } }
    func setDeadline(_ id: UUID, _ deadline: Date?) { apply { modify(id, in: $0) { copy($0) { $0.deadline = deadline } } } }
    func setNotes(_ id: UUID, _ notes: String) { apply { modify(id, in: $0) { copy($0) { $0.notes = notes } } } }

    func delete(_ id: UUID) {
        // Keep interval history (append-only) but close any open ones so a deleted
        // running task can't leave a dangling interval behind.
        closeOpen(for: leafIDs(of: id), reason: .manual)
        apply { remove(id, from: $0) }
    }

    // MARK: Derived reads (UI asks the store, never the Todo's dead time fields)

    func isRunning(_ id: UUID) -> Bool { hasOpenInterval(intervals, id) }
    func isWorking(_ t: Todo) -> Bool { isRunning(t.id) || t.subtasks.contains { isRunning($0.id) } }
    func hasRunningSub(_ t: Todo) -> Bool { t.subtasks.contains { isRunning($0.id) } }
    func ownTracked(_ id: UUID, now: Date = Date()) -> TimeInterval { ownTrackedSeconds(id, in: intervals, now: now) }
    func rollupTracked(_ t: Todo, now: Date = Date()) -> TimeInterval {
        rollupTrackedSeconds(nodeID: t.id, subtaskIDs: t.subtasks.map(\.id), in: intervals, now: now)
    }
    func status(of t: Todo, now: Date = Date()) -> Status {
        if t.completedAt != nil { return .done }
        if isRunning(t.id) { return .running }
        if ownTracked(t.id, now: now) > 0 { return .paused }
        return .todo
    }

    // MARK: Monitors (heartbeat + idle-poll lifecycle)

    private func updateMonitors() {
        let active = intervals.contains { $0.end == nil }
        if active { startHeartbeat() } else { stopHeartbeat() }
        // Poll while a timer runs, or while awaiting the user's return from idle.
        if active || pendingGap != nil { startIdlePolling() } else { stopIdlePolling() }
    }
    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        writeHeartbeat()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.writeHeartbeat() }
        }
    }
    private func stopHeartbeat() { heartbeat?.invalidate(); heartbeat = nil }
    private func writeHeartbeat() { persistRuntime(heartbeat: Date()) }

    // MARK: Auto-pause (idle / sleep / lock / user-switch / quit)

    private func startActivityMonitoring() {
        let ws = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()
        // Synchronous (queue: nil) so a sleep/lock close can't be lost to an async hop.
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { handler() }
            })
        }
        on(ws, NSWorkspace.willSleepNotification) { [weak self] in if DocketSettings.sleepEnabled { self?.suspend(.systemSleep) } }
        on(ws, NSWorkspace.didWakeNotification) { [weak self] in self?.offerResume() }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { [weak self] in if DocketSettings.lockEnabled { self?.suspend(.userSwitched) } }
        on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in self?.offerResume() }
        // Screen lock/unlock: undocumented but stable for a decade. If they don't fire, idle covers it.
        on(dnc, Notification.Name("com.apple.screenIsLocked")) { [weak self] in if DocketSettings.lockEnabled { self?.suspend(.screenLocked) } }
        on(dnc, Notification.Name("com.apple.screenIsUnlocked")) { [weak self] in self?.offerResume() }
        // Frontmost-app changes → app-focus tracking (only while a timer runs).
        on(ws, NSWorkspace.didActivateApplicationNotification) { [weak self] in self?.onFocusChange(at: Date()) }
    }

    // MARK: App focus (only the frontmost app name — never window titles/content)

    private func frontApp() -> (bundleID: String, name: String)? {
        guard let a = NSWorkspace.shared.frontmostApplication, let b = a.bundleIdentifier else { return nil }
        return (b, a.localizedName ?? b)
    }
    private func openFocus(for intervalID: UUID, at: Date) {
        guard DocketSettings.focusEnabled, let app = frontApp() else { return }
        focus = focus + [AppFocusSample(intervalID: intervalID, bundleID: app.bundleID, appName: app.name, start: at, end: nil)]
        saveFocus()
    }
    private func closeFocus(for intervalIDs: Set<UUID>, at: Date) {
        guard !intervalIDs.isEmpty else { return }
        var changed = false
        focus = focus.map { s in
            guard s.end == nil, intervalIDs.contains(s.intervalID) else { return s }
            changed = true
            var n = s; n.end = max(s.start, at); return n
        }
        if changed { saveFocus() }
    }
    private func onFocusChange(at now: Date) {
        let openIDs = Set(intervals.filter { $0.end == nil }.map(\.id))
        guard !openIDs.isEmpty, DocketSettings.focusEnabled else { return }
        closeFocus(for: openIDs, at: now)          // end the outgoing app's slice
        openIDs.forEach { openFocus(for: $0, at: now) }   // start the incoming app's slice
    }

    func clearFocusData() {
        focus = []
        try? FileManager.default.removeItem(at: focusURL)
    }

    // Build all CSVs in memory (pure), then write once. app_focus.csv is skipped
    // entirely when focus collection is off, per spec.
    func exportCSVs(_ config: ExportConfig, to dir: URL) throws {
        let now = Date()
        var files: [(String, String)] = [
            ("intervals.csv", intervalsCSV(intervals, todos, workspaces, config, now)),
            ("tasks.csv", tasksCSV(intervals, todos, workspaces, config, now)),
            ("daily.csv", dailyCSV(intervals, todos, workspaces, config, now)),
        ]
        if DocketSettings.focusEnabled {
            files.append(("app_focus.csv", appFocusCSV(intervals, focus, todos, config, now)))
        }
        for (name, content) in files {
            try Data(content.utf8).write(to: dir.appendingPathComponent(name), options: [.atomic])
        }
    }

    // Per-app breakdown for a task (its own + its subtasks' intervals).
    func focusBreakdown(_ t: Todo, now: Date = Date()) -> [(bundleID: String, appName: String, seconds: TimeInterval)] {
        let leaves = Set(leafIDs(of: t.id))
        let intIDs = Set(intervals.filter { leaves.contains($0.taskID) }.map(\.id))
        return appFocusBreakdown(intervalIDs: intIDs, in: focus, now: now)
    }

    // Close running timers for an away-event, remembering them so we can offer to resume.
    private func suspend(_ reason: StopReason) {
        let ids = openTaskIDs
        guard !ids.isEmpty else { return }
        closeOpen(for: ids, reason: reason)
        suspended = Suspension(reason: reason, taskIDs: ids)
    }

    private func offerResume() {
        guard let s = suspended else { return }
        suspended = nil
        let ids = s.taskIDs.filter { node($0) != nil && !hasOpenInterval(intervals, $0) }
        guard !ids.isEmpty else { return }
        prompt = PausePrompt(kind: .awayReturn(reason: s.reason), taskIDs: ids, at: Date())
    }

    // Called from applicationWillTerminate — close synchronously with a precise timestamp.
    func closeOnQuit() {
        let ids = openTaskIDs
        guard !ids.isEmpty else { return }
        closeOpen(for: ids, reason: .appQuit)
    }

    private func startIdlePolling() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIdle() }
        }
    }
    private func stopIdlePolling() { idleTimer?.invalidate(); idleTimer = nil }

    private func systemIdleSeconds() -> TimeInterval {
        // ponytail: ~0 = "any input event"; confirmed non-nil on this SDK. No permissions needed.
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func checkIdle() {
        let idle = systemIdleSeconds()
        let now = Date()
        if pendingGap == nil {
            guard DocketSettings.idleEnabled, intervals.contains(where: { $0.end == nil }) else { return }
            if idle >= DocketSettings.idleThreshold { beginIdleGap(idleSeconds: idle, now: now) }
        } else if prompt == nil {
            // Awaiting return; the user's first input resets idle toward zero.
            if idle < DocketSettings.idleThreshold { presentIdlePrompt(now: now) }
        }
    }

    // Truncate the timer at the instant idleness began (now − idle), not at detection.
    private func beginIdleGap(idleSeconds: TimeInterval, now: Date) {
        let gapStart = now.addingTimeInterval(-idleSeconds)
        let ids = openTaskIDs
        guard !ids.isEmpty else { return }
        closeOpen(for: ids, reason: .idle, now: gapStart)
        pendingGap = IdleGap(start: gapStart, taskIDs: ids)
        persistRuntime(heartbeat: now)
        updateMonitors()   // keep the idle poll alive to catch the return
    }

    private func presentIdlePrompt(now: Date) {
        guard let gap = pendingGap else { return }
        prompt = PausePrompt(kind: .idle(away: now.timeIntervalSince(gap.start)), taskIDs: gap.taskIDs, at: now)
    }

    // Idle banner actions.
    func resolveIdle(_ resolution: IdleResolution) {
        guard let gap = pendingGap else { prompt = nil; return }
        let now = prompt?.at ?? Date()
        switch resolution {
        case .discard:
            break   // interval already truncated at gapStart; do not resume
        case .count:
            for id in gap.taskIDs where node(id) != nil {
                intervals = intervals + [TrackedInterval(id: UUID(), taskID: id, workspaceID: ownerWorkspace(of: id),
                                                         start: gap.start, end: now, stopReason: .idle, isSynthetic: false)]
            }
            gap.taskIDs.forEach { openInterval(for: $0, at: now) }
        case .discardResume:
            gap.taskIDs.forEach { openInterval(for: $0, at: now) }
        }
        pendingGap = nil
        prompt = nil
        saveIntervals()
        persistRuntime(heartbeat: Date())
        updateMonitors()
    }

    // Away (sleep/lock/switch) banner action.
    func resumeAway(_ resume: Bool) {
        guard let p = prompt else { return }
        if resume { p.taskIDs.forEach { openInterval(for: $0, at: Date()) } }
        prompt = nil
        saveIntervals()
        updateMonitors()
    }

    // MARK: Workspaces

    @discardableResult
    func addWorkspace(name: String) -> UUID {
        let ws = Workspace(name: name)
        workspaces = workspaces + [ws]
        saveWorkspaces()
        return ws.id
    }

    func renameWorkspace(_ id: UUID, _ name: String) {
        workspaces = workspaces.map { ws in
            guard ws.id == id else { return ws }
            var n = ws; n.name = name; return n
        }
        saveWorkspaces()
    }

    // Removes the workspace; its tasks fall back to Inbox (never deleted).
    func deleteWorkspace(_ id: UUID) {
        workspaces = workspaces.filter { $0.id != id }
        saveWorkspaces()
        apply { $0.map { t in t.workspaceId == id ? copy(t) { $0.workspaceId = nil } : t } }
    }

    func setWorkspace(_ id: UUID, _ workspaceId: UUID?) {
        apply { modify(id, in: $0) { copy($0) { $0.workspaceId = workspaceId } } }
    }
}
