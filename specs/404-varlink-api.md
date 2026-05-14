# SPEC-404: Varlink API

## What
Define the Varlink interface for communication between the `netfyr` CLI and the `netfyr-daemon`. The interface provides methods to submit policies (with replace-all semantics), query current state, perform dry-run previews, and retrieve system overview information. The interface definition lives in the `netfyr-varlink` crate as both a `.varlink` interface file and generated Rust types.

## Why
The CLI and daemon need a well-defined IPC protocol. Varlink is a simple, JSON-based interface description language designed for system services on Linux. It uses Unix domain sockets, supports service discovery, and has a straightforward request/response model. Varlink is a natural fit for netfyr because it is the standard IPC protocol for modern Linux system services, integrates with systemd socket activation, and has Rust client/server libraries.

## User interaction
Users do not interact with the Varlink API directly. The CLI automatically detects whether the daemon is running (by attempting to connect to `/run/netfyr/netfyr.sock`) and routes `apply` and `query` commands through the API when the daemon is available.

## Implementation details
- Crate: `netfyr-varlink` (library)
- Files: `src/lib.rs`, `src/io.netfyr.varlink`, `src/client.rs`, `src/types.rs`
- Dependencies (external crates): `varlink` (Varlink protocol implementation), `serde` (serialization), `serde_json` (JSON encoding)

### Varlink interface definition (`src/io.netfyr.varlink`)

```varlink
interface io.netfyr

method SubmitPolicies(policies: []Policy) -> (report: ApplyReport)

method Query(selector: ?Selector) -> (entities: []State)

method DryRun(policies: []Policy) -> (diff: StateDiff)

method GetStatus() -> (status: DaemonStatus)

method GetHistory(count: ?int, since: ?string, trigger: ?string, selector_name: ?string) -> (entries: []object)

method GetJournalEntry(seq: int) -> (entry: ?object)

method Revert(target_seq: int, dry_run: bool) -> (report: ApplyReport, entry_timestamp: string)

method GetShowInfo() -> (info: ShowInfo)

type Policy (
    name: string,
    factory: string,
    priority: ?int,
    selector: ?Selector,
    state: ?StateDef,
    states: ?[]StateDef
)

type Selector (
    type: ?string,
    name: ?string,
    driver: ?string,
    mac: ?string,
    pci_path: ?string
)

type StateDef (
    entity_type: string,
    selector: Selector,
    fields: object
)

type State (
    entity_type: string,
    selector: Selector,
    fields: object
)

type ApplyReport (
    succeeded: int,
    failed: int,
    skipped: int,
    changes: []ChangeEntry,
    conflicts: []ConflictEntry
)

type ChangeEntry (
    kind: string,
    entity_type: string,
    entity_name: string,
    description: string,
    status: string
)

type ConflictEntry (
    entity_type: string,
    entity_name: string,
    field_name: string,
    policies: []string,
    values: []string
)

type StateDiff (
    operations: []DiffOperation
)

type DiffOperation (
    kind: string,
    entity_type: string,
    entity_name: string,
    field_changes: []FieldChange
)

type FieldChange (
    field_name: string,
    change_kind: string,
    current: ?object,
    desired: ?object
)

type DaemonStatus (
    uptime_seconds: int,
    active_policies: int,
    running_factories: []FactoryStatus
)

type FactoryStatus (
    policy_id: string,
    factory_type: string,
    interface_name: string,
    state: string,
    lease_ip: ?string
)

type ShowInfo (
    daemon: DaemonInfo,
    interfaces: []InterfaceInfo
)

type DaemonInfo (
    status: string,
    uptime_seconds: ?int
)

type InterfaceInfo (
    name: string,
    enabled: ?bool,
    carrier: ?bool,
    addresses: ?[]string,
    policies: ?[]PolicyInfo,
    dhcp: ?DhcpInfo,
    config_state: ?string,
    config_drift: ?[]DriftEntry
)

type DriftEntry (
    field_name: string,
    description: string
)

type PolicyInfo (
    name: string,
    type: string
)

type DhcpInfo (
    state: string,
    lease_address: ?string,
    lease_time_secs: ?int,
    lease_remaining_secs: ?int
)

error InvalidPolicy (reason: string)
error BackendError (reason: string)
error InternalError (reason: string)
error EntryNotFound (reason: string)
error PermissionDenied (reason: string)
```

