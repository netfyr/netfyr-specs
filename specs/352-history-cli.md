# SPEC-352: History CLI and Varlink API

## What

Add a `netfyr history` CLI subcommand that displays journal entries recorded by the journal infrastructure (SPEC-351). The command supports filtering by time, trigger type, and entity, and outputs in text, JSON, or YAML formats. In daemon mode, the command delegates to new Varlink API methods.

## Why

The journal (SPEC-351) records state changes but provides no user-facing way to inspect them beyond manually reading NDJSON files. `netfyr history` gives operators a structured, filterable view of what happened, when, and why -- essential for incident investigation, change auditing, and understanding system behavior over time.

## User interaction

```bash
# List the last 20 changes (default)
netfyr history

# List the last 50 changes
netfyr history -n 50

# Show changes from the last hour
netfyr history --since 1h

# Filter by trigger type
netfyr history --trigger external
netfyr history --trigger apply
netfyr history --trigger dhcp

# Filter by entity
netfyr history -s name=eth0

# Show full details for a specific entry
netfyr history --show 142

# Show the most recent entry
netfyr history --show -1

# Show the third-to-last entry
netfyr history --show -3

# Show full timestamps instead of relative
netfyr history --absolute-timestamps

# JSON output (for piping to jq)
netfyr history -o json

# Combine filters
netfyr history -s name=eth0 --since 7d --trigger apply -o json
```

### Output formats

#### Text list (default)

```
SEQ  TIMESTAMP        TRIGGER               ENTITIES        CHANGES
142  30 min ago       apply (eth0-static)   eth0            mtu 1500→9000
141  45 min ago       dhcp-acquire          eth0            +10.0.1.50/24
140  50 min ago       external              eth1            mtu 1400→1500
139  1h ago           daemon-startup        +eth0, +eth1    +eth0, +eth1
138  1h ago           apply (eth0-st…, +1)  eth0            FAIL(1) mtu 1400→9000, +10.0.1.50/24
──── daemon restart ────
137  yesterday 12:30  external              eth0, sys:dns   +192.168.1.100/24, +ns 8.8.8.8
136  yesterday 12:28  external              eth0            mtu 1400→1500, +10.0.1.51/24
135  yesterday 12:27  external              eth0            +10.0.1.50/24, +3 routes
134  yesterday 12:25  external              eth0            -10.0.1.99/24
133  yesterday 12:22  external              eth0            +10.0.1.51/24 (+2 addrs)
132  yesterday 12:20  external              eth0            +10.0.1.50/24
131  yesterday 12:15  daemon-startup        eth0            -10.0.1.99/24, -3 routes
```

**Relative timestamps**: entries from today show relative durations (`2 min ago`, `1h ago`), yesterday's entries show `yesterday HH:MM`, and older entries show the full date (`2026-04-18 14:30`).

**Daemon-startup separators**: a `──── daemon restart ────` line is inserted after each entry whose trigger is `daemon-startup`, visually separating daemon lifecycle sessions. The separator appears between the daemon-startup row and the row above it (which belongs to the previous session).

**Dynamic column widths**: each column width is computed as `max(header_width, widest_value)`, capped at a per-column maximum. Values exceeding the cap are truncated with `…`. The CHANGES column (rightmost) has no maximum and uses all remaining terminal width. See the Text formatting section for max width values. Columns are separated by two spaces for readability.

There is no OUTCOME column in the list view. The outcome is fully determined by the trigger: `ExternalChange` always produces `Observed`, and all other triggers produce `Applied`. When an apply has failures, the CHANGES column is prefixed with `FAIL(N)` where N is the number of failed field changes: e.g., `FAIL(1) mtu 1400→9000`. This tells the operator at a glance how many changes failed without needing `--show`. The detail view (`--show`) shows per-field outcome annotations and the full outcome breakdown.

The CHANGES column is placed last so it can use all remaining terminal width. When the line would exceed the terminal width (or 120 characters if stdout is not a TTY), the CHANGES value is truncated with `…`. Full details are available via `--show <seq>`.

#### Text detail (`--show <seq>`)

The `<seq>` argument accepts a positive sequence number or a negative offset from the end: `-1` is the most recent entry, `-2` is the second-to-last, etc.

```
Entry #142 at 2026-04-20 14:30:00 UTC
Trigger: policy-apply (source: /etc/netfyr/policies/)
Active policies:
  - eth0-config (static, priority 100)
  - eth0-dhcp (dhcpv4, priority 100)
Diff:
  ~ ethernet eth0
      -mtu: 1500
      +mtu: 9000
Outcome: applied (1 succeeded, 0 failed, 0 skipped)
State after:
- type: ethernet
  name: eth0
  mtu: 9000
  ipv4:
    addresses:
      - 10.0.1.50/24
  ipv6:
    addresses:
      - fe80::1/64
  carrier: true
```

The "State after" section uses exactly the same YAML format as `netfyr query` output (see SPEC-302): a YAML sequence where each element has `type`, selector properties, and configuration fields at the top level. This means the same serialization code used for `netfyr query` must be reused for the state-after section of `--show`.

The diff section uses unified-diff style (see SPEC-203 for the full format definition):
- Scalar field changes show separate red (`-old`) and green (`+new`) lines.
- Protocol sub-object changes (`ipv4`, `ipv6`) show a sub-object header line (e.g., `ipv4:`) followed by indented sub-field changes. List field changes (e.g., `ipv4.addresses`, `ipv4.routes`) show a field-name header followed by per-element `+`/`-` lines. Only changed elements are shown; unchanged elements are omitted. Route elements use the format `destination metric N` (omitting metric when 0).

