# SPEC-405: Daemon Debug Logging

## What

Add debug-level log messages to the daemon's key decision points so that
operators can troubleshoot event processing, change detection, and
reconciliation by setting `RUST_LOG=netfyr_daemon=debug`.

## Why

The daemon currently logs at info and warn only. When an external change
is silently dropped (e.g., address events after a restart), there is no
way to trace the event flow without rebuilding with additional
instrumentation. Debug-level messages at each filtering and decision
point let operators diagnose problems by enabling
`RUST_LOG=netfyr_daemon=debug` without recompiling.

## Implementation details

- Crate: `netfyr-daemon`
- Files:
  - `crates/netfyr-daemon/src/netlink_monitor.rs`
  - `crates/netfyr-daemon/src/server.rs`
  - `crates/netfyr-daemon/src/reconciler.rs`
  - `crates/netfyr-daemon/src/policy_store.rs`
- Dependencies: none new — `tracing` is already a dependency

All messages below use `tracing::debug!`. No existing log levels are
changed. No new dependencies are added.

### netlink_monitor.rs

1. **`dump_link_names` (RTM_GETLINK startup dump):** After the dump
   completes successfully, log the number of cached names and list them:
   `debug!("RTM_GETLINK dump: cached {} names: {:?}", count, names)`

2. **`process_buffer` (message parsing):** For each successfully parsed
   message, log the extracted fields:
   `debug!(ifindex, ?ifname, ?kind, "netlink event parsed")`

3. **`monitor_task` (debounce drain):** When the debounce timer fires
   and changes are emitted, log the count:
   `debug!(count, "debounce timer fired, emitting changes")`

4. **`parse_message`:** When a message type is not RTM_NEWLINK,
   RTM_DELLINK, RTM_NEWADDR, or RTM_DELADDR, log the ignored type:
   `debug!(nlmsg_type, "ignoring netlink message type")`

5. **`parse_link_message`:** When ifindex is invalid (<=0), log the
   rejection: `debug!(ifindex, "rejecting link message: invalid ifindex")`

6. **`parse_addr_message`:** When the buffer is too small, log it:
   `debug!(len, expected, "rejecting addr message: buffer too small")`

### server.rs

1. **Netlink change branch — self-change filtering:** When
   `is_applying()` is true and events are discarded, log:
   `debug!(count, "discarding netlink events during self-apply")`

2. **Netlink change branch — name resolution:** When a change has
   `ifname: None`, log:
   `debug!(ifindex, "dropping change: ifname not resolved")`

3. **Netlink change branch — unmanaged interface filtering:** When an
   interface is not in the managed set, log:
   `debug!(ifname, "dropping change: interface not managed")`

4. **Netlink change branch — all filtered:** When all changes in a batch
   are filtered out (empty `changed_names`), log:
   `debug!("all netlink changes filtered, no journal entry")`

5. **Netlink change branch — recording:** When external changes are
   recorded, log the names:
   `debug!(?changed_names, "recording external changes")`

### reconciler.rs

1. **`reconcile_and_apply` — inputs:** At the start, log the count of
   policy inputs and managed entities:
   `debug!(policy_count, entity_count, "starting reconciliation")`

2. **`reconcile_and_apply` — diff result:** After diff computation, log
   operation counts:
   `debug!(adds, modifies, removes, "diff computed")`

3. **`reconcile_and_apply` — apply result:** After backend apply, log
   the outcome:
   `debug!(succeeded, failed, skipped, "apply completed")`

4. **`record_external_change` — per-entity:** For each entity checked,
   log whether it changed:
   `debug!(entity, changed, field_count, "external change check")`

5. **`record_external_change` — result:** Log whether a journal entry
   was written or all entities were unchanged:
   `debug!(entities, "external change recorded")` or
   `debug!("no external field changes detected")`

### policy_store.rs

1. **`load` — directory scan:** After loading, log the count:
   `debug!(count, "loaded policies from directory")`

2. **`replace_all` — completion:** After the atomic write, log counts:
   `debug!(written, removed, "policies persisted")`

## Integration test infrastructure

Integration tests are shell scripts in `tests/`. Each script uses
`unshare --user --net` to create an unprivileged network namespace,
starts the daemon as a subprocess, and verifies debug log output. No
root required.

Shell test script rules (from SPEC-001):
- **Naming**: `405-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure.
- **Binary path**: locate binaries via `SCRIPT_DIR/../target/debug/netfyr` and `SCRIPT_DIR/../target/debug/netfyr-daemon` (overridable with `NETFYR_BIN` and `NETFYR_DAEMON_BIN` env vars). Check with `[[ ! -x "$NETFYR_BIN" ]]` and `exit 1` if missing.
- **Helpers**: source `tests/helpers.sh` which provides `netns_setup`, `create_veth`, `add_address`, `start_dnsmasq`, `cleanup`, and assertion functions. Uses SPEC-010 daemon test harness helpers (`require_binaries`, `daemon_test_setup`, `setup_journal`, `start_daemon`, `stop_daemon`).

### Test scenarios

#### 28. Debug logging covers key decision points (`405-debug-logging.sh`)
Verifies that debug-level messages appear for the main event flow:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Start the daemon with `RUST_LOG=netfyr_daemon=debug`, capturing stderr to a file.
4. Apply a policy setting mtu=1400 on `veth-e2e0`.
5. Run `ip link set veth-e2e0 mtu 1500` externally.
6. Sleep 1s (debounce).
7. Grep the daemon's stderr for:
   - `RTM_GETLINK dump` (startup cache)
   - `netlink event parsed` (message parsing)
   - `debounce timer fired` (debounce drain)
   - `recording external changes` (change recording)
   - `diff computed` (reconciliation)
8. Verify all 5 patterns are present.

## Verification

Run `cargo test -p netfyr-daemon` to verify no regressions. Debug
messages do not need dedicated unit tests — they are observational and
do not affect behavior. Run `make integration-test SPEC=405` to execute
this story's shell integration test.

## Depends on

- SPEC-010 (daemon test harness)
- SPEC-353 (external change detection — netlink monitor, event loop integration)
- SPEC-403 (daemon — event loop, reconciliation)
- SPEC-402 (policy store)

## Acceptance criteria
```gherkin
Feature: End-to-end debug logging
  Scenario: Debug messages appear for external change flow
    Given a namespace with a veth pair and the daemon started with RUST_LOG=netfyr_daemon=debug
    And a policy setting mtu=1400 on veth-e2e0 has been applied
    When `ip link set veth-e2e0 mtu 1500` is run externally
    And 1 second passes (debounce window)
    Then the daemon's stderr contains "RTM_GETLINK dump"
    And the daemon's stderr contains "netlink event parsed"
    And the daemon's stderr contains "debounce timer fired"
    And the daemon's stderr contains "recording external changes"
    And the daemon's stderr contains "diff computed"
```
