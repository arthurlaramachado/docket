import SwiftUI
import AppKit
import UserNotifications

// Model / intervals in Model.swift + Intervals.swift; Store in Store.swift; Settings in Settings.swift.

// MARK: - Views

struct ContentView: View {
    @ObservedObject var store: Store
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
        // Non-blocking "welcome back" banner (idle / sleep / lock resume).
        .overlay(alignment: .bottom) {
            if let prompt = store.prompt {
                PausePromptBanner(store: store, prompt: prompt)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.prompt?.id)
        // Migration failed: block the app rather than risk writing partial data.
        .alert("Não foi possível migrar seus dados", isPresented: .constant(store.migrationError != nil)) {
            Button("Sair do app") { NSApp.terminate(nil) }
        } message: {
            Text(store.migrationError ?? "")
        }
        .sheet(isPresented: $store.showExport) { ExportView(store: store) }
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

    private var overdueCount: Int { overdueTasks(store.todos, now: Date()).filter { filter.matches($0) }.count }

    private var detail: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Active").tag(0)
                Text(overdueCount > 0 ? "Overdue (\(overdueCount))" : "Overdue").tag(1)
                Text("Done").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)
            Divider()
            Group {
                switch tab {
                case 1: OverdueView(store: store, filter: filter)
                case 2: DoneView(store: store, filter: filter)
                default: ActiveView(store: store, filter: filter)
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        // A notification tap asked to open the Overdue tab.
        .onChange(of: store.jumpToOverdue) { _, jump in
            if jump { tab = 1; store.jumpToOverdue = false }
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
            let focus = store.focusBreakdown(task)
            if !focus.isEmpty { FocusBar(breakdown: focus).padding(.leading, 19) }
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
            let focus = store.focusBreakdown(task)
            if !focus.isEmpty { FocusBar(breakdown: focus).padding(.leading, 28) }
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

struct OverdueView: View {
    @ObservedObject var store: Store
    let filter: Filter   // follows the sidebar selection, like the Done tab

    private var items: [Todo] {
        overdueTasks(store.todos, now: Date()).filter { filter.matches($0) }
    }

    var body: some View {
        if items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.seal").font(.largeTitle).foregroundStyle(.tertiary)
                Text("Nothing overdue").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(items) { OverdueRow(store: store, task: $0) }
                }
                .padding(12)
            }
        }
    }
}

struct OverdueRow: View {
    @ObservedObject var store: Store
    let task: Todo

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(.red).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.text).fontWeight(.medium)
                if let d = task.deadline {
                    Label(overdueLabel(d), systemImage: "flag").font(.caption).foregroundStyle(.red)
                }
            }
            Spacer()
            if !task.isParent {
                if store.isRunning(task.id) {
                    IconButton(icon: "pause.fill", help: "Pause") { store.pause(task.id) }
                } else {
                    IconButton(icon: "play.fill", help: "Start") { store.start(task.id) }
                }
            }
            Menu {
                Button("Adiar 1 dia") { snooze(1) }
                Button("Adiar 1 semana") { snooze(7) }
                Button("Limpar prazo") { store.setDeadline(task.id, nil) }
            } label: {
                Image(systemName: "calendar.badge.clock").frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).fixedSize().help("Adiar / limpar prazo")
            IconButton(icon: "checkmark", help: "Complete") { store.complete(task.id) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.red.opacity(0.25)))
    }

    private func snooze(_ days: Int) {
        let base = Calendar.current.startOfDay(for: Date())
        store.setDeadline(task.id, Calendar.current.date(byAdding: .day, value: days, to: base))
    }
    private func overdueLabel(_ d: Date) -> String {
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day ?? 0
        if days <= 0 { return "vence hoje" }
        if days == 1 { return "venceu ontem" }
        return "venceu há \(days) dias"
    }
}

struct ExportView: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var allTime = true
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var to = Date()
    @State private var workspaceSel: UUID? = nil
    @State private var semicolon = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Exportar CSV").font(.headline).padding([.top, .horizontal], 16)
            Form {
                Section("Período") {
                    Toggle("Todo o histórico", isOn: $allTime)
                    if !allTime {
                        DatePicker("De", selection: $from, displayedComponents: .date)
                        DatePicker("Até", selection: $to, displayedComponents: .date)
                    }
                }
                Section {
                    Picker("Workspace", selection: $workspaceSel) {
                        Text("Todos").tag(UUID?.none)
                        ForEach(store.workspaces) { ws in Text(ws.name).tag(UUID?.some(ws.id)) }
                    }
                    Picker("Separador", selection: $semicolon) {
                        Text("Vírgula ( , )").tag(false)
                        Text("Ponto e vírgula ( ; )").tag(true)
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancelar") { dismiss() }
                Button("Escolher pasta e exportar…") { runExport() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 460, height: 380)
    }

    private func runExport() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Exportar"
        panel.message = "Escolha a pasta onde salvar os arquivos CSV"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let cal = Calendar.current
        let config = ExportConfig(
            from: allTime ? nil : cal.startOfDay(for: from),
            to: allTime ? nil : cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: to)),
            workspaceID: workspaceSel,
            delimiter: semicolon ? ";" : ","
        )
        do { try store.exportCSVs(config, to: dir); dismiss() }
        catch { self.error = "Falha ao exportar: \(error.localizedDescription)" }
    }
}