**Per-field outcome annotations**: when the entry has an `Applied` outcome, each field change in the diff is annotated with its individual result. Annotations are right-aligned after the field value, enclosed in brackets. The rules for which annotations are shown:
- `[failed]` and `[skipped]` are always shown.
- `[applied]` is shown only when the entry has mixed outcomes (i.e., at least one failed or skipped field), so the reader can distinguish applied fields from skipped ones.
- When all fields succeeded, no annotations are shown (the `Outcome:` line is sufficient).
- `Observed` entries (external changes) have no per-field outcomes and are never annotated.

When color is enabled: `[failed]` is red, `[skipped]` is yellow, `[applied]` is green.

Example with all fields succeeded (no annotations):
```
Diff:
  ~ ethernet eth0
      -mtu: 1500
      +mtu: 9000
Outcome: applied (1 succeeded, 0 failed, 0 skipped)
```

Example with mixed outcomes:
```
Diff:
  ~ ethernet enp7s0
      ipv4:
        dns_servers:
          +192.168.122.1              [skipped]
        routes:
          +0.0.0.0/0                  [failed]
      -mtu: 1492                      [skipped]
Outcome: applied (0 succeeded, 1 failed, 2 skipped)
```

Example with list field changes:
```
Diff:
  ~ ethernet enp7s0
      ipv4:
        addresses:
          +172.25.14.22/32
        routes:
          +172.25.14.22/32 metric 0
```

#### JSON output (`-o json`)

Each entry is output as a JSON object (same format as the NDJSON journal file). When listing multiple entries, they are output as a JSON array.

## Implementation details

- Crate: `netfyr-cli` (CLI command), `netfyr-varlink` (Varlink API additions), `netfyr-daemon` (Varlink handler)
- Files:
  - `crates/netfyr-cli/src/main.rs` -- add `History` to the `Commands` enum
  - `crates/netfyr-cli/src/history.rs` -- (new) history command implementation
  - `crates/netfyr-varlink/src/io.netfyr.varlink` -- add `GetHistory` and `GetJournalEntry` methods
  - `crates/netfyr-daemon/src/server.rs` -- handle new Varlink methods
- Dependencies (external crates): none beyond what SPEC-351 already adds

### CLI arguments

```rust
#[derive(Args)]
struct HistoryArgs {
    /// Number of entries to show (most recent first). Default: 20.
    #[arg(long, short = 'n', default_value = "20")]
    count: usize,

    /// Show entries since this time. Accepts relative durations (1h, 30m, 7d)
    /// or ISO 8601 timestamps.
    #[arg(long)]
    since: Option<String>,

    /// Filter by trigger type: "apply", "dhcp", "external", "startup", "revert".
    #[arg(long)]
    trigger: Option<String>,

    /// Filter by entity name (shows only entries that touched this entity).
    #[arg(long, short = 's', value_parser = parse_selector)]
    selector: Vec<(String, String)>,

    /// Show full detail for a single entry by sequence ID.
    /// Positive values are absolute sequence numbers.
    /// Negative values count from the end: -1 is the most recent entry.
    #[arg(long, allow_hyphen_values = true)]
    show: Option<i64>,

    /// Output format: "text" (default), "json".
    #[arg(long, short = 'o', default_value = "text")]
    output: OutputFormat,

    /// Show full timestamps (YYYY-MM-DD HH:MM:SS) instead of relative/abbreviated.
    #[arg(long)]
    absolute_timestamps: bool,
}
```

### Dual-mode operation

The history command follows the same daemon-detection pattern as `apply` and `query`:

1. Read `NETFYR_SOCKET_PATH` env var (default `/run/netfyr/netfyr.sock`).
2. Attempt connection.
3. If connected: delegate to Varlink (`GetHistory` or `GetJournalEntry`).
4. If not connected: read journal files directly via `Journal::open_default()`.

In daemon-free mode, the CLI reads journal files directly using the `Journal` struct from `netfyr-journal`. This works because the journal is just NDJSON files on disk. The read path must acquire a `fcntl` advisory read lock (`F_RDLCK`) on `current.ndjson` before reading, as specified in SPEC-351, to avoid observing a partially-written entry or reading mid-rotation.

### Duration parsing

The `--since` flag accepts:
- Relative durations: `30s`, `5m`, `1h`, `7d` (seconds, minutes, hours, days)
- ISO 8601 timestamps: `2026-04-20T14:00:00Z`

Implement a `parse_duration` function in the history module that handles both formats.

### Filtering logic

Filters are applied after reading entries:
1. `--since`: compare entry timestamp against the computed cutoff time.
2. `--trigger`: match the trigger variant name (case-insensitive, partial match: "apply" matches "policy_apply").
3. `--selector name=X`: check if any entity in the diff operations matches the selector.
4. `--count`: limit the number of results returned (applied last).

Filters combine with AND logic.

### Text formatting

#### Dynamic column widths

The list format uses dynamically computed column widths. For each column, the width is `max(header_width, widest_value_in_column)`, capped at a per-column maximum. Values exceeding the cap are truncated with `…` (Unicode ellipsis). The CHANGES column is always last and has no maximum — it uses all remaining terminal width.

Column order and maximum widths:

