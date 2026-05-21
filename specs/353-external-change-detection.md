# SPEC-353: External Change Detection

## What

Add a netlink monitor to the daemon that detects network state changes made by other tools (e.g., `ip link set`, NetworkManager) or by the kernel itself (e.g., carrier loss, link state changes). When an external change is detected, the daemon records a journal entry with `Trigger::ExternalChange` but does not re-reconcile or revert the change. The operator decides what to do.

## Why

In a managed environment, changes can come from multiple sources: netfyr policies, DHCP leases, manual operator commands, other network management tools, or the kernel itself (carrier detection, hotplug events). Without external change detection, the journal (SPEC-351) only records changes initiated by netfyr. This creates blind spots -- an operator investigating "why is eth0's MTU wrong?" would find no journal entry if the change was made by another tool.

Recording external changes in the journal provides a complete audit trail regardless of the change source. This is especially valuable for:
- Incident investigation: "something changed the MTU at 3am, what was it?"
- Drift detection: "the state no longer matches what netfyr applied"
- Debugging: understanding the interplay between netfyr and other tools

The daemon does not re-reconcile on external changes because that would silently fight other tools. If an operator deliberately sets a temporary MTU for debugging, they don't want netfyr to immediately revert it. The journal records what happened; the operator can run `netfyr apply` to re-enforce desired state if needed.

## User interaction

External change detection is transparent to the user. When enabled (default in daemon mode), external changes appear in `netfyr history` output:

```
SEQ  TIMESTAMP              TRIGGER       ENTITIES  CHANGES
145  2026-04-20 15:10:05    external      eth0      mtu 1400→1500
144  2026-04-20 15:00:00    policy-apply  eth0      mtu 1500→1400
```

The detail view shows which entities changed:

```
Entry #145 at 2026-04-20 15:10:05 UTC
Trigger: external-change
  Changed entities: eth0
Diff:
  ~ ethernet eth0
      mtu: 9000 -> 1500
Outcome: observed (no action taken)
```

## Implementation details

- Crate: `netfyr-daemon`
- Files:
  - `crates/netfyr-daemon/src/netlink_monitor.rs` -- (new) netlink subscription, debounce, change detection
  - `crates/netfyr-daemon/src/server.rs` -- add netlink monitor branch to the `tokio::select!` event loop
  - `crates/netfyr-daemon/src/reconciler.rs` -- add `set_applying` flag for self-change exclusion
- Dependencies (external crates): none new -- `rtnetlink` and `netlink-sys` are already dependencies via SPEC-102

### Netlink monitoring

The daemon opens a second netlink socket (separate from the one used for queries and applies) subscribed to multicast groups for link, address, and route notifications:

```rust
// crates/netfyr-daemon/src/netlink_monitor.rs

use netlink_sys::{Socket, SocketAddr, protocols::NETLINK_ROUTE};

pub struct NetlinkMonitor {
    /// Receives parsed change notifications.
    change_rx: mpsc::Receiver<NetlinkChange>,
    /// Handle to the monitoring task.
    task: JoinHandle<()>,
}

pub struct NetlinkChange {
    /// The interface index that changed.
    pub ifindex: u32,
    /// The interface name (if available from the notification).
    pub ifname: Option<String>,
    /// What kind of change was observed.
    pub kind: ChangeKind,
}

pub enum ChangeKind {
    LinkChanged,      // IFLA attributes changed (mtu, state, etc.)
    AddressAdded,     // IPv4 address added
    AddressRemoved,   // IPv4 address removed
    RouteAdded,       // IPv4 route added
    RouteRemoved,     // IPv4 route removed
}

impl NetlinkMonitor {
    /// Start the netlink monitor.
    /// Subscribes to RTNLGRP_LINK, RTNLGRP_IPV4_IFADDR, and RTNLGRP_IPV4_ROUTE.
    pub async fn start() -> Result<Self>;

    /// Receive the next coalesced change notification.
    /// Returns None if the monitor is stopped.
    pub async fn next_change(&mut self) -> Option<Vec<NetlinkChange>>;

    /// Stop the monitor.
    pub async fn stop(self);
}
```