### Client (`src/client.rs`)

The client is used by the CLI to communicate with the daemon.

```rust
pub struct VarlinkClient {
    connection: varlink::Connection,
}

impl VarlinkClient {
    /// Connect to the daemon's Varlink socket.
    /// Returns Err if the socket does not exist or connection is refused.
    pub fn connect(socket_path: &str) -> Result<Self>;

    /// Submit policies with replace-all semantics.
    /// The daemon replaces its entire policy set, reconciles, and applies.
    pub async fn submit_policies(&self, policies: Vec<Policy>) -> Result<ApplyReport>;

    /// Query current system state via the daemon.
    /// The selector may include a `type` field to filter by entity type.
    pub async fn query(
        &self,
        selector: Option<&Selector>,
    ) -> Result<StateSet>;

    /// Dry-run: compute what would change if these policies were submitted.
    pub async fn dry_run(&self, policies: Vec<Policy>) -> Result<StateDiff>;

    /// Get daemon status (uptime, active policies, running factories).
    pub async fn get_status(&self) -> Result<DaemonStatus>;

    /// Get journal history entries with optional filtering.
    pub async fn get_history(
        &self,
        count: Option<usize>,
        since: Option<&str>,
        trigger: Option<&str>,
        selector_name: Option<&str>,
    ) -> Result<Vec<serde_json::Value>>;

    /// Get a single journal entry by sequence number.
    pub async fn get_journal_entry(&self, seq: i64) -> Result<Option<serde_json::Value>>;

    /// Revert system state to a previous journal snapshot.
    /// If dry_run is true, returns what would change without applying.
    pub async fn revert(&self, target_seq: i64, dry_run: bool) -> Result<(ApplyReport, String)>;

    /// Get system overview (daemon status, interfaces, policies, DHCP state).
    pub async fn get_show_info(&self) -> Result<ShowInfo>;
}
```

### Concurrent client handling

The Varlink server spawns a task per client connection, enabling multiple CLI instances to communicate with the daemon simultaneously. Shared mutable state (PolicyStore, FactoryManager, Reconciler) is protected by `Arc<tokio::sync::Mutex<DaemonState>>`. Each connection is handled independently — a slow client does not block others.

### Socket path

The default Varlink socket path is `/run/netfyr/netfyr.sock`. Both the daemon and CLI read the `NETFYR_SOCKET_PATH` environment variable to override this path (see SPEC-403 for daemon, SPEC-301/302 for CLI). The override is essential for integration tests, which run in user namespaces where `/run/netfyr/` is not writable.

The socket is:
- Created by the daemon on startup, or by systemd socket activation.
- Used by the CLI for auto-detection: if `connect(socket_path)` succeeds, daemon mode is used.
- Cleaned up when the daemon shuts down (or by systemd).

### Method semantics

**SubmitPolicies**:
- Input: array of Policy objects (the complete desired policy set).
- Semantics: replace-all. The daemon discards its current policy set and adopts the submitted set.
- The daemon persists the new policies, syncs factories (stop removed DHCP, start new DHCP), reconciles, and applies.
- Returns: ApplyReport with the results of the apply operation.
- Errors: `InvalidPolicy` if any policy fails validation, `BackendError` if apply fails entirely.

**Query**:
- Input: optional selector filter. The selector may include a `type` field to filter by entity type (e.g., `type: "ethernet"`), alongside the usual name/driver/mac/pci_path filters.
- Semantics: queries the current system state via the backend. If a `type` is given, queries only that backend. Otherwise queries all backends.
- Returns: array of State objects matching the filters.
- Errors: `BackendError` if the backend query fails.