| Column    | Max width | Notes |
|-----------|-----------|-------|
| SEQ       | 7         | Enough for 7-digit sequence numbers |
| TIMESTAMP | 20        | Enough for `yesterday HH:MM` and relative durations |
| TRIGGER   | 24        | Enough for `apply (policy-name)` without truncation in most cases |
| ENTITIES  | 24        | Enough for one max-length interface name (15) + lifecycle prefix + `(+N more)` |
| CHANGES   | unlimited | Uses all remaining terminal width |

Columns are separated by two spaces. When the CHANGES value would exceed the terminal width (or 120 characters if stdout is not a TTY), it is truncated with `…`.

#### TRIGGER column

The TRIGGER column shows a human-readable label for what caused the change, with context where useful:

| Trigger variant | Display format | Examples |
|---|---|---|
| `PolicyApply` | `apply (<policy>)` | `apply (eth0-static)`, `apply (eth0-static, +2)` |
| `DhcpEvent` | `dhcp-acquire`, `dhcp-renew`, `dhcp-expire` | `dhcp-acquire` |
| `ExternalChange` | `external` | `external` |
| `DaemonStartup` | `daemon-startup` | `daemon-startup` |
| `Revert` | `revert (<seq>)` | `revert (42)` |

For `apply`, the parenthesized value shows the first policy name from `active_policies`. If multiple policies were applied, append `+N`: `apply (eth0-static, +2)`. The policy name is always used — never the source path or `"daemon"`, since the user cares about what was applied, not how it was submitted.

For DHCP events, the `event_kind` field (`lease_acquired`, `lease_renewed`, `lease_expired`) maps directly to `dhcp-acquire`, `dhcp-renew`, `dhcp-expire`.

For `revert`, the parenthesized value is the target sequence number being reverted to.

When the trigger text exceeds the column's max width (24 chars), it is truncated with `…`.

#### Timestamps

By default, timestamps use relative or abbreviated formats depending on age:
- **Today**: relative duration — `2 min ago`, `30 min ago`, `1h ago`, `5h ago`.
- **Yesterday**: `yesterday HH:MM` (24-hour format).
- **Older**: full date — `2026-04-18 14:30`.

When `--absolute-timestamps` is passed, all list-view timestamps use the full format `YYYY-MM-DD HH:MM:SS` instead.

The `--show` detail view always uses the full ISO 8601 timestamp (`2026-04-20 14:30:00 UTC`) regardless of the flag.

#### ENTITIES column

The ENTITIES column shows which entities were affected by the change. Entity names are prefixed with lifecycle indicators:
- `+entity` — entity was created (Add operation in the diff).
- `-entity` — entity was removed (Remove operation in the diff).
- `entity` (no prefix) — entity was modified.

System-wide resources (not network interfaces) use the `sys:` prefix to avoid ambiguity with interface names: `sys:dns`, `sys:hostname`, `sys:ntp`. Interface names are shown bare.

When the entity list exceeds the column width, it is capped with a count suffix:
- **1–3 entities**: show all.
- **4–6 entities**: show the first 2, then `(+N more)`.
- **7+ entities**: show counts by operation — `+4, ~2, -1 entities`.

When capping, prioritize entities with lifecycle events (created/removed) over modifications, and entities with the largest change sets.

#### CHANGES column

The CHANGES column shows a compact summary of what changed, using actual values instead of opaque counts.

**Scalar field changes** use `old→new` notation: `mtu 1500→9000`, `state up→down`. New fields show just the value prefixed with `+`: `+mtu: 1500`. Removed fields show `-field`.

**Address changes** show actual addresses inline, with `+`/`-` prefixes:
- 1–2 addresses changed: show all by value — `+192.168.1.100/24`, `-10.0.0.42/24`.
- 3–8 addresses changed: show the first 2 by value, count the rest — `+192.168.1.100/24 +10.0.0.50/24 (+3 addrs), -10.0.0.42/24 (-2 addrs)`.
- 9+ addresses changed: show only counts — `+10 addrs, -10 addrs`.

When selecting which addresses to show by value, prioritize non-link-local addresses over `fe80::`/`169.254.` addresses.

**Route changes** always show the default route by value when it changes: `+dflt via 10.0.0.1`, `-dflt via 192.168.1.1`. Non-default routes use counts: `+3 routes`, `-1 route`. The default route is always shown regardless of the address cap.

**DNS changes** show nameserver values with the `ns` shorthand: `+ns 8.8.8.8`, `-ns 10.0.0.1`. Search domain changes use scalar notation: `search example.com→corp.local`.

**Entity-level operations**: `+entity` (new entity created), `-entity` (entity removed).

When color is enabled (see SPEC-301 for the global `--color` flag), added values are green, removed values are red, and changed scalars are yellow. Colors reinforce but never replace the textual indicators — the output is unambiguous without color.

#### Daemon-startup separators

A visual separator `──── daemon restart ────` is inserted between daemon lifecycle sessions. The separator appears between a `daemon-startup` entry and the entry above it (which belongs to the previous session). No separator is shown above the oldest visible entry.

The detail format (`--show`) renders the full `JournalEntry` in a human-readable layout matching the format shown in the User Interaction section. The diff section uses unified-diff style as defined in SPEC-203: scalar fields show `-old` / `+new` line pairs; list fields show a header followed by per-element `+`/`-` lines (unchanged elements omitted). When color is enabled, the entire `+` line is green and the entire `-` line is red (not just the `+`/`-` prefix character — the field name and value are colored too).

