import Foundation

// MARK: - Model

struct Todo: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var createdAt: Date = Date()
    var deadline: Date? = nil
    // ponytail: activeSeconds/startedAt are v1 fields kept ONLY so old JSON can be
    // read during migration. They are no longer written to disk (see encode below)
    // nor read by the UI — tracked time is derived from the interval log now.
    var activeSeconds: TimeInterval = 0   // v1 accumulated own time (migration input only)
    var startedAt: Date? = nil            // v1 running marker (migration input only)
    var completedAt: Date? = nil
    var notes: String = ""                // free-form notes
    var subtasks: [Todo] = []             // one level
    var workspaceId: UUID? = nil          // nil = Inbox. Only meaningful on top-level tasks; subtasks inherit the parent's.

    init(text: String, deadline: Date? = nil, workspaceId: UUID? = nil) {
        self.text = text
        self.deadline = deadline
        self.workspaceId = workspaceId
    }

    // Declared explicitly: providing custom encode + decode suppresses synthesis.
    enum CodingKeys: String, CodingKey {
        case id, text, createdAt, deadline, activeSeconds, startedAt, completedAt, notes, subtasks, workspaceId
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
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        subtasks = try c.decodeIfPresent([Todo].self, forKey: .subtasks) ?? []
        workspaceId = try c.decodeIfPresent(UUID.self, forKey: .workspaceId)
    }

    // Encoding drops activeSeconds/startedAt: tracked time now lives in intervals.json.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(deadline, forKey: .deadline)
        try c.encodeIfPresent(completedAt, forKey: .completedAt)
        try c.encode(notes, forKey: .notes)
        try c.encode(subtasks, forKey: .subtasks)
        try c.encodeIfPresent(workspaceId, forKey: .workspaceId)
    }
}

enum Status { case todo, running, paused, done }

extension Todo {
    // v1 elapsed, used only to size synthetic intervals during migration.
    func elapsed(asOf now: Date = Date()) -> TimeInterval {
        activeSeconds + (startedAt.map { now.timeIntervalSince($0) } ?? 0)
    }
    var isParent: Bool { !subtasks.isEmpty }
}

// MARK: - Interval log (event log — source of truth for tracked time)

enum StopReason: String, Codable {
    case manual          // user clicked pause
    case taskSwitched    // another timer started (single-timer focus) — unused: Docket keeps multi-timer
    case completed       // task marked done
    case idle            // idleness detected
    case systemSleep
    case screenLocked
    case userSwitched    // fast user switching (session resigned active)
    case appQuit
    case crashRecovered  // closed on the next boot, from the heartbeat
    case migrated
}

struct TrackedInterval: Codable, Identifiable, Equatable {
    let id: UUID
    let taskID: UUID          // task or subtask — the id of the leaf that was running
    let workspaceID: UUID?    // denormalized on purpose, to filter without a join. nil = Inbox
    let start: Date
    var end: Date?            // nil == running now
    var stopReason: StopReason?
    var isSynthetic: Bool     // true for intervals created by the migration
}

// MARK: - App focus

// Which app was frontmost during a slice of a tracked interval. Only the app's
// name/bundle is ever recorded — never window titles, URLs, or content.
struct AppFocusSample: Codable, Identifiable, Equatable {
    var id = UUID()
    let intervalID: UUID
    let bundleID: String
    let appName: String
    let start: Date
    var end: Date?
}

// MARK: - Persistence envelopes

// tasks.json is an object as of v2: { "schemaVersion": 2, "tasks": [...] }. v1 was a bare array.
struct TasksFile: Codable {
    var schemaVersion: Int
    var tasks: [Todo]
}

struct Runtime: Codable {
    var lastHeartbeat: Date
    var pendingGap: IdleGap? = nil   // set when idle truncated a timer; survives quit so it can be resolved on launch
}

// An idle period that truncated one or more running timers, awaiting the user's decision.
struct IdleGap: Codable, Equatable {
    var start: Date
    var taskIDs: [UUID]   // leaves that were running when idle hit (to optionally resume)
}

// Timers paused by sleep / lock / user-switch, held in memory until the matching resume event.
struct Suspension {
    let reason: StopReason
    let taskIDs: [UUID]
}

// Drives the non-blocking "welcome back" banner.
struct PausePrompt: Identifiable {
    enum Kind: Equatable {
        case idle(away: TimeInterval)      // returned from idleness → discard / count / discard+resume
        case awayReturn(reason: StopReason) // woke / unlocked → resume or not
    }
    let id = UUID()
    let kind: Kind
    let taskIDs: [UUID]
    let at: Date
}

enum IdleResolution { case discard, count, discardResume }

// MARK: - Workspace

struct Workspace: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
}

// A sidebar filter: everything, just the unassigned, or one workspace.
enum Filter: Hashable {
    case all, inbox
    case workspace(UUID)

    var workspaceId: UUID? { if case .workspace(let id) = self { return id } else { return nil } }
    func matches(_ t: Todo) -> Bool {
        switch self {
        case .all: return true
        case .inbox: return t.workspaceId == nil
        case .workspace(let id): return t.workspaceId == id
        }
    }
}

// MARK: - Immutable tree helpers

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

// MARK: - Formatting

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

let enUS = Locale(identifier: "en_US")
func dm(_ d: Date) -> String { d.formatted(.dateTime.day().month().locale(enUS)) }