**DryRun**:
- Input: array of Policy objects (the hypothetical policy set).
- Semantics: computes what would change if these policies were submitted, without actually applying.
- The daemon reconciles the submitted policies (including any running factory states) against the current system state.
- Returns: StateDiff with the operations that would be performed.
- Errors: `InvalidPolicy`, `BackendError`.

**GetStatus**:
- Input: none.
- Returns: `DaemonStatus` with uptime, active policy count, and running factory details.
- Errors: `InternalError` on unexpected failures.

**GetHistory**:
- Input: optional filters — `count` (max entries), `since` (ISO 8601 or relative duration), `trigger` (trigger type name), `selector_name` (entity name filter).
- Returns: array of journal entries as JSON objects. Entries are returned in reverse chronological order.
- Errors: `InternalError` on unexpected failures.

**GetJournalEntry**:
- Input: `seq` (sequence number, positive absolute or negative offset from end).
- Returns: the full journal entry as a JSON object, or null if not found.
- Errors: `EntryNotFound` if the sequence number doesn't exist. `InternalError` on unexpected failures.

**Revert**:
- Input: `target_seq` (the journal sequence number to revert to), `dry_run` (if true, preview only).
- Semantics: looks up the state snapshot from the target journal entry, computes a diff against the current system state, and applies the diff (unless dry_run). Records a new journal entry with trigger type "revert".
- Returns: `ApplyReport` with the results and the timestamp of the target entry.
- Errors: `EntryNotFound` if the target entry doesn't exist. `BackendError` if apply fails. `PermissionDenied` if the client is not root (unless dry_run=true).

**GetShowInfo**:
- Input: none.
- The daemon enumerates all system interfaces via the backend (`query_all()`), cross-references each with the policy store (to find policies targeting that interface) and the factory manager (to find DHCP state), and builds the `ShowInfo` response.
- Returns: `ShowInfo` with daemon status and per-interface details.
- `DaemonInfo.status` is always `"running"` when called via Varlink (the method is only reachable when the daemon is running). `uptime_seconds` is present when status is `"running"`.
- `InterfaceInfo.enabled` and `InterfaceInfo.carrier` reflect the link state from the backend query.
- `InterfaceInfo.addresses` is present when the interface has IP addresses assigned.
- `InterfaceInfo.policies` is present (possibly empty array) for all interfaces when the daemon has policy data. The CLI sets it to absent when fabricating the response in daemon-free mode.
- `InterfaceInfo.dhcp` is present only for interfaces with a DHCP factory. `DhcpInfo.lease_address`, `lease_time_secs`, and `lease_remaining_secs` are present only when `state` is `"running"` (not `"waiting"`).
- `InterfaceInfo.config_state` is `"applied"` or `"drifted"`, present only for managed interfaces.
- `InterfaceInfo.config_drift` is present only when `config_state` is `"drifted"`, listing per-field details as `DriftEntry` objects with `field_name` and `description`.
- Errors: `InternalError` on unexpected failures.

### Per-method authorization

The daemon socket is accessible to non-root users, but write operations that mutate system state require root (uid 0). A `requires_root()` function in the server checks the client's uid via `SO_PEERCRED` and enforces authorization per method:

| Method | Requires root |
|---|---|
| SubmitPolicies | yes |
| Query | no |
| DryRun | no |
| GetStatus | no |
| GetHistory | no |
| GetJournalEntry | no |
| Revert (dry_run=false) | yes |
| Revert (dry_run=true) | no |
| GetShowInfo | no |

Non-root clients calling a root-required method receive a `PermissionDenied` error with a message indicating the method requires root.

### Type mapping

Varlink types map to Rust types in the `netfyr-varlink` crate. The `types.rs` module provides conversion functions between Varlink JSON types and the core `netfyr-state` / `netfyr-policy` types:

