import Foundation

// Self-check for the pure interval layer. NOT part of the app bundle.
// Run:  swiftc -parse-as-library Model.swift Intervals.swift test_intervals.swift -o /tmp/dockettest && /tmp/dockettest
@main struct IntervalTests {
    static func t(_ s: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: s) }

    static func main() {
        let now = t(10_000)
        let A = UUID(), P = UUID(), S1 = UUID(), S2 = UUID()

        func iv(_ taskID: UUID, _ start: TimeInterval, _ end: TimeInterval?, synthetic: Bool = false) -> TrackedInterval {
            TrackedInterval(id: UUID(), taskID: taskID, workspaceID: nil,
                            start: t(start), end: end.map(t), stopReason: nil, isSynthetic: synthetic)
        }

        // ownTrackedSeconds: closed 100 + open 50 (to now) = 150
        let own = ownTrackedSeconds(A, in: [iv(A, 1_000, 1_100), iv(A, 9_950, nil)], now: now)
        assert(abs(own - 150) < 0.001, "ownTracked should be 150, got \(own)")

        // rollup for a parent = own residual + Σ subs, no double count
        let tree = [iv(P, 1_000, 1_100), iv(S1, 0, 200), iv(S2, 0, 0)]
        let roll = rollupTrackedSeconds(nodeID: P, subtaskIDs: [S1, S2], in: tree, now: now)
        assert(abs(roll - 300) < 0.001, "rollup should be 100+200+0=300, got \(roll)")
        // leaf: rollup == own
        let leaf = rollupTrackedSeconds(nodeID: S1, subtaskIDs: [], in: tree, now: now)
        assert(abs(leaf - 200) < 0.001, "leaf rollup should equal own (200), got \(leaf)")

        // migration: one synthetic interval per node with v1 time
        var task = Todo(text: "parent", workspaceId: nil)
        let W = UUID(); task.workspaceId = W
        task.activeSeconds = 300
        task.completedAt = t(5_000)
        var sub = Todo(text: "sub"); sub.activeSeconds = 120   // not completed
        task.subtasks = [sub]
        var empty = Todo(text: "no time")                       // 0 tracked → excluded
        empty.activeSeconds = 0

        let mig = migrationIntervals(from: [task, empty], now: now)
        assert(mig.count == 2, "expected 2 synthetic intervals, got \(mig.count)")
        let taskIv = mig.first { $0.taskID == task.id }!
        assert(taskIv.isSynthetic && taskIv.stopReason == .migrated, "synthetic + .migrated")
        assert(taskIv.end == t(5_000), "completed task ends at completedAt")
        assert(abs(taskIv.end!.timeIntervalSince(taskIv.start) - 300) < 0.001, "duration preserves activeSeconds")
        assert(taskIv.workspaceID == W, "task keeps its workspace")
        let subIv = mig.first { $0.taskID == sub.id }!
        assert(subIv.end == now, "unfinished subtask ends at now")
        assert(subIv.workspaceID == W, "subtask inherits parent workspace")

        // crash recovery: open non-synthetic closes at heartbeat; synthetic untouched
        let openReal = iv(A, 1_000, nil)
        let openSynthetic = iv(A, 1_000, nil, synthetic: true)
        let rec = recoverOpenIntervals([openReal, openSynthetic], lastHeartbeat: t(3_000), now: now)
        assert(rec[0].end == t(3_000) && rec[0].stopReason == .crashRecovered, "recover to heartbeat")
        assert(rec[1].end == nil, "synthetic left untouched")
        // no heartbeat → collapse to zero length rather than invent time
        let recNoHB = recoverOpenIntervals([openReal], lastHeartbeat: nil, now: now)
        assert(recNoHB[0].end == recNoHB[0].start, "no heartbeat → zero-length")

        // auto-pause: idle truncates at (now - idle), excluding the idle stretch.
        // Timer ran from t(0); at now=t(10000) idle=600s → close at t(9400).
        let running = iv(A, 0, nil)
        let idle = 600.0
        let paused = closeOpenIntervals([running], taskIDs: [A], at: now.addingTimeInterval(-idle), reason: .idle)
        assert(paused[0].end == t(9_400) && paused[0].stopReason == .idle, "idle closes at now-idle")
        let tracked = ownTrackedSeconds(A, in: paused, now: now)
        assert(abs(tracked - 9_400) < 0.001, "idle time (600s) is excluded, got \(tracked)")
        // clamp: closing before start can't produce negative duration.
        let clamped = closeOpenIntervals([iv(A, 9_000, nil)], taskIDs: [A], at: t(1_000), reason: .idle)
        assert(clamped[0].end == t(9_000), "end clamped to start")

        // app-focus breakdown: group by bundle across a task's intervals, largest first.
        let X1 = UUID(), X2 = UUID()
        func fs(_ iv: UUID, _ bundle: String, _ name: String, _ start: TimeInterval, _ end: TimeInterval?) -> AppFocusSample {
            AppFocusSample(intervalID: iv, bundleID: bundle, appName: name, start: t(start), end: end.map(t))
        }
        let samples = [
            fs(X1, "com.xcode", "Xcode", 0, 100),
            fs(X1, "com.slack", "Slack", 100, 150),
            fs(X2, "com.xcode", "Xcode", 200, 230),
            fs(X2, "com.chrome", "Chrome", 9_950, nil),   // open → counts to now (t10000) = 50
        ]
        let bd = appFocusBreakdown(intervalIDs: [X1, X2], in: samples, now: now)
        assert(bd.count == 3, "3 distinct apps")
        assert(bd[0].appName == "Xcode" && abs(bd[0].seconds - 130) < 0.001, "Xcode 100+30=130, largest first")
        assert(bd.first { $0.bundleID == "com.chrome" }!.seconds == 50, "open sample counts to now")
        let onlyX1 = appFocusBreakdown(intervalIDs: [X1], in: samples, now: now)
        assert(onlyX1.count == 2 && abs(onlyX1[0].seconds - 100) < 0.001, "scoped to X1's intervals")

        let recF = recoverOpenFocus([fs(X2, "com.chrome", "Chrome", 1_000, nil)], lastHeartbeat: t(3_000), now: now)
        assert(recF[0].end == t(3_000), "open focus recovered to heartbeat")

        // overdue: incomplete tasks past due, most overdue first; excludes future/none/completed.
        let base = t(10_000_000)
        func todo(_ text: String, _ deadlineOffset: TimeInterval?, done: Bool = false) -> Todo {
            var x = Todo(text: text)
            if let o = deadlineOffset { x.deadline = base.addingTimeInterval(o) }
            if done { x.completedAt = base }
            return x
        }
        let od = overdueTasks([
            todo("future", 2 * 86400),
            todo("no-due", nil),
            todo("late-3d", -3 * 86400),
            todo("late-1d", -1 * 86400),
            todo("done-old", -5 * 86400, done: true),
        ], now: base)
        assert(od.count == 2, "only incomplete past-due tasks, got \(od.count)")
        assert(od[0].text == "late-3d" && od[1].text == "late-1d", "most overdue first")

        // due today: deadline lands on today's calendar day, incomplete.
        let noon = Calendar.current.startOfDay(for: base).addingTimeInterval(12 * 3600)
        let dueT = dueTodayTasks([
            todo("today-am", Calendar.current.startOfDay(for: base).timeIntervalSince(base) + 3600),  // 01:00 today
            todo("yesterday", -1 * 86400),
            todo("tomorrow", 86400),
            todo("today-done", Calendar.current.startOfDay(for: base).timeIntervalSince(base) + 7200, done: true),
        ], now: noon)
        assert(dueT.count == 1 && dueT[0].text == "today-am", "only incomplete tasks due today, got \(dueT.map(\.text))")

        print("✅ all interval checks passed")
    }
}