The "State after" section must use exactly the same YAML serialization as `netfyr query` (SPEC-302): a YAML block-style sequence where each element has `type`, selector properties, and configuration fields at the top level. Addresses and routes appear under `ipv4:` / `ipv6:` sub-objects. Lists (addresses, routes) use YAML block sequences, never JSON-style inline arrays or objects. The implementation must reuse the same serialization code path as `netfyr query` to guarantee format consistency.

### Varlink API additions

```varlink
method GetHistory(count: ?int, since: ?string, trigger: ?string, selector_name: ?string) -> (entries: []JournalEntry)
method GetJournalEntry(seq: int) -> (entry: ?JournalEntry)

type JournalEntry (
    seq: int,
    timestamp: string,
    trigger: Trigger,
    active_policies: []PolicySummary,
    diff: DiffSummary,
    state_after: []StateSummary,
    outcome: ApplyOutcome
)

type Trigger (
    type: string,
    source: ?string,
    policy_name: ?string,
    event_kind: ?string,
    changed_entities: ?[]string,
    target_seq: ?int
)

type PolicySummary (
    name: string,
    factory_type: string,
    priority: int
)

type DiffSummary (
    operations: []DiffOpSummary
)

type DiffOpSummary (
    kind: string,
    entity_type: string,
    entity_name: string,
    field_changes: []FieldChangeSummary
)

type FieldChangeSummary (
    field_name: string,
    change_kind: string,
    current: ?string,
    desired: ?string,
    outcome: ?string
)

type StateSummary (
    entity_type: string,
    selector_name: string,
    fields: object
)

type ApplyOutcome (
    kind: string,
    succeeded: ?int,
    failed: ?int,
    skipped: ?int
)
```

## Depends on

- SPEC-010 (daemon test harness)
- SPEC-351 (journal infrastructure -- provides `Journal`, `JournalEntry`, and file I/O)
- SPEC-302 (CLI query -- follows the same CLI patterns: clap args, output formats, daemon detection)
- SPEC-404 (Varlink API -- extends the existing Varlink interface with new methods)

## Integration test infrastructure

Daemon-mode tests use the SPEC-010 harness (`require_binaries`, `daemon_test_setup`, `setup_journal`, `start_daemon`, `stop_daemon`, `restart_daemon`, etc.) from `tests/helpers.sh`.

Shell test script rules (from SPEC-001):
- **Naming**: `352-description.sh` -- the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure.
- **Binary path**: resolved via `require_binaries` from SPEC-010 harness.

#### 18. History lists journal entries (`352-history-list.sh`)
Verifies `netfyr history` shows recorded entries with proper formatting:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Apply policy A (named `veth-e2e0-a`) setting mtu=1400 and ipv4 address `10.99.0.1/24` on `veth-e2e0`.
4. Apply policy B (named `veth-e2e0-b`) setting mtu=1300 on `veth-e2e0`.
5. Run `netfyr history -n 5`.
6. Verify the output contains 2 entries in reverse chronological order (most recent first).
7. Verify each row shows SEQ, TIMESTAMP, TRIGGER, ENTITIES, and CHANGES columns (no OUTCOME column).
8. Verify the CHANGES column for the second apply shows `mtu 1400→1300` (scalar change with old→new values) and the address removal by value.
9. Verify the TIMESTAMP column uses relative format (entries are recent, so should show durations like "N min ago").
10. Verify column widths are dynamically sized — the SEQ column should not be wider than the header when values are single-digit.
11. Verify the TRIGGER column shows `apply (veth-e2e0-b)` for the most recent entry (policy name in parentheses).
12. Verify the ENTITIES column shows `veth-e2e0` without a `+` or `-` prefix (entity was modified, not created or removed).
13. Run `netfyr history --absolute-timestamps -n 5`.
14. Verify the TIMESTAMP column shows full `YYYY-MM-DD HH:MM:SS` format instead of relative durations.

#### 19. History show detail (`352-history-show.sh`)
Verifies `netfyr history --show` displays full entry detail:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Apply a policy setting mtu=1400 on `veth-e2e0`.
4. Run `netfyr history --show 1`.
5. Verify the output shows the trigger type.
6. Verify the output shows the diff (mtu change).
7. Verify the output shows the outcome.
8. Verify the "State after" section uses the same YAML format as `netfyr query`:
   - Contains `- type: ethernet` (YAML sequence element with type field).
   - Contains `  name: veth-e2e0`.
   - Contains `  mtu: 1400`.
   - Addresses (if present) appear under `ipv4:` / `ipv6:` sub-objects as YAML block sequences (`- addr` per line), not JSON arrays.
   - Does NOT contain JSON-style inline arrays like `["..."]` or inline objects like `{"..."}`.

#### 19b. History show state-after format matches query (`352-history-state-format.sh`)
Verifies that `netfyr history --show` state-after section matches `netfyr query` YAML output:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Add address `10.99.0.1/24` to `veth-e2e0`.
3. Set `NETFYR_JOURNAL_DIR` to a temp directory.
4. Apply a policy setting mtu=1400 and ipv4.addresses=`["10.99.0.1/24"]` on `veth-e2e0`.
5. Run `netfyr query -s name=veth-e2e0` and capture the YAML output.
6. Run `netfyr history --show 1` and extract the "State after" section (everything after the `State after:` line).
7. Verify the state-after YAML structure matches the query output: same field names, same block-style formatting for lists, same field ordering. Addresses and routes appear under `ipv4:` / `ipv6:` sub-objects.
8. Specifically verify addresses appear under `ipv4:` as `- 10.99.0.1/24` (block sequence), not `["10.99.0.1/24"]` (JSON array).

