import SwiftUI
import AppKit

// Model, interval log, and pure aggregation live in Model.swift / Intervals.swift.

// MARK: - Store (JSON persistence, immutable mutations)

@MainActor final class Store: ObservableObject {
    @Published private(set) var todos: [Todo] = []
    @Published private(set) var workspaces: [Workspace] = []
    @Published private(set) var intervals: [TrackedInterval] = []   // source of truth for tracked time
    @Published var migrationError: String? = nil                     // non-nil freezes writes + shows a blocking alert

    private let tasksURL, wsURL, intervalsURL, runtimeURL, v1BakURL: URL
    private var heartbeat: Timer?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Docket", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tasksURL = dir.appendingPathComponent("tasks.json")
        wsURL = dir.appendingPathComponent("workspaces.json")
        intervalsURL = dir.appendingPathComponent("intervals.json")
        runtimeURL = dir.appendingPathComponent("runtime.json")
        v1BakURL = dir.appendingPathComponent("tasks.json.v1.bak")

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

        // Close intervals a crash / hard quit left open, using the last heartbeat.
        if intervals.contains(where: { $0.end == nil && !$0.isSynthetic }) {
            let last = (try? Data(contentsOf: runtimeURL))
                .flatMap { try? JSONDecoder().decode(Runtime.self, from: $0) }?.lastHeartbeat
            intervals = recoverOpenIntervals(intervals, lastHeartbeat: last, now: Date())
            saveIntervals()
        }
    }

    // MARK: Persistence

    // ponytail: `.atomic` writes a temp file then renames — the required no-truncate semantics, from stdlib.
    private func atomicSave<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: [.atomic])
    }
    private func saveIntervals() { try? atomicSave(intervals, to: intervalsURL) }
    private func saveWorkspaces() { try? atomicSave(workspaces, to: wsURL) }

    private func apply(_ transform: ([Todo]) -> [Todo]) {
        guard migrationError == nil else { return }
        todos = transform(todos)
        try? atomicSave(TasksFile(schemaVersion: 2, tasks: todos), to: tasksURL)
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
    private func closeOpen(for ids: [UUID], reason: StopReason, now: Date = Date()) {
        guard migrationError == nil else { return }
        let set = Set(ids)
        intervals = intervals.map { iv in
            guard iv.end == nil, set.contains(iv.taskID) else { return iv }
            var n = iv; n.end = now; n.stopReason = reason; return n
        }
        saveIntervals()
        stopHeartbeatIfIdle()
    }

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
        guard migrationError == nil, !hasOpenInterval(intervals, id) else { return }
        let iv = TrackedInterval(id: UUID(), taskID: id, workspaceID: ownerWorkspace(of: id),
                                 start: Date(), end: nil, stopReason: nil, isSynthetic: false)
        intervals = intervals + [iv]
        saveIntervals()
        startHeartbeat()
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

    // MARK: Heartbeat (crash safety)

    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        writeHeartbeat()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.writeHeartbeat() }
        }
    }
    private func stopHeartbeatIfIdle() {
        guard !intervals.contains(where: { $0.end == nil }) else { return }
        heartbeat?.invalidate(); heartbeat = nil
    }
    private func writeHeartbeat() { try? atomicSave(Runtime(lastHeartbeat: Date()), to: runtimeURL) }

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

// MARK: - Views

struct ContentView: View {
    @StateObject private var store = Store()
    @State private var tab = 0
    @State private var selection: Filter? = .all

    // Workspace create/rename dialog state.
    @State private var addingWS = false
    @State private var renamingWS = false
    @State private var wsName = ""
    @State private var renameTarget: Workspace? = nil