// Horizontal "where did my focus go" bar for a task: proportional segments + caption.
struct FocusBar: View {
    let breakdown: [(bundleID: String, appName: String, seconds: TimeInterval)]
    private let palette: [Color] = [.blue, .purple, .teal, .orange, .pink, .green]

    var body: some View {
        let total = breakdown.reduce(0) { $0 + $1.seconds }
        if total > 0 {
            let top = Array(breakdown.prefix(4))
            let othersSecs = max(0, total - top.reduce(0) { $0 + $1.seconds })
            VStack(alignment: .leading, spacing: 3) {
                GeometryReader { geo in
                    HStack(spacing: 1) {
                        ForEach(Array(top.enumerated()), id: \.offset) { i, item in
                            palette[i % palette.count]
                                .frame(width: max(2, geo.size.width * item.seconds / total))
                        }
                        if othersSecs > 0 { Color.gray.opacity(0.35) }
                    }
                }
                .frame(height: 5)
                .clipShape(Capsule())
                Text(caption(top: top, othersSecs: othersSecs, total: total))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private func caption(top: [(bundleID: String, appName: String, seconds: TimeInterval)],
                         othersSecs: TimeInterval, total: TimeInterval) -> String {
        func pct(_ s: TimeInterval) -> Int { Int((s / total * 100).rounded()) }
        var parts = top.map { "\($0.appName) \(pct($0.seconds))%" }
        if othersSecs > 0 { parts.append("outros \(pct(othersSecs))%") }
        return parts.joined(separator: " · ")
    }
}

// Non-blocking banner shown when a timer was auto-paused and the user returns.
struct PausePromptBanner: View {
    @ObservedObject var store: Store
    let prompt: PausePrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch prompt.kind {
            case .idle(let away):
                Text("Você ficou ausente por \(fmtDur(away)).").fontWeight(.medium)
                HStack(spacing: 8) {
                    Button("Descartar") { store.resolveIdle(.discard) }
                    Button("Contar como trabalho") { store.resolveIdle(.count) }
                    Button("Descartar e retomar") { store.resolveIdle(.discardResume) }
                        .buttonStyle(.borderedProminent)
                }
            case .awayReturn(let reason):
                let n = prompt.taskIDs.count
                Text("Retomar \(n) timer\(n == 1 ? "" : "s")?").fontWeight(.medium)
                Text(reasonLabel(reason)).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Agora não") { store.resumeAway(false) }
                    Button("Retomar") { store.resumeAway(true) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.gray.opacity(0.2)))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
        .padding(16)
        .frame(maxWidth: 480)
    }

    private func reasonLabel(_ r: StopReason) -> String {
        switch r {
        case .systemSleep: return "Pausado enquanto o Mac estava em repouso."
        case .screenLocked: return "Pausado enquanto a tela estava bloqueada."
        case .userSwitched: return "Pausado durante a troca de usuário."
        default: return "Pausado."
        }
    }
}

@main
struct DocketApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = Store()

    init() { UserDefaults.standard.register(defaults: DocketSettings.defaults) }

    var body: some Scene {
        WindowGroup {
            ContentView(store: store).onAppear { appDelegate.store = store }
        }
        .commands {
            CommandGroup(after: .importExport) {
                Button("Export…") { store.showExport = true }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
        }
        Settings { SettingsView(store: store) }
    }
}

// Lifecycle hooks a WindowGroup can't express: close timers on quit, route notifications.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: Store?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }
    func applicationWillTerminate(_ notification: Notification) { store?.closeOnQuit() }

    // Show reminders even when Docket is frontmost.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
    // Handle taps and the "Começar agora" / "Adiar 1 dia" actions.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["taskID"] as? String).flatMap(UUID.init)
        let action = response.actionIdentifier
        Task { @MainActor in
            switch action {
            case NotificationID.startAction:
                if let id { store?.start(id) }
            case NotificationID.snoozeAction:
                if let id {
                    let base = Calendar.current.startOfDay(for: Date())
                    store?.setDeadline(id, Calendar.current.date(byAdding: .day, value: 1, to: base))
                }
            case UNNotificationDefaultActionIdentifier:
                store?.jumpToOverdue = true
            default:
                break
            }
            completionHandler()
        }
    }
}