#### 20. History JSON output (`352-history-json.sh`)
Verifies `netfyr history -o json` produces valid JSON:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Apply two policies sequentially.
4. Run `netfyr history -n 5 -o json`.
5. Pipe the output through `jq` to validate it is a JSON array.
6. Verify the array has 2 elements.
7. Verify each element has `seq`, `timestamp`, `trigger`, and `outcome` fields.

#### 21. History filter by entity (`352-history-filter.sh`)
Verifies `netfyr history` filtering works:
1. Create two veth pairs: `veth-a0`/`veth-a1` and `veth-b0`/`veth-b1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Apply a policy for `veth-a0` (mtu=1400).
4. Apply a policy for `veth-b0` (mtu=1300).
5. Run `netfyr history -s name=veth-a0`.
6. Verify only the entry for `veth-a0` is shown.

#### 26b. Daemon-startup separator in history (`352-history-separator.sh`)
Verifies that `netfyr history` shows visual separators between daemon lifecycle sessions:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Start the daemon.
4. Apply a policy setting mtu=1400 on `veth-e2e0`.
5. Kill the daemon and restart it with the same policy directory.
6. Wait for daemon socket.
7. Apply a policy setting mtu=1300 on `veth-e2e0`.
8. Run `netfyr history -n 10`.
9. Verify the output contains a `──── daemon restart ────` separator line between the entries from the two daemon sessions.
10. Verify the separator appears between the daemon-startup entry and the entry above it.
11. Verify the TRIGGER column shows `daemon-startup` for the daemon-startup entry.

#### 54. History shows DHCP address in CHANGES column (`352-history-dhcp-address.sh`)
Verifies that `netfyr history` shows the DHCP-acquired address by value in the CHANGES column:
1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Set up DHCP topology with dnsmasq serving `10.99.1.100-10.99.1.200` on `veth-dhcp1`.
3. Set `NETFYR_JOURNAL_DIR` to a temp directory.
4. Start the daemon.
5. Apply a DHCP policy for `veth-dhcp0`.
6. Wait for the DHCP address to appear on `veth-dhcp0`.
7. Run `netfyr history -n 5`.
8. Verify the CHANGES column for the DHCP entry shows the acquired address by value (e.g., `+10.99.1.X/24`), not just a count.

#### 56. History shows routes in CHANGES column (`352-history-route-in-changes.sh`)
Verifies that route changes appear correctly in the history CHANGES column:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_JOURNAL_DIR` to a temp directory.
3. Start the daemon.
4. Apply a static policy for `veth-e2e0` with routes (e.g., `10.99.0.0/24`).
5. Run `netfyr history -n 5`.
6. Verify the CHANGES column shows route information (e.g., `+1 route` or the route value).

#### 57. History show route with gateway (`352-history-show-route-gateway.sh`)
Verifies that `netfyr history --show` displays route changes with gateway information:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Add address `10.99.0.1/24` to `veth-e2e0` (needed for gateway reachability).
3. Set `NETFYR_JOURNAL_DIR` to a temp directory.
4. Start the daemon.
5. Apply a static policy for `veth-e2e0` with a route including a gateway (e.g., `10.99.0.0/24 via 10.99.0.254`).
6. Run `netfyr history --show 1`.
7. Verify the diff section shows the route with its gateway (e.g., `+10.99.0.0/24 via 10.99.0.254`).

## Verification
Run `cargo test` to verify unit tests pass. Run `make integration-test SPEC=352` to execute the history integration test scripts. All tests must pass.

## Acceptance criteria