    private var filter: Filter { selection ?? .all }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .frame(minWidth: 720, minHeight: 580)
        // Migration failed: block the app rather than risk writing partial data.
        .alert("Não foi possível migrar seus dados", isPresented: .constant(store.migrationError != nil)) {
            Button("Sair do app") { NSApp.terminate(nil) }
        } message: {
            Text(store.migrationError ?? "")
        }
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Label("All", systemImage: "tray.full").tag(Filter.all)
            Label("Inbox", systemImage: "tray").tag(Filter.inbox)
            Section("Workspaces") {
                ForEach(store.workspaces) { ws in
                    Label(ws.name, systemImage: "folder")
                        .tag(Filter.workspace(ws.id))
                        .contextMenu {
                            Button("Rename") { renameTarget = ws; wsName = ws.name; renamingWS = true }
                            Button("Delete", role: .destructive) {
                                if selection == .workspace(ws.id) { selection = .all }
                                store.deleteWorkspace(ws.id)
                            }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 320)
        .safeAreaInset(edge: .bottom) {
            Button { wsName = ""; addingWS = true } label: {
                Label("New workspace", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .padding(10)
            .alert("New workspace", isPresented: $addingWS) {
                TextField("Name", text: $wsName)
                Button("Create") {
                    let n = wsName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !n.isEmpty { selection = .workspace(store.addWorkspace(name: n)) }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .alert("Rename workspace", isPresented: $renamingWS) {
            TextField("Name", text: $wsName)
            Button("Save") {
                let n = wsName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let t = renameTarget, !n.isEmpty { store.renameWorkspace(t.id, n) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Active").tag(0)
                Text("Done").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)
            Divider()
            Group {
                if tab == 0 { ActiveView(store: store, filter: filter) }
                else { DoneView(store: store, filter: filter) }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

struct ActiveView: View {
    @ObservedObject var store: Store
    let filter: Filter
    @State private var text = ""
    @State private var hasDeadline = false
    @State private var deadline = Date()

    private func working(_ t: Todo) -> Bool { store.isWorking(t) }
    // Running (own or a subtask's) first; then newest first.
    private var active: [Todo] {
        store.todos.filter { $0.completedAt == nil && filter.matches($0) }.sorted { a, b in
            let wa = working(a), wb = working(b)
            if wa != wb { return wa }
            return a.createdAt > b.createdAt
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    TextField("New task…", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(add)
                    Toggle(isOn: $hasDeadline) { Image(systemName: "calendar") }
                        .toggleStyle(.button)
                        .help("Add due date")
                    Button("Add", action: add)
                        .buttonStyle(.borderedProminent)
                }
                if hasDeadline {
                    HStack(spacing: 8) {
                        Image(systemName: "flag").foregroundStyle(.secondary)
                        DatePicker("Due:", selection: $deadline, displayedComponents: .date)
                        Spacer()
                    }
                    .font(.callout)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(12)
            .animation(.easeInOut(duration: 0.15), value: hasDeadline)
            Divider()
            if active.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(active) { TaskCard(store: store, task: $0) }
                    }
                    .padding(12)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(.tertiary)
            Text("No active tasks").foregroundStyle(.secondary)
            Text("Add one above to get started.").font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func add() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        store.add(text: t, deadline: hasDeadline ? deadline : nil, workspaceId: filter.workspaceId)
        text = ""; hasDeadline = false
    }
}

struct IconButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: icon).frame(width: 24, height: 24) }
            .buttonStyle(.borderless)
            .help(help)
    }
}

struct NotesEditor: View {
    let title: String
    @Binding var text: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextEditor(text: $text)
                .font(.body)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.gray.opacity(0.3)))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { onSave(text); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 440, height: 320)
    }
}

struct TaskCard: View {
    @ObservedObject var store: Store
    let task: Todo
    @State private var editing = false
    @State private var draft = ""
    @State private var expanded = false
    @State private var newSub = ""
    @State private var editingNotes = false
    @State private var notesDraft = ""

    private var dotColor: Color {
        if task.isParent {
            if store.hasRunningSub(task) { return .accentColor }
            return store.rollupTracked(task) > 0 ? .orange : .secondary
        }
        switch store.status(of: task) {
        case .running: return .accentColor
        case .paused: return .orange
        default: return .secondary
        }
    }
    private var doneSubs: Int { task.subtasks.filter { $0.completedAt != nil }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle().fill(dotColor).frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.text).fontWeight(.medium)
                        .onTapGesture(count: 2) { draft = task.text; editing = true }
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let now = ctx.date
                        HStack(spacing: 12) {
                            Label(dm(task.createdAt), systemImage: "calendar")
                            if task.isParent {
                                let agg = store.rollupTracked(task, now: now)
                                let running = store.hasRunningSub(task)
                                Label(running ? fmtClock(agg) : fmtDur(agg), systemImage: "clock")
                                    .foregroundStyle(running ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    .fontWeight(running ? .semibold : .regular)
                                    .monospacedDigit()
                            } else if store.isRunning(task.id) {
                                Label(fmtClock(store.ownTracked(task.id, now: now)), systemImage: "clock")
                                    .foregroundStyle(.tint).fontWeight(.semibold).monospacedDigit()
                            } else if store.ownTracked(task.id) > 0 {
                                Label(fmtDur(store.ownTracked(task.id)), systemImage: "clock").monospacedDigit()
                            }
                            if let dl = task.deadline {
                                let overdue = dl < Calendar.current.startOfDay(for: now)
                                Label(dm(dl), systemImage: "flag")
                                    .foregroundStyle(overdue ? .red : .secondary)
                                    .fontWeight(overdue ? .semibold : .regular)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !task.notes.isEmpty {
                        HStack(alignment: .top, spacing: 5) {
                            Image(systemName: "note.text")
                            Text(task.notes).lineLimit(2)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .onTapGesture(count: 2) { notesDraft = task.notes; editingNotes = true }
                    }
                }
                Spacer()
                if !task.subtasks.isEmpty {
                    Text("\(doneSubs)/\(task.subtasks.count)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.gray.opacity(0.15)))
                }
                if !task.isParent {
                    if store.isRunning(task.id) {
                        IconButton(icon: "pause.fill", help: "Pause") { store.pause(task.id) }
                    } else {
                        IconButton(icon: "play.fill", help: "Start") { store.start(task.id) }
                    }
                }
                IconButton(icon: "checkmark", help: "Complete") { store.complete(task.id) }
                IconButton(icon: "trash", help: "Delete") { store.delete(task.id) }
                IconButton(icon: expanded ? "chevron.down" : "chevron.right", help: "Subtasks") {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                }
            }
            if expanded {
                VStack(spacing: 6) {
                    ForEach(task.subtasks) { SubtaskRow(store: store, task: $0) }
                    HStack(spacing: 6) {
                        Image(systemName: "plus").font(.caption).foregroundStyle(.secondary)
                        TextField("New subtask…", text: $newSub)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(addSub)
                    }
                }
                .padding(.leading, 19)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .textBackgroundColor))
                .shadow(color: .black.opacity(0.05), radius: 1.5, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(store.isRunning(task.id) ? Color.accentColor.opacity(0.6) : Color.gray.opacity(0.15),
                              lineWidth: store.isRunning(task.id) ? 1.5 : 1)
        )
        .contextMenu {
            Button("Add subtask") { withAnimation { expanded = true } }
            Button("Edit") { draft = task.text; editing = true }
            Button("Notes…") { notesDraft = task.notes; editingNotes = true }
            Menu("Move to") {
                Button("Inbox") { store.setWorkspace(task.id, nil) }
                ForEach(store.workspaces) { ws in
                    Button(ws.name) { store.setWorkspace(task.id, ws.id) }
                }
            }
            Button("Delete", role: .destructive) { store.delete(task.id) }
        }
        .alert("Edit task", isPresented: $editing) {
            TextField("Text", text: $draft)
            Button("Save") {
                let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { store.setText(task.id, t) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $editingNotes) {
            NotesEditor(title: "Notes", text: $notesDraft) { store.setNotes(task.id, $0) }
        }
    }

    private func addSub() {
        let t = newSub.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        store.addSub(parentId: task.id, text: t)
        newSub = ""
        expanded = true
    }
}

struct SubtaskRow: View {
    @ObservedObject var store: Store
    let task: Todo
    @State private var editing = false
    @State private var draft = ""
    @State private var editingNotes = false
    @State private var notesDraft = ""

    private var dotColor: Color {
        switch store.status(of: task) {
        case .running: return .accentColor
        case .paused: return .orange
        case .done: return .green
        case .todo: return .secondary
        }
    }

    var body: some View {
        let done = task.completedAt != nil
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            Text(task.text)
                .strikethrough(done)
                .foregroundStyle(done ? .secondary : .primary)
                .onTapGesture(count: 2) { draft = task.text; editing = true }
            if store.isRunning(task.id) {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(fmtClock(store.ownTracked(task.id, now: ctx.date)))
                        .font(.caption).monospacedDigit().fontWeight(.semibold).foregroundStyle(.tint)
                }
            } else if store.ownTracked(task.id) > 0 {
                Text(fmtDur(store.ownTracked(task.id))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            if !task.notes.isEmpty {
                Image(systemName: "note.text").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if done {
                IconButton(icon: "arrow.uturn.left", help: "Reopen") { store.reopen(task.id) }
            } else {
                if store.isRunning(task.id) {
                    IconButton(icon: "pause.fill", help: "Pause") { store.pause(task.id) }
                } else {
                    IconButton(icon: "play.fill", help: "Start") { store.start(task.id) }
                }
                IconButton(icon: "checkmark", help: "Complete") { store.complete(task.id) }
            }
            IconButton(icon: "trash", help: "Delete") { store.delete(task.id) }
        }
        .font(.callout)
        .contextMenu {
            Button("Edit") { draft = task.text; editing = true }
            Button("Notes…") { notesDraft = task.notes; editingNotes = true }
            Button("Delete", role: .destructive) { store.delete(task.id) }
        }
        .alert("Edit subtask", isPresented: $editing) {
            TextField("Text", text: $draft)
            Button("Save") {
                let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { store.setText(task.id, t) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $editingNotes) {
            NotesEditor(title: "Notes", text: $notesDraft) { store.setNotes(task.id, $0) }
        }
    }
}

struct DoneView: View {
    @ObservedObject var store: Store
    let filter: Filter

    private var groups: [(day: Date, items: [Todo])] {
        let done = store.todos.compactMap { t -> (Date, Todo)? in
            guard let c = t.completedAt, filter.matches(t) else { return nil }
            return (Calendar.current.startOfDay(for: c), t)
        }
        return Dictionary(grouping: done, by: { $0.0 })
            .map { (day: $0.key, items: $0.value.map(\.1).sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        if groups.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "moon.zzz").font(.largeTitle).foregroundStyle(.tertiary)
                Text("No completed tasks yet").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(groups, id: \.day) { g in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text(dayLabel(g.day)).font(.headline)
                                Text("· \(g.items.count) task\(g.items.count == 1 ? "" : "s")")
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Spacer()
                                Label(fmtDur(g.items.reduce(0) { $0 + store.rollupTracked($1) }), systemImage: "clock")
                                    .font(.subheadline).foregroundStyle(.tint).monospacedDigit()
                            }
                            ForEach(g.items) { DoneCard(store: store, task: $0) }
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private func dayLabel(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? "Today" : d.formatted(.dateTime.day().month().year().locale(enUS))
    }
}

struct DoneCard: View {
    @ObservedObject var store: Store
    let task: Todo

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.text)
                    Label("created \(dm(task.createdAt))", systemImage: "calendar")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Label(fmtDur(store.rollupTracked(task)), systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                IconButton(icon: "arrow.uturn.left", help: "Reopen") { store.reopen(task.id) }
                IconButton(icon: "trash", help: "Delete") { store.delete(task.id) }
            }
            if !task.subtasks.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(task.subtasks) { sub in
                        HStack(spacing: 8) {
                            Image(systemName: sub.completedAt != nil ? "checkmark.circle.fill" : "circle")
                                .font(.caption2).foregroundStyle(sub.completedAt != nil ? .green : .secondary)
                            Text(sub.text).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if store.ownTracked(sub.id) > 0 {
                                Text(fmtDur(store.ownTracked(sub.id))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(.leading, 28)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .textBackgroundColor))
                .shadow(color: .black.opacity(0.05), radius: 1.5, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10).strokeBorder(Color.gray.opacity(0.15), lineWidth: 1)
        )
    }
}

@main
struct DocketApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
