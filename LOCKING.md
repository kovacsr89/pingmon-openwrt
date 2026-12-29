# Pingmon OpenWrt Locking & Coordination

This document describes the `mkdir`-based locking protocol shared by `measure.sh`, `resolve.sh`, and `pppoe-restart.sh`. All lock directories live under `/tmp` (tmpfs), so orphaned locks are cleared automatically on router reboot.

**Do not alter lock acquisition order or stale-lock removal authority without verifying the deadlock invariants below.**

---

## 1. Lock Inventory

| Lock directory | Default path | Override variable(s) | Owner | Who may remove it |
| :--- | :--- | :--- | :--- | :--- |
| Measurement lock | `/tmp/pingmon.lock.d` | `LOCK_DIR` (`measure.sh`), `PINGMON_PID_FILE` (`pppoe-restart.sh`), `PINGMON_PID_FILE_IPV4` / `_IPV6` (`resolve.sh`) | `measure.sh` | `measure.sh` only (`rm -f pid` + `rmdir`) |
| Resolver lock | `/tmp/pingmon_resolve.lock.d` | `LOCK_DIR` (`resolve.sh`), `RESOLVE_PID_FILE` (`pppoe-restart.sh`) | `resolve.sh` | Owning `resolve.sh`, or a competing `resolve.sh` holding `.recover` after verifying the PID is dead |
| Resolver recovery lock | `/tmp/pingmon_resolve.lock.d.recover` | `${LOCK_DIR}.recover` (`resolve.sh`) | `resolve.sh` | `resolve.sh` only (`rmdir` after stale-lock check) |
| PPPoE restart lock | `/tmp/pppoe_restart.lock.d` | `RESTART_LOCK_DIR` (`pppoe-restart.sh`), `PPPOE_RESTART_LOCK_DIR` (`measure.sh`, `resolve.sh`) | `pppoe-restart.sh` | `pppoe-restart.sh` only (`rm -f pid` + `rmdir`) |

Each active lock stores the owning shell's `$$` in `<lock_dir>/pid` (except `.recover`, which is transient and holds no PID file).

---

## 2. Acquisition Order & Deadlock Prevention

The core invariant is **acquire your own lock and write `pid` first, then inspect `pppoe_restart.lock.d` or wait on peer PIDs**:

- **`measure.sh`**
  1. `mkdir "$LOCK_DIR"` (if busy, exit `0` silently; overlapping cron ticks are normal).
  2. Write `$$` to `"$LOCK_DIR/pid"`.
  3. Call `is_restart_lock_active()`. If active, exit `0` (the `EXIT` trap releases `$LOCK_DIR`).
  4. If either resolved map is missing or empty, invoke `resolve.sh` synchronously in the main process for only the missing family/families.
  5. Snapshot each map (`cp`) and run `fping` / upload in parallel background subshells.

- **`resolve.sh`**
  1. `acquire_lock()`: create `"$LOCK_DIR"` and write `$$` to `"$LOCK_DIR/pid"` (or serialize stale-lock cleanup via `${LOCK_DIR}.recover`).
  2. Call `is_restart_lock_active()`. If active, exit `0` (the `EXIT` trap releases `$LOCK_DIR`).
  3. Inside `resolve_family()`:
     - Before reading/preparing when the map file already exists and is non-empty, call `wait_for_pingmon()`.
     - Before replacing an existing map file with `mv` (only when `cmp -s` detects an actual change), call `wait_for_pingmon()` again.

- **`pppoe-restart.sh`**
  1. `mkdir "$RESTART_LOCK_DIR"` (if busy, log warning and exit `0`).
  2. Write `$$` to `"$RESTART_LOCK_DIR/pid"`.
  3. `wait_for_pid_file "$PINGMON_PID_FILE" "pingmon" || exit 1`
  4. `wait_for_pid_file "$RESOLVE_PID_FILE" "pingmon-resolve" || exit 1`
  5. Run `ifdown "$WAN_INTERFACE"`, `sleep 3`, `ifup "$WAN_INTERFACE"`, then poll readiness.

### Why normal restart coordination avoids check-then-act races and deadlocks

* If `measure.sh` or `resolve.sh` acquires its lock **before** `pppoe-restart.sh` creates `$RESTART_LOCK_DIR`, `pppoe-restart.sh` observes their PID file and waits until they exit.
* If `pppoe-restart.sh` creates `$RESTART_LOCK_DIR` **first**, `measure.sh` / `resolve.sh` observe it after creating their own lock and exit `0` immediately (releasing their lock), so `pppoe-restart.sh` never blocks on them.
* Wait edges are strictly acyclic:
  * `pppoe-restart.sh` -> waits on `measure.sh` and `resolve.sh` (never the reverse).
  * `resolve.sh` -> waits on `measure.sh` (except when invoked by `measure.sh`, covered by `$PPID` below).

---

