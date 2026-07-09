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

        print("✅ all interval checks passed")
    }
}