### Startup cache pre-population

`RTM_NEWADDR` messages carry only `ifindex`, not `ifname`. The monitor resolves names from an internal `name_cache: HashMap<u32, String>`, populated only when `RTM_NEWLINK` messages arrive. After a daemon restart, this cache is empty. If no link attribute change occurs before an address change, the cache has no mapping and the address event is silently dropped (the `ifname` field is `None`, and the event loop's `.filter_map(|c| c.ifname)` skips it).

To ensure the cache is populated from the start, the monitor sends an `RTM_GETLINK` dump request (`NLM_F_REQUEST | NLM_F_DUMP`) on the same `netlink_sys::Socket` during initialization. This is done while the socket is still in blocking mode (before `set_non_blocking(true)`), after `bind_auto()` but before `add_membership()`. Each response message is parsed with the existing `parse_link_message()` function to extract `(ifindex, ifname)` pairs into the cache.

The startup sequence is: `bind_auto()` → `RTM_GETLINK` dump (blocking) → `set_non_blocking(true)` → `add_membership()` for multicast groups.

If the dump request fails, the monitor logs a warning and continues with an empty cache. This is non-fatal — the cache will still be populated by subsequent `RTM_NEWLINK` messages during normal operation, though address-only changes on interfaces that haven't had a link event will be missed until one occurs.

### Netlink multicast groups

Subscribe to:
- `RTNLGRP_LINK` (group 1) -- link creation, deletion, attribute changes (mtu, state, flags)
- `RTNLGRP_IPV4_IFADDR` (group 5) -- IPv4 address additions and removals
- `RTNLGRP_IPV4_ROUTE` (group 6) -- IPv4 route additions and removals

These groups provide real-time notifications for all the fields netfyr manages on ethernet interfaces.

### Debounce

Network changes often arrive as bursts -- for example, bringing an interface up may generate link state, address, and route notifications in rapid succession. The monitor debounces notifications:

1. On receiving a netlink message, record the interface index and change kind.
2. Start a 500ms timer (or reset it if already running).
3. When the timer expires, emit all accumulated changes as a single `Vec<NetlinkChange>`.
4. This coalesces burst changes into one journal entry per interface per event.

The debounce window is hardcoded at 500ms. This is long enough to coalesce burst changes but short enough to feel responsive in the history output.

### Self-change exclusion

When the daemon applies changes via `reconcile_and_apply()`, it generates netlink notifications for its own changes. These must be excluded from external change detection to avoid spurious journal entries.

The reconciler exposes an `applying` flag:

```rust
// In Reconciler
pub fn set_applying(&self, applying: bool);
pub fn is_applying(&self) -> bool;
```

The event loop flow:
1. Before calling `reconcile_and_apply()`, set `applying = true`.
2. `reconcile_and_apply()` applies diffs and writes a journal entry.
3. After it returns, set `applying = false`.
4. In the netlink monitor branch, if `reconciler.is_applying()`, discard the notification.

The flag uses an `AtomicBool` for thread safety (the monitor task runs on a separate tokio task).

### Event loop integration

Add a new branch to the daemon's `tokio::select!` loop in `serve_varlink()`:

```rust
// New branch in tokio::select!
Some(changes) = netlink_monitor.next_change() => {
    if reconciler.is_applying() {
        continue; // Discard self-changes
    }

    // Query current state of changed interfaces
    let mut changed_entities = Vec::new();
    for change in &changes {
        let ifname = match &change.ifname {
            Some(name) => name.clone(),
            None => continue, // Can't identify interface without a name
        };

        let actual = backend_registry.query_one("ethernet", &ifname).await;
        if let Ok(Some(current_state)) = actual {
            // Compare against last known state from journal
            if let Some(ref journal) = journal {
                let last = journal.latest_state_for(&ifname)?;
                if let Some(last_state) = last {
                    let diff = compute_external_diff(&last_state, &current_state);
                    if !diff.operations.is_empty() {
                        changed_entities.push(ifname);
                    }
                }
            }
        }
    }

    if !changed_entities.is_empty() {
        if let Some(ref mut journal) = journal {
            // Query full system state for the snapshot
            let actual_state = backend_registry.query_all().await?;
            let entry = JournalEntry {
                seq: 0,
                timestamp: Utc::now(),
                trigger: Trigger::ExternalChange { changed_entities: changed_entities.clone() },
                active_policies: summarize_policies(policy_store.policies()),
                diff: compute_full_external_diff(&journal, &actual_state),
                state_after: SerializableStateSet::from(&actual_state),
                outcome: ApplyOutcome::Observed,
            };
            if let Err(e) = journal.append(entry) {
                tracing::warn!("Failed to write external change journal entry: {}", e);
            } else {
                tracing::info!("External change detected on: {}", changed_entities.join(", "));
            }
        }
    }
}
```

### Computing external diffs

To record what changed externally, the daemon compares the current system state against the last known state from the journal. The `compute_external_diff` function:

1. For each entity in the current state, find its last snapshot in the journal.
2. Compare field values. Any field that differs produces a `SerializableFieldChange` with `change_kind: "set"` and both `current` (old value from journal) and `desired` (new value from system). This applies to both scalar fields (e.g., `mtu`) and list fields (e.g., `addresses`, `routes`). The backend query (SPEC-102) returns routes via `RTM_GETROUTE` dump filtered by output interface, so the current state always includes the `routes` field for managed interfaces.
3. Read-only fields (`carrier`, `speed`, `mac`, `driver`, `name`, `operstate` — the same set defined in `READONLY_FIELDS` in `crates/netfyr-backend/src/netlink/apply.rs`) are excluded from the comparison. These fields are reported by the backend query but are never set by policies, so the journal's `state_after` (which stores the desired state on policy-apply entries) will not contain them. Comparing them against the live query would produce spurious diffs (e.g., `+driver` every time).
4. Entities in the journal but not in the current state produce "remove" operations.
5. Entities in the current state but not in the journal are ignored (they might be unmanaged).

## Depends on

- SPEC-010 (daemon test harness)
- SPEC-351 (journal infrastructure -- provides Journal, JournalEntry, Trigger::ExternalChange, and latest_state_for)
- SPEC-102 (rtnetlink query -- backend query used to get current state of changed interfaces)
- SPEC-403 (daemon -- the tokio::select! event loop where the monitor branch is added)

## Integration test infrastructure

All integration tests use the SPEC-010 daemon test harness (`require_binaries`, `daemon_test_setup`, `setup_journal`, `start_daemon`, `stop_daemon`, `restart_daemon`, `wait_for_address`, `wait_for_no_address`, `setup_dhcp_topology`).

#### 26. External change detection (`353-external-change.sh`)
Verifies the daemon detects and journals external network changes without reverting them:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Start the daemon.
4. Apply a policy setting mtu=1400 on `veth-e2e0`. Note journal entry count.
5. **External MTU change**: run `ip link set veth-e2e0 mtu 1500`.
6. Sleep 1s (wait for debounce window).
7. Run `netfyr history -n 1 -o json` and verify the latest entry has trigger type `"external_change"`.
8. Verify the entry's diff shows mtu changed from 1400 to 1500.
9. Verify `ip link show veth-e2e0` still shows mtu=1500 (daemon did not re-reconcile).
10. **External address additions**: run `ip addr add 10.99.0.1/24 dev veth-e2e0` and `ip addr add 10.99.0.2/24 dev veth-e2e0`.
11. Sleep 1s.
12. Verify a new journal entry with trigger `"external_change"` was recorded.
13. Verify the entry's diff shows the address additions.
14. Verify `ip addr show veth-e2e0` shows both 10.99.0.1/24 and 10.99.0.2/24.
15. **External address removal**: run `ip addr del 10.99.0.1/24 dev veth-e2e0`.
16. Sleep 1s.
17. Verify a new journal entry with trigger `"external_change"` was recorded.
18. Verify the entry's diff shows the address removal.
19. Verify `ip addr show veth-e2e0` shows only 10.99.0.2/24.
20. **External route addition**: run `ip route add 10.99.0.0/24 dev veth-e2e0`.
21. Sleep 1s.
22. Verify a new journal entry with trigger `"external_change"` was recorded.
23. Verify the entry's diff shows the route addition.
24. **External route removal**: run `ip route del 10.99.0.0/24 dev veth-e2e0`.
25. Sleep 1s.
26. Verify a new journal entry with trigger `"external_change"` was recorded.
27. Verify the entry's diff shows the route removal.
28. **Multiple routes added at once**: run `ip route add 10.99.1.0/24 dev veth-e2e0` and `ip route add 10.99.2.0/24 dev veth-e2e0`.
29. Sleep 1s.
30. Verify a single journal entry with trigger `"external_change"` is recorded (debounce coalesces).
31. Verify the entry's diff shows both route additions.
32. **Mixed address and route changes**: run `ip addr add 10.99.0.3/24 dev veth-e2e0` and `ip route add 10.99.3.0/24 dev veth-e2e0` in quick succession.
33. Sleep 1s.
34. Verify a journal entry with trigger `"external_change"` is recorded.
35. Verify the entry's diff shows both the address addition and the route addition.
36. **Mixed additions and removals**: run `ip route del 10.99.1.0/24 dev veth-e2e0` and `ip route add 10.99.4.0/24 dev veth-e2e0` in quick succession.
37. Sleep 1s.
38. Verify a journal entry with trigger `"external_change"` is recorded.
39. Verify the entry's diff shows the route removal and the route addition.
40. Verify the daemon did not re-apply the original policy state at any point during the test.
41. **History text output shows inline values**: run `netfyr history -n 3` (text format).
42. Verify the CHANGES column shows `mtu 1400→1500` (not `~mtu`) for the MTU change entry.
43. Verify the CHANGES column shows actual addresses for address change entries (e.g., `+10.99.0.1/24`).
44. Verify the TRIGGER column shows `external` for the external change entries.
45. Verify the ENTITIES column shows `veth-e2e0` without a `+` or `-` prefix (external changes modify existing entities).

#### 49. External change detection after daemon restart (`353-external-change-after-restart.sh`)
Verifies that external change monitoring resumes correctly after a daemon restart.

#### 50. External change detection for carrier state (`353-external-change-carrier.sh`)
Verifies that the daemon detects carrier state changes as external changes.

#### 51. External change detection for enabled state (`353-external-change-enabled.sh`)
Verifies that the daemon detects interface enable/disable changes.

#### 52. External change detection for routes (`353-external-change-routes.sh`)
Verifies external route change detection in isolation (separate from the combined scenario 26).

#### 53. Self-change excluded from external changes (`353-self-change-excluded.sh`)
Verifies that changes made by netfyr itself during reconciliation are not recorded as external changes.

## Verification

Run `make integration-test SPEC=353` to execute all integration test scripts for this story. All tests must pass.

## Acceptance criteria

```gherkin
Feature: Netlink monitor
  Scenario: Monitor detects MTU change
    Given the daemon is running and has applied mtu=9000 to veth-e2e0
    When `ip link set veth-e2e0 mtu 1500` is run externally
    Then a journal entry is recorded with trigger "external_change"
    And the entry's diff shows mtu: 9000 -> 1500
    And the entry's outcome is "observed"
    And the entry's changed_entities includes "veth-e2e0"

  Scenario: Monitor detects address addition
    Given the daemon is running with veth-e2e0 having address 10.99.0.1/24
    When `ip addr add 10.99.0.2/24 dev veth-e2e0` is run externally
    Then a journal entry is recorded with trigger "external_change"
    And the entry's diff shows the address addition

  Scenario: Monitor detects address removal
    Given the daemon is running with veth-e2e0 having addresses 10.99.0.1/24 and 10.99.0.2/24
    When `ip addr del 10.99.0.2/24 dev veth-e2e0` is run externally
    Then a journal entry is recorded with trigger "external_change"
    And the entry's diff shows the address removal

  Scenario: Self-changes are excluded
    Given the daemon is running
    When a policy is submitted that changes mtu on veth-e2e0
    Then exactly one journal entry is recorded with trigger "policy_apply"
    And no journal entry is recorded with trigger "external_change"

  Scenario: Burst changes are coalesced
    Given the daemon is running
    When `ip link set veth-e2e0 mtu 1500` and `ip addr add 10.99.0.2/24 dev veth-e2e0` are run in quick succession
    Then a single journal entry is recorded (not two)
    And the entry's diff includes both the mtu and address changes

  Scenario: External changes do not trigger re-reconciliation
    Given the daemon is running with a policy setting mtu=9000 on veth-e2e0
    When `ip link set veth-e2e0 mtu 1500` is run externally
    Then the daemon records the change but does not re-apply mtu=9000
    And veth-e2e0 retains mtu=1500

  Scenario: Address change detected after daemon restart
    Given the daemon is running and has applied address 10.99.0.1/24 to veth-e2e0
    And the daemon is restarted (without any link attribute changes occurring)
    When `ip addr add 10.99.0.2/24 dev veth-e2e0` is run externally
    Then a journal entry is recorded with trigger "external_change"
    And the entry's diff shows the address addition

  Scenario: Monitor detects route addition
    Given the daemon is running with veth-e2e0 managed
    When `ip route add 10.99.1.0/24 via 10.99.0.254 dev veth-e2e0` is run externally
    Then a journal entry is recorded with trigger "external_change"
    And the entry's diff shows the route addition

  Scenario: Monitor detects route removal
    Given veth-e2e0 has route 10.99.1.0/24
    When `ip route del 10.99.1.0/24 dev veth-e2e0` is run externally
    Then a journal entry is recorded with trigger "external_change"
    And the entry's diff shows the route removal

  Scenario: Route and address changes are coalesced
    Given the daemon is running with veth-e2e0 managed
    When `ip addr add 10.99.0.3/24 dev veth-e2e0` and `ip route add 10.99.3.0/24 dev veth-e2e0` are run in quick succession
    Then a single journal entry is recorded with trigger "external_change"
    And the entry's diff shows both the address addition and the route addition

  Scenario: Read-only fields are excluded from external diffs
    Given the daemon is running and has applied mtu=9000 to veth-e2e0
    When `ip link set veth-e2e0 mtu 1500` is run externally
    Then the journal entry's diff does not mention "driver", "carrier", "speed", "mac", or "name"

  Scenario: Monitor ignores unmanaged interfaces
    Given the daemon is running with policies only for veth-e2e0
    When `ip link set veth-other0 mtu 1500` is run on an unmanaged interface
    Then no journal entry is recorded for veth-other0

Feature: End-to-end external change detection
  Scenario: Daemon detects external MTU change
    Given a namespace with a veth pair, the daemon running, and NETFYR_JOURNAL_DIR set
    And a policy setting mtu=1400 on veth-e2e0 has been applied
    When `ip link set veth-e2e0 mtu 1500` is run externally
    And 1 second passes (debounce window)
    Then the latest journal entry has trigger "external_change"
    And the entry's diff shows mtu: 1400 -> 1500
    And veth-e2e0 still has mtu=1500 (daemon did not re-reconcile)

  Scenario: Daemon detects external address additions
    Given the daemon is running with veth-e2e0 managed
    When `ip addr add 10.99.0.1/24 dev veth-e2e0` and `ip addr add 10.99.0.2/24 dev veth-e2e0` are run
    And 1 second passes
    Then a journal entry with trigger "external_change" is recorded
    And the entry's diff shows the address additions
    And veth-e2e0 has both 10.99.0.1/24 and 10.99.0.2/24

  Scenario: Daemon detects external address removal
    Given veth-e2e0 has addresses 10.99.0.1/24 and 10.99.0.2/24
    When `ip addr del 10.99.0.1/24 dev veth-e2e0` is run
    And 1 second passes
    Then a journal entry with trigger "external_change" is recorded
    And the entry's diff shows the address removal
    And veth-e2e0 has only 10.99.0.2/24

  Scenario: Daemon detects external route addition
    Given the daemon is running with veth-e2e0 managed
    When `ip route add 10.99.0.0/24 dev veth-e2e0` is run externally
    And 1 second passes
    Then a journal entry with trigger "external_change" is recorded
    And the entry's diff shows the route addition

  Scenario: Daemon detects external route removal
    Given veth-e2e0 has route 10.99.0.0/24
    When `ip route del 10.99.0.0/24 dev veth-e2e0` is run externally
    And 1 second passes
    Then a journal entry with trigger "external_change" is recorded
    And the entry's diff shows the route removal

  Scenario: Daemon detects multiple routes added at once
    Given the daemon is running with veth-e2e0 managed
    When `ip route add 10.99.1.0/24 dev veth-e2e0` and `ip route add 10.99.2.0/24 dev veth-e2e0` are run in quick succession
    And 1 second passes
    Then a single journal entry with trigger "external_change" is recorded (coalesced)
    And the entry's diff shows both route additions

  Scenario: Daemon detects mixed address and route changes
    Given the daemon is running with veth-e2e0 managed
    When `ip addr add 10.99.0.3/24 dev veth-e2e0` and `ip route add 10.99.3.0/24 dev veth-e2e0` are run in quick succession
    And 1 second passes
    Then a journal entry with trigger "external_change" is recorded
    And the entry's diff shows both the address addition and the route addition

  Scenario: Daemon detects mixed route additions and removals
    Given veth-e2e0 has routes 10.99.1.0/24 and 10.99.2.0/24
    When `ip route del 10.99.1.0/24 dev veth-e2e0` and `ip route add 10.99.4.0/24 dev veth-e2e0` are run in quick succession
    And 1 second passes
    Then a journal entry with trigger "external_change" is recorded
    And the entry's diff shows the route removal and the route addition

  Scenario: Daemon does not re-apply policy after external changes
    Given a policy setting mtu=1400 was applied via the daemon
    When mtu, addresses, and routes are changed externally across multiple steps
    Then the daemon records each change but never re-applies the original state

  Scenario: History text output shows inline values for external changes
    Given external changes have been recorded (mtu 1400->1500, address additions)
    When `netfyr history -n 3` is run (text format)
    Then the CHANGES column shows "mtu 1400->1500" (not "~mtu")
    And the CHANGES column shows actual address values (e.g., "+10.99.0.1/24")
    And the TRIGGER column shows "external"
    And the ENTITIES column shows "veth-e2e0" without lifecycle prefix

Feature: End-to-end external change edge cases
  Scenario: External change monitoring resumes after daemon restart
    Given a daemon was running, applied a policy, was restarted
    When an external change is made after the restart
    Then the daemon detects and journals the change

  Scenario: External change detection for carrier state
    Given the daemon is running with a managed interface
    When the carrier state changes externally
    Then the daemon detects and journals the carrier state change

  Scenario: External change detection for enabled state
    Given the daemon is running with a managed interface
    When the interface is disabled externally
    Then the daemon detects and journals the enabled state change

  Scenario: External change detection for routes in isolation
    Given the daemon is running with a managed interface
    When routes are added or removed externally
    Then the daemon detects and journals the route changes

  Scenario: Self-changes are excluded from external change detection
    Given the daemon is running and a policy is applied
    When netfyr itself changes the interface during reconciliation
    Then no external_change journal entry is recorded for that change
```