## 3. Parent-Process (`$PPID`) Recognition

When `measure.sh` invokes `resolve.sh` directly (e.g., after a reboot when map files do not exist yet), `measure.sh` holds `/tmp/pingmon.lock.d` for the entire duration of the resolver run.

Inside `resolve.sh`'s `wait_for_pingmon()`, if the PID read from `PINGMON_PID_FILE_*` equals `${PPID:-}`, the resolver breaks out of the wait loop immediately instead of waiting on its own parent.

**Constraint:** `measure.sh` must call `"$RESOLVER_SCRIPT"` directly in the main process (not inside a subshell or pipeline), so that the resolver's `$PPID` matches `/tmp/pingmon.lock.d/pid`.

---

## 4. Stale-Lock Handling

| Script | Checking | Behavior on dead PID | Behavior on missing/invalid PID |
| :--- | :--- | :--- | :--- |
| `measure.sh` | Own lock (`/tmp/pingmon.lock.d`) | No automatic removal; exits `0` silently | No automatic removal; exits `0` silently |
| `measure.sh` | `pppoe_restart.lock.d` (`is_restart_lock_active`) | Logs `user.warn` and ignores lock (does not delete) | Treated conservatively as active; exits `0` silently |
| `resolve.sh` | Own lock (`acquire_lock`) | Acquires `.recover`, sleeps 1 s, re-checks PID, removes stale lock via `rm -rf`, releases `.recover` | Treated as potentially just created until `.recover` double-check completes |
| `resolve.sh` | `pppoe_restart.lock.d` (`is_restart_lock_active`) | Logs `user.warn` and ignores lock (does not delete) | Treated conservatively as active; exits `0` silently |
| `resolve.sh` | `pingmon.lock.d` (`wait_for_pingmon`) | Logs `user.warn` and stops waiting (does not delete) | Logs `user.warn` and stops waiting (uses `[ -e ] \|\| break` to ignore normal deletion races) |
| `pppoe-restart.sh` | `pingmon.lock.d`, `pingmon_resolve.lock.d` (`wait_for_pid_file`) | Logs `user.warn` and stops waiting (does not delete) | Logs `user.warn` and stops waiting (uses `[ -e ] \|\| break` to ignore normal deletion races) |

---

## 5. Timeouts & Failure Behavior

* **`resolve.sh` `acquire_lock()`:** Wall-clock `date +%s` budget up to `MAX_WAIT_SECONDS` (default `105`; `0` disables). Returns `1` on timeout and notes if `${LOCK_DIR}.recover` still exists.
* **`resolve.sh` `wait_for_pingmon()`:** Counter incremented by `WAIT_SECONDS` (default `5`) up to `MAX_WAIT_SECONDS` (default `105`; `0` disables). Returns `1` on timeout without replacing the previous map.
* **`pppoe-restart.sh` `wait_for_pid_file()`:** Counter incremented by `WAIT_SECONDS` (default `2`) up to `MAX_WAIT_SECONDS` (default `105`; `0` disables). Logs `user.err` and aborts the restart (`exit 1`) rather than executing `ifdown` during an active measurement or resolution cycle.

---

## 6. Known Trade-offs & Manual Recovery

* **NTP clock jump:** During `resolve.sh`'s `acquire_lock()`, a large backward or forward clock jump changes `date +%s - al_start` and can extend or shorten the lock timeout.
* **Narrow stale-lock race in `resolve.sh`:** If a competing `resolve.sh` acquires and populates `$LOCK_DIR` in the brief window between the second `kill -0` check and `rm -rf "$LOCK_DIR"`, the lock could be removed prematurely.
* **`SIGKILL` while holding `.recover`:** Leaves `/tmp/pingmon_resolve.lock.d.recover` behind; subsequent resolver runs time out with an error referencing that path. Once verified no `resolve.sh` is running, clean up with:
  ```sh
  rmdir /tmp/pingmon_resolve.lock.d.recover
  ```

* **`SIGKILL` during `pppoe-restart.sh`:** Leaves `/tmp/pppoe_restart.lock.d` behind. If `pid` is valid but dead, `measure.sh` and `resolve.sh` ignore the stale lock with warnings. If `pid` is missing or invalid, both scripts treat the lock as active and skip their work until it is removed. After verifying that no PPPoE restart is running, clean up with:
  ```sh
  rm -f /tmp/pppoe_restart.lock.d/pid && rmdir /tmp/pppoe_restart.lock.d
  ```

* **`SIGKILL` during `measure.sh`:** Leaves `/tmp/pingmon.lock.d` behind. `resolve.sh` and `pppoe-restart.sh` continue after logging stale-lock warnings, while subsequent `measure.sh` runs exit `0` silently until the lock is removed. After verifying that no measurement process is running, clean up with:
  ```sh
  rm -f /tmp/pingmon.lock.d/pid && rmdir /tmp/pingmon.lock.d
  ```
