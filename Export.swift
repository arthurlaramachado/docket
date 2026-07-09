import Foundation

// Pure CSV generation. No I/O here — callers build the four strings, then write once.
// Period + workspace filter the interval set; every file derives from that.

struct ExportConfig {
    var from: Date?          // nil = unbounded start
    var to: Date?            // nil = unbounded end (exclusive upper bound)
    var workspaceID: UUID?   // nil = all workspaces
    var delimiter: Character // "," or ";"
}

// MARK: - Formatting

private let isoFmt: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]   // 2026-07-09T14:32:05-03:00
    f.timeZone = .current
    return f
}()
private let dayFmt: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    f.timeZone = .current
    return f
}()
private func isoDate(_ d: Date) -> String { isoFmt.string(from: d) }
private func secStr(_ x: TimeInterval) -> String { String(Int(x.rounded())) }
private func dec(_ x: Double, _ places: Int) -> String { String(format: "%.\(places)f", x) }

// MARK: - RFC 4180

private func field(_ s: String, _ delim: Character) -> String {
    if s.contains(delim) || s.contains("\"") || s.contains("\n") || s.contains("\r") {
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return s
}
private func row(_ fields: [String], _ delim: Character) -> String {
    fields.map { field($0, delim) }.joined(separator: String(delim))
}
// UTF-8 BOM so pt-BR Excel reads accents; CRLF line endings per RFC 4180.
private func document(header: [String], rows: [[String]], _ delim: Character) -> String {
    "\u{FEFF}" + ([row(header, delim)] + rows.map { row($0, delim) }).joined(separator: "\r\n") + "\r\n"
}

// MARK: - Shared shape

struct TaskInfo { let todo: Todo; let parentID: UUID?; let workspaceID: UUID? }

func flattenTasks(_ todos: [Todo]) -> [TaskInfo] {
    todos.flatMap { t in
        [TaskInfo(todo: t, parentID: nil, workspaceID: t.workspaceId)]
        + t.subtasks.map { TaskInfo(todo: $0, parentID: t.id, workspaceID: t.workspaceId) }
    }
}
private func inPeriod(_ d: Date, _ c: ExportConfig) -> Bool {
    (c.from.map { d >= $0 } ?? true) && (c.to.map { d < $0 } ?? true)
}
private func filteredIntervals(_ intervals: [TrackedInterval], _ c: ExportConfig) -> [TrackedInterval] {
    intervals
        .filter { inPeriod($0.start, c) && (c.workspaceID == nil || $0.workspaceID == c.workspaceID) }
        .sorted { $0.start < $1.start }
}
private func wsName(_ id: UUID?, _ workspaces: [Workspace]) -> String {
    guard let id else { return "Inbox" }
    return workspaces.first { $0.id == id }?.name ?? ""
}
private func dur(_ iv: TrackedInterval, _ now: Date) -> TimeInterval { max(0, (iv.end ?? now).timeIntervalSince(iv.start)) }

// MARK: - intervals.csv

func intervalsCSV(_ intervals: [TrackedInterval], _ todos: [Todo], _ workspaces: [Workspace], _ c: ExportConfig, _ now: Date) -> String {
    let cal = Calendar.current
    let info = Dictionary(flattenTasks(todos).map { ($0.todo.id, $0) }, uniquingKeysWith: { a, _ in a })
    let header = ["interval_id","task_id","task_title","parent_task_id","workspace_id","workspace_name",
                  "start","end","duration_sec","stop_reason","is_synthetic","weekday","hour_of_day","is_completing_session"]
    let rows = filteredIntervals(intervals, c).map { iv -> [String] in
        let t = info[iv.taskID]
        // Synthetic intervals have invented timestamps → excluded from temporal fields.
        let wd = iv.isSynthetic ? "" : String(((cal.component(.weekday, from: iv.start) + 5) % 7) + 1)  // 1=Mon..7=Sun
        let hr = iv.isSynthetic ? "" : String(cal.component(.hour, from: iv.start))
        return [
            iv.id.uuidString, iv.taskID.uuidString, t?.todo.text ?? "", t?.parentID?.uuidString ?? "",
            iv.workspaceID?.uuidString ?? "", wsName(iv.workspaceID, workspaces),
            isoDate(iv.start), iv.end.map(isoDate) ?? "", secStr(dur(iv, now)),
            iv.stopReason?.rawValue ?? "", iv.isSynthetic ? "true" : "false",
            wd, hr, iv.stopReason == .completed ? "true" : "false",
        ]
    }
    return document(header: header, rows: rows, c.delimiter)
}

// MARK: - tasks.csv

func tasksCSV(_ intervals: [TrackedInterval], _ todos: [Todo], _ workspaces: [Workspace], _ c: ExportConfig, _ now: Date) -> String {
    let flat = flattenTasks(todos)
    let byTask = Dictionary(grouping: filteredIntervals(intervals, c), by: \.taskID)
    func ownAll(_ id: UUID) -> TimeInterval { (byTask[id] ?? []).reduce(0) { $0 + dur($1, now) } }
    func nonSynth(_ id: UUID) -> [TrackedInterval] { (byTask[id] ?? []).filter { !$0.isSynthetic } }

    let header = ["task_id","title","parent_task_id","workspace_name","created_at","due_at","completed_at",
                  "own_tracked_sec","rollup_tracked_sec","session_count","lead_time_sec","flow_efficiency",
                  "fragmentation","was_overdue","days_early_or_late","subtask_count"]

    var rows: [[String]] = []
    for info in flat {
        let t = info.todo
        let hasOwn = !(byTask[t.id]?.isEmpty ?? true)
        let hasSub = info.parentID == nil && t.subtasks.contains { !(byTask[$0.id]?.isEmpty ?? true) }
        let relevant = hasOwn || hasSub
            || inPeriod(t.createdAt, c)
            || (t.completedAt.map { inPeriod($0, c) } ?? false)
            || (t.deadline.map { inPeriod($0, c) } ?? false)
        guard relevant else { continue }

        let touch = nonSynth(t.id).reduce(0) { $0 + dur($1, now) }   // non-synthetic only
        let sessions = nonSynth(t.id).count
        let rollup = ownAll(t.id) + (info.parentID == nil ? t.subtasks.reduce(0) { $0 + ownAll($1.id) } : 0)
        let lead = (t.completedAt).map { $0.timeIntervalSince(t.createdAt) }

        let flow = (lead != nil && lead! > 0) ? dec(touch / lead!, 4) : ""
        let frag = touch > 0 ? dec(Double(sessions) / (touch / 3600), 4) : ""
        let wasOverdue: String = {
            guard let d = t.deadline, let done = t.completedAt else { return "" }
            return done > d ? "true" : "false"
        }()
        let daysLate: String = {
            guard let d = t.deadline, let done = t.completedAt else { return "" }
            return dec(done.timeIntervalSince(d) / 86400, 2)
        }()
        rows.append([
            t.id.uuidString, t.text, info.parentID?.uuidString ?? "", wsName(info.workspaceID, workspaces),
            isoDate(t.createdAt), t.deadline.map(isoDate) ?? "", t.completedAt.map(isoDate) ?? "",
            secStr(ownAll(t.id)), secStr(rollup), String(sessions),
            lead.map(secStr) ?? "", flow, frag, wasOverdue, daysLate, String(t.subtasks.count),
        ])
    }
    return document(header: header, rows: rows, c.delimiter)
}

// MARK: - daily.csv (temporal → excludes synthetic intervals)

func dailyCSV(_ intervals: [TrackedInterval], _ todos: [Todo], _ workspaces: [Workspace], _ c: ExportConfig, _ now: Date) -> String {
    let flat = flattenTasks(todos)
    let real = filteredIntervals(intervals, c).filter { !$0.isSynthetic }

    // Completions per (day, workspace).
    var completed: [String: Int] = [:]
    for info in flat {
        guard let done = info.todo.completedAt, inPeriod(done, c),
              c.workspaceID == nil || info.workspaceID == c.workspaceID else { continue }
        completed["\(dayFmt.string(from: done))\u{1}\(info.workspaceID?.uuidString ?? "")", default: 0] += 1
    }

    let groups = Dictionary(grouping: real) { "\(dayFmt.string(from: $0.start))\u{1}\($0.workspaceID?.uuidString ?? "")" }
    let header = ["date","workspace_name","tasks_completed","tracked_sec","session_count",
                  "avg_session_sec","longest_session_sec","distinct_tasks_touched"]
    let rows = groups.keys.sorted().map { key -> [String] in
        let ivs = groups[key]!
        let parts = key.split(separator: "\u{1}", maxSplits: 1, omittingEmptySubsequences: false)
        let date = String(parts[0])
        let wsID = parts.count > 1 && !parts[1].isEmpty ? UUID(uuidString: String(parts[1])) : nil
        let total = ivs.reduce(0.0) { $0 + dur($1, now) }
        let longest = ivs.map { dur($0, now) }.max() ?? 0
        let distinct = Set(ivs.map(\.taskID)).count
        return [
            date, wsName(wsID, workspaces), String(completed[key] ?? 0),
            secStr(total), String(ivs.count), secStr(total / Double(ivs.count)),
            secStr(longest), String(distinct),
        ]
    }
    return document(header: header, rows: rows, c.delimiter)
}

// MARK: - app_focus.csv

func appFocusCSV(_ intervals: [TrackedInterval], _ focus: [AppFocusSample], _ todos: [Todo], _ c: ExportConfig, _ now: Date) -> String {
    let flat = flattenTasks(todos)
    let byTask = Dictionary(grouping: filteredIntervals(intervals, c), by: \.taskID)
    let header = ["task_id","task_title","bundle_id","app_name","duration_sec","share_of_task"]
    var rows: [[String]] = []
    for info in flat {
        let ids = Set((byTask[info.todo.id] ?? []).map(\.id))
        guard !ids.isEmpty else { continue }
        let breakdown = appFocusBreakdown(intervalIDs: ids, in: focus, now: now)
        let total = breakdown.reduce(0) { $0 + $1.seconds }
        guard total > 0 else { continue }
        for app in breakdown {
            rows.append([info.todo.id.uuidString, info.todo.text, app.bundleID, app.appName,
                         secStr(app.seconds), dec(app.seconds / total, 4)])
        }
    }
    return document(header: header, rows: rows, c.delimiter)
}
