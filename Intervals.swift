import Foundation

// Pure functions over the interval log. No FileManager, no Date(), no SwiftUI.
// "now" is always injected so these are deterministic and testable.

// Is a leaf currently running (has an open interval)?
func hasOpenInterval(_ intervals: [TrackedInterval], _ taskID: UUID) -> Bool {
    intervals.contains { $0.taskID == taskID && $0.end == nil }
}

// Raw total for one leaf: sum of all its intervals (synthetic included).
// A running interval counts up to `now`.
func ownTrackedSeconds(_ taskID: UUID, in intervals: [TrackedInterval], now: Date) -> TimeInterval {
    intervals.reduce(0) { acc, iv in
        guard iv.taskID == taskID else { return acc }
        let end = iv.end ?? now
        return acc + max(0, end.timeIntervalSince(iv.start))
    }
}

// Displayed total for a node. Leaf: its own time. Parent: its own residual
// (v1 tasks could accrue time before their first subtask) plus each subtask's own
// time. own and subtask intervals are disjoint sets, so this never double-counts —
// and it reproduces v1's `activeSeconds + Σ subtasks.activeSeconds` exactly.
func rollupTrackedSeconds(nodeID: UUID, subtaskIDs: [UUID], in intervals: [TrackedInterval], now: Date) -> TimeInterval {
    ownTrackedSeconds(nodeID, in: intervals, now: now)
        + subtaskIDs.reduce(0) { $0 + ownTrackedSeconds($1, in: intervals, now: now) }
}

// One synthetic interval per node (task or subtask) that carried v1 time.
// end = completedAt if present, else now; start = end - elapsed.
func migrationIntervals(from todos: [Todo], now: Date) -> [TrackedInterval] {
    func walk(_ t: Todo, workspaceID: UUID?) -> [TrackedInterval] {
        var out: [TrackedInterval] = []
        let elapsed = t.elapsed(asOf: now)
        if elapsed > 0 {
            let end = t.completedAt ?? now
            out.append(TrackedInterval(
                id: UUID(),
                taskID: t.id,
                workspaceID: workspaceID,
                start: end.addingTimeInterval(-elapsed),
                end: end,
                stopReason: .migrated,
                isSynthetic: true
            ))
        }
        // Subtasks inherit the parent's workspace (they have no own workspaceId).
        out.append(contentsOf: t.subtasks.flatMap { walk($0, workspaceID: workspaceID) })
        return out
    }
    return todos.flatMap { walk($0, workspaceID: $0.workspaceId) }
}

// Close the open intervals whose taskID is in `ids`, at `at` with `reason`.
// `at` is clamped to the interval's start so a duration can never go negative —
// this is how idle truncation lands the end at (now − idle), not at detection.
func closeOpenIntervals(_ intervals: [TrackedInterval], taskIDs ids: Set<UUID>, at: Date, reason: StopReason) -> [TrackedInterval] {
    intervals.map { iv in
        guard iv.end == nil, ids.contains(iv.taskID) else { return iv }
        var n = iv; n.end = max(iv.start, at); n.stopReason = reason; return n
    }
}

// Incomplete tasks whose deadline fell before today, most overdue first.
func overdueTasks(_ todos: [Todo], now: Date) -> [Todo] {
    let today = Calendar.current.startOfDay(for: now)
    return todos
        .filter { $0.completedAt == nil && ($0.deadline.map { $0 < today } ?? false) }
        .sorted { ($0.deadline ?? .distantFuture) < ($1.deadline ?? .distantFuture) }
}

// Incomplete tasks whose deadline falls on today.
func dueTodayTasks(_ todos: [Todo], now: Date) -> [Todo] {
    let cal = Calendar.current
    let start = cal.startOfDay(for: now)
    let end = cal.date(byAdding: .day, value: 1, to: start) ?? start
    return todos.filter { $0.completedAt == nil && ($0.deadline.map { $0 >= start && $0 < end } ?? false) }
}

// Per-app focus totals over the given intervals, largest first. Grouped by
// bundleID; carries a display name. Zero-length samples are ignored.
func appFocusBreakdown(intervalIDs: Set<UUID>, in focus: [AppFocusSample], now: Date) -> [(bundleID: String, appName: String, seconds: TimeInterval)] {
    var totals: [String: (name: String, secs: TimeInterval)] = [:]
    for s in focus where intervalIDs.contains(s.intervalID) {
        let dur = max(0, (s.end ?? now).timeIntervalSince(s.start))
        guard dur > 0 else { continue }
        totals[s.bundleID] = (s.appName, (totals[s.bundleID]?.secs ?? 0) + dur)
    }
    return totals.map { (bundleID: $0.key, appName: $0.value.name, seconds: $0.value.secs) }
        .sorted { $0.seconds > $1.seconds }
}

// Close focus samples a crash left open, at the last heartbeat (mirrors intervals).
func recoverOpenFocus(_ focus: [AppFocusSample], lastHeartbeat: Date?, now: Date) -> [AppFocusSample] {
    focus.map { s in
        guard s.end == nil else { return s }
        var n = s; n.end = max(s.start, lastHeartbeat ?? s.start); return n
    }
}

// Close intervals left open by a previous run (a crash / hard quit). Synthetic
// intervals are never open, so they pass through untouched. end = lastHeartbeat,
// clamped to not precede start; if there's no heartbeat, collapse to zero length
// rather than invent duration.
func recoverOpenIntervals(_ intervals: [TrackedInterval], lastHeartbeat: Date?, now: Date) -> [TrackedInterval] {
    intervals.map { iv in
        guard iv.end == nil, !iv.isSynthetic else { return iv }
        let end = max(iv.start, lastHeartbeat ?? iv.start)
        var n = iv
        n.end = end
        n.stopReason = .crashRecovered
        return n
    }
}
