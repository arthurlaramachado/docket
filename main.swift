import SwiftUI

// MARK: - Model

struct Todo: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var createdAt: Date = Date()
    var deadline: Date? = nil
    var activeSeconds: TimeInterval = 0   // accumulated own execution time
    var startedAt: Date? = nil            // non-nil = running
    var completedAt: Date? = nil
    var subtasks: [Todo] = []             // one level

    init(text: String, deadline: Date? = nil) {
        self.text = text
        self.deadline = deadline
    }

    // Tolerant decoding: older JSON (without `subtasks`) still loads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try c.decode(String.self, forKey: .text)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        deadline = try c.decodeIfPresent(Date.self, forKey: .deadline)
        activeSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .activeSeconds) ?? 0
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        subtasks = try c.decodeIfPresent([Todo].self, forKey: .subtasks) ?? []
    }
}

enum Status { case todo, running, paused, done }

extension Todo {
    var status: Status {
        if completedAt != nil { return .done }
        if startedAt != nil { return .running }
        if activeSeconds > 0 { return .paused }
        return .todo
    }
    func elapsed(asOf now: Date = Date()) -> TimeInterval {
        activeSeconds + (startedAt.map { now.timeIntervalSince($0) } ?? 0)
    }
    // Own time + sum of subtasks.
    var totalSeconds: TimeInterval {
        activeSeconds + subtasks.reduce(0) { $0 + $1.activeSeconds }
    }
    // Live version (counts a running timer).
    func totalElapsed(asOf now: Date) -> TimeInterval {
        elapsed(asOf: now) + subtasks.reduce(0) { $0 + $1.elapsed(asOf: now) }
    }
    var isParent: Bool { !subtasks.isEmpty }
    var hasRunningSub: Bool { subtasks.contains { $0.startedAt != nil } }
}

func fmtDur(_ seconds: TimeInterval) -> String {
    let t = Int(seconds), h = t / 3600, m = (t % 3600) / 60
    if h > 0 { return "\(h)h \(m)m" }
    if m > 0 { return "\(m)m \(t % 60)s" }
    return "\(t)s"
}

func fmtClock(_ seconds: TimeInterval) -> String {
    let t = Int(seconds)
    return String(format: "%02d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
}

private let enUS = Locale(identifier: "en_US")
func dm(_ d: Date) -> String { d.formatted(.dateTime.day().month().locale(enUS)) }

// Builds a modified copy (never mutates the original).
func copy(_ t: Todo, _ change: (inout Todo) -> Void) -> Todo { var n = t; change(&n); return n }

// Applies the change to the todo with matching `id`, at any level.
func modify(_ id: UUID, in list: [Todo], _ change: (Todo) -> Todo) -> [Todo] {
    list.map { t in
        if t.id == id { return change(t) }
        return copy(t) { $0.subtasks = modify(id, in: t.subtasks, change) }
    }
}

// Removes the todo with matching `id`, at any level.
func remove(_ id: UUID, from list: [Todo]) -> [Todo] {
    list.filter { $0.id != id }.map { copy($0) { $0.subtasks = remove(id, from: $0.subtasks) } }
}

// Pauses every running timer (tasks and subtasks) — only one runs at a time.
func foldRunning(_ t: Todo, _ now: Date) -> Todo {
    copy(t) {
        if let s = t.startedAt { $0.activeSeconds += now.timeIntervalSince(s); $0.startedAt = nil }
        $0.subtasks = t.subtasks.map { foldRunning($0, now) }
    }
}

// MARK: - Store (JSON persistence, immutable mutations)

@MainActor final class Store: ObservableObject {
    @Published private(set) var todos: [Todo] = []
    private let url: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Docket", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("tasks.json")
        // One-time migration from the "Tarefas" prototype folder.
        let legacy = base.appendingPathComponent("Tarefas/tasks.json")
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacy.path) {
            try? fm.copyItem(at: legacy, to: url)
        }
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([Todo].self, from: data) {
            todos = decoded
        }
    }

    private func apply(_ transform: ([Todo]) -> [Todo]) {
        todos = transform(todos)
        if let data = try? JSONEncoder().encode(todos) { try? data.write(to: url) }
    }

    func add(text: String, deadline: Date?) {
        apply { [Todo(text: text, deadline: deadline)] + $0 }
    }

    func addSub(parentId: UUID, text: String) {
        let now = Date()
        apply { modify(parentId, in: $0) { t in
            copy(t) {
                // Becomes a "parent": its time is now the subtasks', so pause its own timer.
                if let s = t.startedAt { $0.activeSeconds += now.timeIntervalSince(s); $0.startedAt = nil }
                $0.subtasks = t.subtasks + [Todo(text: text)]
            }
        } }
    }

    // Starts one (task or subtask) and pauses everything else.
    func start(_ id: UUID) {
        let now = Date()
        apply { list in
            let paused = list.map { foldRunning($0, now) }
            return modify(id, in: paused) { copy($0) { $0.startedAt = now } }
        }
    }

    func pause(_ id: UUID) {
        let now = Date()
        apply { modify(id, in: $0) { t in
            guard let s = t.startedAt else { return t }
            return copy(t) { $0.activeSeconds += now.timeIntervalSince(s); $0.startedAt = nil }
        } }
    }

    func complete(_ id: UUID) {
        let now = Date()
        apply { modify(id, in: $0) { t in
            copy(foldRunning(t, now)) {   // pause self + subtasks (preserving in-progress time)
                $0.completedAt = now
                $0.subtasks = $0.subtasks.map { copy($0) { if $0.completedAt == nil { $0.completedAt = now } } }
            }
        } }
    }

    func reopen(_ id: UUID) { apply { modify(id, in: $0) { copy($0) { $0.completedAt = nil } } } }
    func setText(_ id: UUID, _ text: String) { apply { modify(id, in: $0) { copy($0) { $0.text = text } } } }
    func delete(_ id: UUID) { apply { remove(id, from: $0) } }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var store = Store()
    @State private var tab = 0

    var body: some View {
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
                if tab == 0 { ActiveView(store: store) } else { DoneView(store: store) }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 520, minHeight: 580)
    }
}