```gherkin
Feature: History list command
  Scenario: List recent journal entries
    Given a journal with 30 entries
    When `netfyr history` is run
    Then the output shows the 20 most recent entries in reverse chronological order
    And each row shows SEQ, TIMESTAMP, TRIGGER, ENTITIES, and CHANGES

  Scenario: Limit entry count
    Given a journal with 30 entries
    When `netfyr history -n 5` is run
    Then exactly 5 entries are shown

  Scenario: Filter by time
    Given journal entries from 2 hours ago, 30 minutes ago, and 5 minutes ago
    When `netfyr history --since 1h` is run
    Then only the entries from 30m and 5m ago are shown

  Scenario: Filter by trigger type
    Given journal entries with triggers: policy_apply, dhcp_event, external_change
    When `netfyr history --trigger external` is run
    Then only the external_change entry is shown

  Scenario: Filter by entity name
    Given journal entries affecting eth0 and eth1
    When `netfyr history -s name=eth0` is run
    Then only entries that include eth0 in their diff are shown

  Scenario: Combine filters
    Given multiple journal entries
    When `netfyr history -s name=eth0 --trigger apply --since 1h` is run
    Then only entries matching all three filters are shown

Feature: Dynamic column widths
  Scenario: Column widths adapt to content
    Given a journal with entries where SEQ values are 1-9 (single digit)
    And entity names are all "eth0" (4 chars)
    When `netfyr history` is run
    Then the SEQ column is 3 characters wide (matching header width)
    And the ENTITIES column is 8 characters wide (matching header width)
    And columns are not padded to their maximum width

  Scenario: Column widths respect maximum caps
    Given a journal entry with 10 entities whose names total over 30 characters
    When `netfyr history` is run
    Then the ENTITIES column does not exceed 24 characters
    And the overflowing entity list is truncated with "…"

  Scenario: CHANGES column uses remaining terminal width
    Given a journal entry with a long CHANGES value
    When `netfyr history` is run on a 120-column terminal
    Then the CHANGES column extends to fill the remaining terminal width
    And values exceeding the available width are truncated with "…"

Feature: Relative timestamps
  Scenario: Entries from today show relative durations
    Given a journal entry from 5 minutes ago and one from 2 hours ago
    When `netfyr history` is run
    Then the recent entry shows "5 min ago"
    And the older entry shows "2h ago"

  Scenario: Entries from yesterday show abbreviated date
    Given a journal entry from yesterday at 15:26
    When `netfyr history` is run
    Then the entry shows "yesterday 15:26"

  Scenario: Older entries show full date
    Given a journal entry from 3 days ago at 14:30
    When `netfyr history` is run
    Then the entry shows the date in "YYYY-MM-DD HH:MM" format

  Scenario: Detail view always shows full timestamp
    Given a journal entry from 5 minutes ago
    When `netfyr history --show <seq>` is run
    Then the timestamp is shown in full ISO 8601 format with UTC suffix

  Scenario: Absolute timestamps flag overrides relative format
    Given a journal entry from 5 minutes ago
    When `netfyr history --absolute-timestamps` is run
    Then the TIMESTAMP column shows "YYYY-MM-DD HH:MM:SS" (full format, not "5 min ago")

Feature: CHANGES column inline values
  Scenario: Scalar change shows old and new values
    Given a journal entry where mtu changed from 1500 to 9000 on eth0
    When `netfyr history` is run
    Then the CHANGES column shows "mtu 1500→9000"

  Scenario: Single address addition shows actual value
    Given a journal entry where address 192.168.1.100/24 was added
    When `netfyr history` is run
    Then the CHANGES column shows "+192.168.1.100/24"

  Scenario: Two address changes show both values
    Given a journal entry where 10.0.0.50/24 was added and 10.0.0.42/24 was removed
    When `netfyr history` is run
    Then the CHANGES column shows "+10.0.0.50/24, -10.0.0.42/24"

  Scenario: Many address changes cap at two shown values
    Given a journal entry where 5 addresses were added and 3 removed
    When `netfyr history` is run
    Then the CHANGES column shows the first 2 added addresses by value
    And shows "(+3 addrs)" for the remaining additions
    And shows the first removed address by value
    And shows "(-2 addrs)" for the remaining removals

  Scenario: Very many address changes show only counts
    Given a journal entry where 10 addresses were added and 10 removed
    When `netfyr history` is run
    Then the CHANGES column shows "+10 addrs, -10 addrs"

  Scenario: Default route change always shown by value
    Given a journal entry where the default route changed and 5 other routes were added
    When `netfyr history` is run
    Then the CHANGES column shows "+dflt via 10.0.0.1" (the default route by value)
    And shows "+5 routes" for the non-default routes

  Scenario: Non-default route changes show counts only
    Given a journal entry where 3 non-default routes were added
    When `netfyr history` is run
    Then the CHANGES column shows "+3 routes"

  Scenario: Address priority prefers non-link-local
    Given a journal entry where fe80::1/64 and 192.168.1.100/24 were both added
    When `netfyr history` is run
    Then the CHANGES column shows 192.168.1.100/24 (non-link-local is shown first)

  Scenario: DNS nameserver changes show ns shorthand
    Given a journal entry where ipv4 nameserver 8.8.8.8 was added on sys:dns
    When `netfyr history` is run
    Then the CHANGES column shows "+ns 8.8.8.8"

  Scenario: DNS search domain change shows scalar notation
    Given a journal entry where the search domain changed from example.com to corp.local
    When `netfyr history` is run
    Then the CHANGES column shows "search example.com→corp.local"

Feature: ENTITIES column formatting
  Scenario: Created entity shows + prefix
    Given a journal entry with a diff Add operation for ethernet eth0
    When `netfyr history` is run
    Then the ENTITIES column shows "+eth0"

  Scenario: Removed entity shows - prefix
    Given a journal entry with a diff Remove operation for vlan bond0.200
    When `netfyr history` is run
    Then the ENTITIES column shows "-bond0.200"

  Scenario: Modified entity shows no prefix
    Given a journal entry with a diff Modify operation for ethernet eth0
    When `netfyr history` is run
    Then the ENTITIES column shows "eth0" (no prefix)

  Scenario: System entity uses sys: prefix
    Given a journal entry affecting dns/global
    When `netfyr history` is run
    Then the ENTITIES column shows "sys:dns"

  Scenario: Mixed interface and system entities
    Given a journal entry affecting ethernet eth0 and dns/global
    When `netfyr history` is run
    Then the ENTITIES column shows "eth0, sys:dns"

  Scenario: Many entities are capped
    Given a journal entry affecting 6 entities
    When `netfyr history` is run
    Then the ENTITIES column shows the first 2 entities and "(+4 more)"

Feature: FAIL prefix in list view
  Scenario: Failed apply shows FAIL(N) prefix with failure count
    Given a journal entry where 3 field changes were attempted: 1 failed, 2 skipped
    When `netfyr history` is run
    Then the CHANGES column is prefixed with "FAIL(1)"

  Scenario: Multiple failures show correct count
    Given a journal entry where 5 field changes were attempted: 3 failed, 2 applied
    When `netfyr history` is run
    Then the CHANGES column is prefixed with "FAIL(3)"

  Scenario: Successful apply has no FAIL prefix
    Given a journal entry where all field changes succeeded
    When `netfyr history` is run
    Then the CHANGES column has no FAIL prefix

  Scenario: External change has no FAIL prefix
    Given a journal entry with trigger ExternalChange
    When `netfyr history` is run
    Then the CHANGES column has no FAIL prefix

Feature: Daemon-startup separators
  Scenario: Separator between daemon sessions
    Given journal entries: seq=5 (policy-apply), seq=4 (daemon-startup), seq=3 (external)
    When `netfyr history` is run
    Then a "──── daemon restart ────" separator appears between seq=5 and seq=3
    And the separator is placed after the daemon-startup entry (between it and the previous session)

  Scenario: No separator above oldest visible entry
    Given a journal with 3 entries where seq=1 is daemon-startup
    When `netfyr history` is run
    Then no separator appears below seq=1 (nothing older to separate from)

Feature: History detail command
  Scenario: Show full detail for an entry
    Given a journal with entry seq=42
    When `netfyr history --show 42` is run
    Then the output shows the full entry including trigger details, active policies, diff, outcome, and state snapshot
    And the "State after" section uses the same YAML format as `netfyr query` output (SPEC-302)

  Scenario: State-after format matches query output
    Given a journal entry for ethernet eth0 with mtu=9000, ipv4.addresses=["10.0.1.50/24"], carrier=true
    When `netfyr history --show <seq>` is run
    Then the "State after" section contains "- type: ethernet"
    And it contains "  name: eth0"
    And it contains "  mtu: 9000"
    And addresses appear under "ipv4:" / "ipv6:" sub-objects as YAML block sequences (one "- addr" per line), not JSON arrays
    And routes appear under "ipv4:" / "ipv6:" sub-objects as YAML block sequences with destination/gateway/metric fields, not JSON objects

  Scenario: Detail diff shows scalar change as unified-diff lines
    Given a journal entry where mtu changed from 1500 to 9000 on ethernet eth0
    When `netfyr history --show <seq>` is run
    Then the diff section contains a line "      -mtu: 1500"
    And the diff section contains a line "      +mtu: 9000"

  Scenario: Detail diff colors entire lines, not just the prefix
    Given a journal entry where mtu changed from 1500 to 9000 on ethernet eth0
    When `netfyr history --show <seq> --color always` is run
    Then the "-mtu: 1500" line is entirely red (ANSI red wraps the full line including field name and value)
    And the "+mtu: 9000" line is entirely green (ANSI green wraps the full line including field name and value)
    And the color does not apply only to the "+" or "-" character

  Scenario: Detail diff shows list field additions as per-element lines
    Given a journal entry where ipv4 address 172.25.14.22/32 was added to ethernet enp7s0
    When `netfyr history --show <seq>` is run
    Then the diff section contains a line "      ipv4:"
    And the diff section contains a line "        addresses:"
    And the diff section contains a line "          +172.25.14.22/32"
    And unchanged addresses are not shown

  Scenario: Detail diff shows route changes with readable format
    Given a journal entry where ipv4 route 10.0.0.0/8 metric 100 was added to ethernet eth0
    When `netfyr history --show <seq>` is run
    Then the diff section contains a line "      ipv4:"
    And the diff section contains a line "        routes:"
    And the diff section contains a line "          +10.0.0.0/8 metric 100"

  Scenario: Detail diff shows per-field outcome annotations on mixed results
    Given a journal entry where ipv4.dns_servers was skipped, ipv4.routes failed, and mtu was skipped
    When `netfyr history --show <seq>` is run
    Then each field change line has a right-aligned annotation
    And the ipv4.dns_servers line ends with "[skipped]"
    And the ipv4.routes line ends with "[failed]"
    And the mtu line ends with "[skipped]"

  Scenario: Detail diff shows [applied] annotation only with mixed outcomes
    Given a journal entry where mtu succeeded and ipv4.routes failed
    When `netfyr history --show <seq>` is run
    Then the mtu line ends with "[applied]"
    And the ipv4.routes line ends with "[failed]"

  Scenario: Detail diff omits annotations when all fields succeeded
    Given a journal entry where all field changes succeeded
    When `netfyr history --show <seq>` is run
    Then no field change lines have outcome annotations

  Scenario: Detail diff omits annotations for external changes
    Given a journal entry with trigger ExternalChange
    When `netfyr history --show <seq>` is run
    Then no field change lines have outcome annotations

  Scenario: Per-field outcome annotation colors
    Given a journal entry with mixed outcomes (applied, failed, skipped)
    When `netfyr history --show <seq> --color always` is run
    Then "[failed]" annotations are red
    And "[skipped]" annotations are yellow
    And "[applied]" annotations are green

  Scenario: Show most recent entry with negative offset
    Given a journal with 30 entries (seq 1 through 30)
    When `netfyr history --show -1` is run
    Then the output shows the full detail for entry seq=30

  Scenario: Show Nth-to-last entry with negative offset
    Given a journal with 30 entries (seq 1 through 30)
    When `netfyr history --show -3` is run
    Then the output shows the full detail for entry seq=28

  Scenario: Negative offset beyond journal size
    Given a journal with 5 entries
    When `netfyr history --show -10` is run
    Then the output shows "Entry not found"
    And the exit code is 1

  Scenario: Show nonexistent entry
    When `netfyr history --show 9999` is run
    Then the output shows "Entry #9999 not found"
    And the exit code is 1

Feature: JSON output
  Scenario: List entries in JSON format
    Given a journal with 5 entries
    When `netfyr history -n 5 -o json` is run
    Then the output is a valid JSON array with 5 elements
    And each element has the same structure as a JournalEntry

  Scenario: Show entry detail in JSON
    Given a journal with entry seq=42
    When `netfyr history --show 42 -o json` is run
    Then the output is a valid JSON object representing the entry

Feature: Daemon-mode history via Varlink
  Scenario: History delegates to daemon when running
    Given the daemon is running and has journal entries
    When `netfyr history` is run
    Then the entries are retrieved via the GetHistory Varlink method
    And the output matches what would be shown from direct file reading

  Scenario: GetJournalEntry Varlink method
    Given the daemon is running with a journal entry seq=10
    When a Varlink GetJournalEntry(seq: 10) request is sent
    Then the response contains the full journal entry

Feature: Empty journal
  Scenario: No entries exist
    Given an empty journal
    When `netfyr history` is run
    Then the output shows "No journal entries found."

Feature: History with no journal directory
  Scenario: Journal directory does not exist
    When `netfyr history` is run and no journal directory exists
    Then the output shows "No journal found at /var/lib/netfyr/journal/"
    And the exit code is 1

Feature: End-to-end history list
  Scenario: History shows recorded entries with inline values and dynamic widths
    Given a namespace with a veth pair and NETFYR_JOURNAL_DIR set
    And policy A named "veth-e2e0-a" (mtu=1400, ipv4 address 10.99.0.1/24) was applied
    And policy B named "veth-e2e0-b" (mtu=1300) was applied
    When `netfyr history -n 5` is run
    Then the output contains 2 entries in reverse chronological order
    And each row shows SEQ, TIMESTAMP, TRIGGER, ENTITIES, and CHANGES (no OUTCOME column)
    And the CHANGES column for the second apply shows "mtu 1400→1300" (old→new notation)
    And the TIMESTAMP column shows relative durations (e.g., "N min ago")
    And column widths are dynamically sized (no excessive padding)
    And the TRIGGER column shows "apply (veth-e2e0-b)" for the most recent entry
    And the ENTITIES column shows "veth-e2e0" without lifecycle prefix (modified, not created)

  Scenario: Absolute timestamps override relative format
    Given a namespace with a veth pair and NETFYR_JOURNAL_DIR set
    And a policy has been applied
    When `netfyr history --absolute-timestamps -n 5` is run
    Then the TIMESTAMP column shows full "YYYY-MM-DD HH:MM:SS" format

Feature: End-to-end history show
  Scenario: History --show displays full entry detail
    Given a namespace with a veth pair and a journal with one entry
    When `netfyr history --show 1` is run
    Then the output shows the trigger, diff, and outcome
    And the "State after" section contains "- type: ethernet" and "  name: veth-e2e0"
    And the "State after" section does not contain JSON-style inline arrays or objects

  Scenario: History --show state-after format matches query output
    Given a namespace with a veth pair, ipv4 address 10.99.0.1/24, and a journal with one apply entry
    When `netfyr query -s name=veth-e2e0` YAML output is captured
    And `netfyr history --show 1` is run
    Then the "State after" section uses the same YAML block-style format as the query output
    And addresses appear under "ipv4:" as a YAML block sequence ("- 10.99.0.1/24"), not a JSON array

Feature: End-to-end history JSON
  Scenario: History -o json produces valid JSON
    Given a namespace with a veth pair and two journal entries
    When `netfyr history -n 5 -o json` is run
    Then the output is a valid JSON array with 2 elements
    And each element has seq, timestamp, trigger, and outcome fields

Feature: End-to-end history filter
  Scenario: History filters by entity name
    Given a namespace with two veth pairs and one apply per pair
    When `netfyr history -s name=veth-a0` is run
    Then only the entry affecting veth-a0 is shown

Feature: End-to-end daemon-startup separator in history
  Scenario: History shows separator between daemon sessions
    Given a namespace with a veth pair and NETFYR_JOURNAL_DIR set
    And the daemon was started, a policy applied, then restarted
    When `netfyr history -n 10` is run
    Then the output contains a "──── daemon restart ────" separator line
    And the separator appears between the daemon-startup entry and the previous session's entries
    And the TRIGGER column shows "daemon-startup" for the daemon-startup entry

Feature: End-to-end history DHCP address in CHANGES column
  Scenario: History shows DHCP-acquired address by value
    Given a namespace with a DHCP-configured veth pair and NETFYR_JOURNAL_DIR set
    And the daemon is running with a DHCP policy applied
    And the factory has acquired a lease
    When `netfyr history -n 5` is run
    Then the CHANGES column for the DHCP entry shows the acquired address by value (e.g., "+10.99.1.X/24")

Feature: End-to-end history routes in CHANGES column
  Scenario: History shows route changes in CHANGES column
    Given a namespace with a veth pair and NETFYR_JOURNAL_DIR set
    And a static policy with routes has been applied
    When `netfyr history -n 5` is run
    Then the CHANGES column shows route information

Feature: End-to-end history show route with gateway
  Scenario: History --show displays route with gateway
    Given a namespace with a veth pair, an address, and NETFYR_JOURNAL_DIR set
    And a static policy with a route including a gateway has been applied
    When `netfyr history --show 1` is run
    Then the diff section shows the route with its gateway
```
