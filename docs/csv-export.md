# CSV export — column reference

`File → Export…` (⌘⇧E) writes four files into a folder you pick. You choose a
period, a workspace (or all), and the delimiter (`,` or `;` — pt-BR Excel wants `;`).

## Conventions (all files)

- **Encoding:** UTF-8 with a BOM, so Excel (pt-BR) reads accents correctly.
- **CSV format:** RFC 4180 — fields containing the delimiter, a quote, or a line
  break are wrapped in double quotes; embedded quotes are doubled. Rows end with CRLF.
- **Dates:** ISO 8601 with timezone offset, e.g. `2026-07-09T14:32:05-03:00`.
- **Numbers:** `.` as decimal separator, no thousands separator, regardless of locale.
- **Durations:** integer seconds. Convert to minutes/hours downstream if you need to.
- **Scope:** the selected period and workspace filter the set of tracked intervals;
  every file is derived from that set. In `tasks.csv`, the *time* columns reflect the
  period while the *lifecycle* dates (created/due/completed) reflect the task's full
  history.
- **Synthetic intervals:** the one-time v1→v2 migration created "synthetic" intervals
  with invented timestamps. They count toward raw totals but are **excluded from all
  temporal analysis** (weekday/hour, and `daily.csv`).

---

## `intervals.csv`

One row per tracked interval — a single continuous stretch a timer was running.

| Column | Meaning |
|---|---|
| `interval_id` | Unique id of the interval. |
| `task_id` | Id of the task or subtask (the leaf) that was running. |
| `task_title` | Text of that task/subtask. Empty if the task was later deleted. |
| `parent_task_id` | Parent task's id if this is a subtask; empty for a top-level task. |
| `workspace_id` | Workspace id at the time (denormalized). Empty = Inbox. |
| `workspace_name` | Workspace name. `Inbox` when unassigned. |
| `start` | When the interval began. |
| `end` | When it closed. **Empty if still running** at export time. |
| `duration_sec` | `end − start` in seconds (uses "now" if still running). |
| `stop_reason` | Why it closed (see reasons below). Empty if still running. |
| `is_synthetic` | `true` for intervals created by the migration (invented timestamps). |
| `weekday` | Day of week of `start`, `1`=Monday … `7`=Sunday (local time). Empty for synthetic. |
| `hour_of_day` | Local hour of `start`, `0`–`23`. Empty for synthetic. |
| `is_completing_session` | `true` if this is the interval that ended by completing the task. |

**`stop_reason` values:** `manual` (you paused), `completed` (task marked done),
`idle` (idleness detected), `systemSleep`, `screenLocked`, `userSwitched` (fast user
switch), `appQuit`, `crashRecovered` (closed on the next launch after a crash/hard
quit, at the last heartbeat), `migrated` (synthetic, from v1 data). `taskSwitched`
exists but is unused (Docket keeps multiple timers).

---

## `tasks.csv`

One row per task **and** subtask relevant to the period.

| Column | Meaning |
|---|---|
| `task_id` | Unique id. |
| `title` | Task text. |
| `parent_task_id` | Parent id if this is a subtask; empty for top-level. |
| `workspace_name` | Workspace (`Inbox` if none). |
| `created_at` | When the task was created. |
| `due_at` | Deadline. Empty if none. |
| `completed_at` | When completed. Empty if still open. |
| `own_tracked_sec` | Seconds tracked **directly on this task** (raw total — includes synthetic time; excludes subtasks). |
| `rollup_tracked_sec` | Own time **plus** the sum of each subtask's own time. For a leaf, equals `own_tracked_sec`. Never double-counts. |
| `session_count` | Number of **real** (non-synthetic) intervals = number of work sessions. |
| `lead_time_sec` | `completed_at − created_at`, in seconds. Empty if not completed. |
| `flow_efficiency` | `touch_time / lead_time_sec`, 4 decimals. `touch_time` = sum of **non-synthetic** interval durations. Empty if `lead_time_sec` is missing or zero. Fraction of the calendar lead time actually spent working. |
| `fragmentation` | `session_count / (touch_time / 3600)` = sessions per hour worked, 4 decimals. Empty if there is no real tracked time. Higher = more interrupted. |
| `was_overdue` | `true` if `completed_at > due_at`. Empty if either is missing. |
| `days_early_or_late` | `(completed_at − due_at)` in days, signed, 2 decimals. **Negative = finished early.** Empty if either is missing. |
| `subtask_count` | Number of subtasks (`0` for a subtask row). |

---

## `daily.csv`

One row per **(day, workspace)** that had real activity. Synthetic/migrated time is
excluded, and a day with no activity produces no row.

| Column | Meaning |
|---|---|
| `date` | Calendar day, `YYYY-MM-DD` (local time). |
| `workspace_name` | Workspace (`Inbox` if none). |
| `tasks_completed` | Tasks completed on that day in that workspace. |
| `tracked_sec` | Total real seconds tracked that day/workspace. |
| `session_count` | Number of real intervals (sessions). |
| `avg_session_sec` | `tracked_sec / session_count`. |
| `longest_session_sec` | Longest single interval that day. |
| `distinct_tasks_touched` | Number of distinct tasks worked on. |

---

## `app_focus.csv`

One row per **(task, app)** — which app was frontmost while a task's timers ran.
Only the app name is recorded, never window titles, URLs, or content.
**This file is not written when focus collection is turned off in Settings.**

| Column | Meaning |
|---|---|
| `task_id` | Task the focus belongs to. |
| `task_title` | Task text. |
| `bundle_id` | App bundle identifier, e.g. `com.apple.dt.Xcode`. |
| `app_name` | App display name, e.g. `Xcode`. |
| `duration_sec` | Seconds this app was frontmost during the task's intervals. |
| `share_of_task` | `duration_sec / (task's total focus seconds)`, 4 decimals (0–1). |