```rust
impl From<Policy> for varlink::Policy { ... }
impl TryFrom<varlink::Policy> for Policy { ... }
impl From<StateSet> for Vec<varlink::State> { ... }
impl From<ApplyReport> for varlink::ApplyReport { ... }
impl From<StateDiff> for varlink::StateDiff { ... }
impl From<ShowInfo> for varlink::ShowInfo { ... }
```

### Error handling

- Connection refused / socket not found: The CLI treats this as "daemon not running" and falls back to daemon-free mode. This is not an error in the Varlink layer.
- `InvalidPolicy`: Returned when submitted policies fail validation (e.g., unknown factory type, missing required fields). The CLI prints the error and exits with code 2.
- `BackendError`: Returned when the backend (netlink) operation fails. The CLI prints the error details.
- `InternalError`: Unexpected daemon errors. The CLI prints a generic error message.

## Depends on
- SPEC-004 (StateSet type)
- SPEC-007 (Policy types)
- SPEC-203 (StateDiff type)

## Integration test infrastructure
Integration tests are shell scripts in `tests/`. Each script uses `unshare --user --net` to create an unprivileged network namespace, starts the daemon, submits policies via `netfyr apply`, and verifies state via `netfyr query`. No root required.

Shell test script rules (from SPEC-001):
- **Naming**: `404-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure. Never wrap `netns_setup` or `start_dnsmasq` with `|| exit 0`.
- **Binary path**: locate binaries via `SCRIPT_DIR/../target/debug/netfyr` and `SCRIPT_DIR/../target/debug/netfyr-daemon` (overridable with `NETFYR_BIN` and `NETFYR_DAEMON_BIN` env vars). Check with `[[ ! -x "$NETFYR_BIN" ]]` and `exit 1` if missing.
- **Helpers**: source `tests/helpers.sh` which provides `netns_setup`, `create_veth`, `add_address`, `start_dnsmasq`, `cleanup`, and assertion functions.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=404` to execute this story's shell integration tests. All tests must pass. This is a required verification step — the story is not complete until shell tests pass.