struct ActiveView: View {
    @ObservedObject var store: Store
    @State private var text = ""
    @State private var hasDeadline = false
    @State private var deadline = Date()
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private func working(_ t: Todo) -> Bool {
        t.startedAt != nil || t.subtasks.contains { $0.startedAt != nil }
    }
    // Running (own or a subtask's) first; then newest first.
    private var active: [Todo] {
        store.todos.filter { $0.completedAt == nil }.sorted { a, b in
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
                        ForEach(active) { TaskCard(store: store, task: $0, now: now) }
                    }
                    .padding(12)
                }
            }
        }
        .onReceive(timer) { now = $0 }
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
        store.add(text: t, deadline: hasDeadline ? deadline : nil)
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

struct TaskCard: View {
    @ObservedObject var store: Store
    let task: Todo
    let now: Date
    @State private var editing = false
    @State private var draft = ""
    @State private var expanded = false
    @State private var newSub = ""

    private var dotColor: Color {
        if task.isParent {
            if task.hasRunningSub { return .accentColor }
            return task.totalSeconds > 0 ? .orange : .secondary
        }
        switch task.status {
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
                    HStack(spacing: 12) {
                        Label(dm(task.createdAt), systemImage: "calendar")
                        if task.isParent {
                            let agg = task.totalElapsed(asOf: now)
                            Label(task.hasRunningSub ? fmtClock(agg) : fmtDur(agg), systemImage: "clock")
                                .foregroundStyle(task.hasRunningSub ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                .fontWeight(task.hasRunningSub ? .semibold : .regular)
                                .monospacedDigit()
                        } else if task.status == .running {
                            Label(fmtClock(task.elapsed(asOf: now)), systemImage: "clock")
                                .foregroundStyle(.tint).fontWeight(.semibold).monospacedDigit()
                        } else if task.activeSeconds > 0 {
                            Label(fmtDur(task.activeSeconds), systemImage: "clock").monospacedDigit()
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
                Spacer()
                if !task.subtasks.isEmpty {
                    Text("\(doneSubs)/\(task.subtasks.count)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.gray.opacity(0.15)))
                }
                if !task.isParent {
                    if task.status == .running {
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
                    ForEach(task.subtasks) { SubtaskRow(store: store, task: $0, now: now) }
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
                .strokeBorder(task.status == .running ? Color.accentColor.opacity(0.6) : Color.gray.opacity(0.15),
                              lineWidth: task.status == .running ? 1.5 : 1)
        )
        .contextMenu {
            Button("Add subtask") { withAnimation { expanded = true } }
            Button("Edit") { draft = task.text; editing = true }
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
    let now: Date
    @State private var editing = false
    @State private var draft = ""

    private var dotColor: Color {
        switch task.status {
        case .running: return .accentColor
        case .paused: return .orange
        case .done: return .green
        case .todo: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            Text(task.text)
                .strikethrough(task.status == .done)
                .foregroundStyle(task.status == .done ? .secondary : .primary)
                .onTapGesture(count: 2) { draft = task.text; editing = true }
            if task.status == .running {
                Text(fmtClock(task.elapsed(asOf: now)))
                    .font(.caption).monospacedDigit().fontWeight(.semibold).foregroundStyle(.tint)
            } else if task.activeSeconds > 0 {
                Text(fmtDur(task.activeSeconds)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if task.status == .done {
                IconButton(icon: "arrow.uturn.left", help: "Reopen") { store.reopen(task.id) }
            } else {
                if task.status == .running {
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
    }
}

struct DoneView: View {
    @ObservedObject var store: Store

    private var groups: [(day: Date, items: [Todo])] {
        let done = store.todos.compactMap { t -> (Date, Todo)? in
            guard let c = t.completedAt else { return nil }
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
                                Label(fmtDur(g.items.reduce(0) { $0 + $1.totalSeconds }), systemImage: "clock")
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
                Label(fmtDur(task.totalSeconds), systemImage: "clock")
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
                            if sub.activeSeconds > 0 {
                                Text(fmtDur(sub.activeSeconds)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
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