## Acceptance criteria
```gherkin
Feature: Varlink API definition
  Scenario: Interface definition file is valid
    Given the file src/io.netfyr.varlink exists
    When it is parsed by a Varlink interface parser
    Then it parses without errors
    And it defines 8 methods: SubmitPolicies, Query, DryRun, GetStatus, GetHistory, GetJournalEntry, Revert, GetShowInfo

  Scenario: Client connects to daemon socket
    Given the daemon is running and listening on /run/netfyr/netfyr.sock
    When VarlinkClient::connect("/run/netfyr/netfyr.sock") is called
    Then the connection succeeds

  Scenario: Client fails gracefully when daemon not running
    Given no daemon is running (socket does not exist)
    When VarlinkClient::connect("/run/netfyr/netfyr.sock") is called
    Then the connection returns Err

  Scenario: SubmitPolicies sends policies and receives report
    Given a connected VarlinkClient
    And 2 valid static policies
    When submit_policies is called
    Then the daemon receives both policies
    And an ApplyReport is returned with succeeded/failed/skipped counts

  Scenario: SubmitPolicies with invalid policy returns error
    Given a connected VarlinkClient
    And a policy with factory type "unknown_factory"
    When submit_policies is called
    Then an InvalidPolicy error is returned with a reason string

  Scenario: Query returns entity states
    Given a connected VarlinkClient
    When query(Some(Selector { type: "ethernet" })) is called
    Then a list of State objects is returned
    And each has entity_type, selector, and fields

  Scenario: Query with selector filters results
    Given a connected VarlinkClient
    And the system has interfaces eth0 and eth1
    When query(Some(Selector { name: "eth0" })) is called
    Then only eth0 is returned

  Scenario: DryRun returns diff without applying
    Given a connected VarlinkClient
    And policies that would change eth0 mtu from 1500 to 9000
    When dry_run is called
    Then a StateDiff is returned with a Modify operation for eth0
    And the system mtu is still 1500

  Scenario: GetShowInfo returns system overview
    Given a connected VarlinkClient
    And the daemon has been running for 60 seconds with 3 policies
    And the system has interfaces eth0, eth1, and lo
    And eth0 has a DHCP factory in running state with a lease
    When get_show_info is called
    Then the ShowInfo has daemon.status = "running"
    And daemon.uptime_seconds >= 60
    And interfaces has 3 elements
    And eth0's entry has a policies array and a dhcp object
    And lo's entry has no policies or dhcp

  Scenario: GetStatus returns daemon status
    Given a connected VarlinkClient
    And the daemon has been running for 60 seconds with 2 active policies and 1 DHCP factory
    When get_status is called
    Then a DaemonStatus is returned with uptime_seconds >= 60
    And active_policies = 2
    And running_factories has 1 element with factory_type, interface_name, and state

  Scenario: GetHistory returns filtered journal entries
    Given a connected VarlinkClient
    And the journal has 10 entries with various triggers
    When get_history(count: 5, trigger: "apply") is called
    Then at most 5 entries are returned
    And each entry has trigger type matching "apply"

  Scenario: GetJournalEntry returns a single entry
    Given a connected VarlinkClient
    And the journal has entry seq=10
    When get_journal_entry(seq: 10) is called
    Then the response contains the full journal entry as JSON
    And the entry has seq, timestamp, trigger, and outcome fields

  Scenario: GetJournalEntry for nonexistent seq returns EntryNotFound
    Given a connected VarlinkClient
    When get_journal_entry(seq: 9999) is called
    Then an EntryNotFound error is returned

  Scenario: Revert applies changes from a previous state
    Given a connected VarlinkClient
    And journal entry seq=5 contains a state snapshot
    When revert(target_seq: 5, dry_run: false) is called
    Then the system state is restored to match the seq=5 snapshot
    And an ApplyReport is returned with the results
    And a new journal entry with trigger "revert" is recorded

  Scenario: Revert dry-run previews without applying
    Given a connected VarlinkClient
    And journal entry seq=5 contains a state snapshot
    When revert(target_seq: 5, dry_run: true) is called
    Then an ApplyReport is returned showing what would change
    And the system state is not modified

  Scenario: Non-root client can call read-only methods
    Given a VarlinkClient connected as a non-root user (uid != 0)
    When query(), get_status(), get_history(), get_journal_entry(), dry_run(), or get_show_info() is called
    Then the call succeeds without error

  Scenario: Non-root client cannot call write methods
    Given a VarlinkClient connected as a non-root user (uid != 0)
    When submit_policies() is called
    Then a PermissionDenied error is returned

  Scenario: Non-root client cannot revert with dry_run=false
    Given a VarlinkClient connected as a non-root user (uid != 0)
    When revert(target_seq: 5, dry_run: false) is called
    Then a PermissionDenied error is returned

  Scenario: Non-root client can revert with dry_run=true
    Given a VarlinkClient connected as a non-root user (uid != 0)
    When revert(target_seq: 5, dry_run: true) is called
    Then the call succeeds without error

  Scenario: Type conversion roundtrip
    Given a netfyr-policy Policy object
    When converted to varlink::Policy and back
    Then the resulting Policy is identical to the original

  Scenario: ApplyReport conversion preserves all fields
    Given an ApplyReport with 2 succeeded, 1 failed, 0 skipped, and 1 conflict
    When converted to varlink::ApplyReport
    Then succeeded=2, failed=1, skipped=0
    And the conflict entry preserves entity, field, policies, and values

Feature: Integration tests for Varlink API (shell scripts)
  Scenario: Full round-trip in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair and the daemon started inside the namespace
    When `netfyr apply policy.yaml` is run with a static policy setting mtu=1400
    Then `netfyr query -s name=veth-test0` shows mtu=1400
    And `ip link show veth-test0` confirms mtu 1400

  Scenario: Replace-all semantics via Varlink
    Given the daemon is running in a namespace with policy A (mtu=1400)
    When `netfyr apply policy-b.yaml` is run with policy B (mtu=1300)
    Then `ip link show veth-test0` shows mtu 1300
```
