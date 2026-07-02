# SPEC-356: Show CLI

## What
Add a `netfyr show` subcommand that displays a system overview: daemon state (running or not, uptime) and all network interfaces with their active policies and DHCP lease details. This is the operator's dashboard -- a single command that answers "what is netfyr doing right now?" The command works both when the daemon is running (full details) and when it is not (basic interface listing).

## Why
The `netfyr query` command shows the current network state (addresses, routes, MTU) but says nothing about the daemon, which policies are active on each interface, or the DHCP lifecycle. Operators need a quick way to see: is the daemon running? Which interfaces are managed? What policies apply to each? Is the DHCP lease healthy? Without this, answering these questions requires cross-referencing `systemctl status`, `netfyr query`, and daemon logs. A dedicated show command provides a single, clear view organized by interface.

## User interaction

### Text output (default)

```
$ netfyr show
Daemon
  Status:  running
  Uptime:  2h 15m

Interfaces
  enp7s0
    State:     up, carrier
    Addresses: 192.168.1.10/24, 2001:db8::10/64
    Policies:  server-network (dhcpv4), server-v6 (ipv6auto)
    DHCP:      running
    Lease:     3600s total, 54m 12s remaining
    Config:    applied

  enp1s0
    State:     up, carrier
    Addresses: 10.0.0.5/24, fd00::1/64
    Policies:  mgmt (static)
    Config:    applied

  lo
```

The text output includes per-interface lines for:
- **State**: derived from `enabled` and `carrier` — `up, carrier`, `up, no-carrier`, `down, carrier`, or `down`. Only shown when `enabled` is present.
- **Addresses**: comma-separated list of IPv4 and IPv6 addresses (combined from both families). Omitted when empty.
- **Policies**: comma-separated `name (type)` entries, where type is `static`, `dhcpv4`, or `ipv6auto`. Omitted for unmanaged interfaces.
- **DHCP**: factory state (`running`, `waiting`). Shown for `dhcpv4` and `ipv6auto` factories (when DHCPv6 is active). Omitted when no DHCP factory.
- **Lease**: total seconds and remaining time. Only shown when DHCP is `running`.
- **Config**: `applied` (green) or `drifted` (red). When drifted, per-field details follow. Only shown when `config_state` is present.

Configuration drift example:

```
$ netfyr show
Daemon
  Status:  running
  Uptime:  5m 3s

Interfaces
  enp7s0
    State:     up, carrier
    Addresses: 192.168.1.10/24, 2001:db8::10/64
    Policies:  server-net (static)
    Config:    drifted
               - mtu: expected 9000, actual 1500
```

### Daemon not running

When the daemon is not running, the command still succeeds (exit 0). It shows daemon status as "not running" and lists all system interfaces with their state and addresses (queried directly from the backend) but without policy, DHCP, or config details.

```
$ netfyr show
Daemon
  Status:  not running

Interfaces
  enp7s0
    State:     up, carrier
    Addresses: 192.168.1.10/24, fe80::1/64

  enp1s0
    State:     down

  lo
    State:     up, carrier
    Addresses: 127.0.0.1/8, ::1/128
```

### JSON output

```
$ netfyr show -o json
{
  "daemon": {
    "status": "running",
    "uptime_seconds": 8103
  },
  "interfaces": [
    {
      "name": "enp7s0",
      "enabled": true,
      "carrier": true,
      "addresses": ["192.168.1.10/24", "2001:db8::10/64"],
      "policies": [
        {"name": "server-network", "type": "dhcpv4"},
        {"name": "server-v6", "type": "ipv6auto"}
      ],
      "dhcp": {
        "state": "running",
        "lease_address": "192.168.122.63/24",
        "lease_time_secs": 3600,
        "lease_remaining_secs": 3252
      },
      "config_state": "applied"
    },
    {
      "name": "enp1s0",
      "enabled": true,
      "carrier": true,
      "addresses": ["10.0.0.5/24", "fd00::1/64"],
      "policies": [
        {"name": "mgmt", "type": "static"}
      ],
      "config_state": "applied"
    },
    {
      "name": "lo"
    }
  ]
}
```

Per-interface JSON fields:
- `enabled` (optional bool): whether the interface is administratively up
- `carrier` (optional bool): whether link carrier is present
- `addresses` (optional array of strings): IPv4 and IPv6 addresses combined from both families; omitted when empty
- `policies` (optional array): active policies with `name` and `type` (`"static"`, `"dhcpv4"`, or `"ipv6auto"`); omitted for unmanaged interfaces
- `dhcp` (optional object): DHCP factory state (for `dhcpv4` or `ipv6auto` factories when DHCPv6 is active); omitted when no DHCP factory
- `config_state` (optional string): `"applied"` or `"drifted"`; omitted for unmanaged interfaces
- `config_drift` (optional array): drift details; each entry has `field_name` and `description`

Interfaces with no policies omit `policies`, `dhcp`, `config_state`, and `config_drift` from the JSON output (absent, not null). DHCPv4 factories in `"waiting"` state include a `dhcp` object with `"state": "waiting"` but omit `lease_address`, `lease_time_secs`, and `lease_remaining_secs`. The `ipv6auto` factory includes a `dhcp` object only when DHCPv6 is active (triggered by RA M/O flags); when only SLAAC is running, no `dhcp` object is produced.

### JSON output when daemon is not running

```
$ netfyr show -o json
{
  "daemon": {
    "status": "not_running"
  },
  "interfaces": [
    {"name": "enp7s0", "enabled": true, "carrier": true, "addresses": ["192.168.1.10/24", "fe80::1/64"]},
    {"name": "enp1s0", "enabled": false},
    {"name": "lo", "enabled": true, "carrier": true, "addresses": ["127.0.0.1/8", "::1/128"]}
  ]
}
```

When the daemon is not running, `daemon` has no `uptime_seconds` field and interfaces include `enabled`, `carrier`, and `addresses` from the direct backend query, but no policies, DHCP, or config state.

## Implementation details
- Crate: `netfyr-cli`
- Files: `src/show.rs` (new), `src/main.rs` (register subcommand), `src/lib.rs` (export)
- Dependencies (external crates): none new

### CLI arguments

```rust
/// Show system overview
///
/// Display daemon status, all network interfaces, and their active
/// policies and DHCP lease state. Works with or without the daemon.
#[derive(clap::Args)]
pub struct ShowArgs {
    /// Output format: text (default) or json.
    #[arg(short, long, default_value = "text")]
    pub output: OutputFormat,
}
```

### Human-readable duration format

Duration values (uptime, lease remaining) use a compact two-unit format:

| Range | Format | Example |
|-------|--------|---------|
| 0--59 s | `Xs` | `45s` |
| 1--59 min | `Xm Ys` | `15m 3s` |
| 1--23 h | `Xh Ym` | `2h 15m` |
| >= 1 d | `Xd Yh` | `3d 2h` |

The smaller unit is omitted when zero (e.g., `5m` not `5m 0s`).

### Lease line format

The `Lease:` line in text output shows the total lease time in seconds (matching DHCP protocol units) followed by remaining time in human-readable format:

```
    Lease:     120s total, 1m 45s remaining
```

### Policies line format

The `Policies:` line lists all policies active on the interface, each formatted as `name (type)`, comma-separated. Valid types are `static`, `dhcpv4`, and `ipv6auto`:

```
    Policies:  server-mtu (static), server-dhcp (dhcpv4), server-v6 (ipv6auto)
```

### Varlink API usage

The `netfyr show` command uses the `GetShowInfo` method (SPEC-404) to retrieve system overview data when the daemon is running. The method returns a `ShowInfo` struct containing daemon status and per-interface details.

When the daemon is not running, the CLI falls back to querying the backend directly (via `EthernetBackend::query_all()`) to enumerate interface names, and constructs the response locally with `daemon.status = "not_running"` and bare interface entries.

### Factory lease timing data

The `Dhcpv4Factory` (SPEC-401) and the DHCPv6 client within `Ipv6AutoFactory` store lease timing alongside the produced state:

```rust
struct LeaseTimingInfo {
    lease_time_secs: u32,
    acquired_at: Instant,
}
```

The background DHCP client task updates this whenever a lease is acquired or renewed. The daemon's `build_show_info()` reads it to compute `lease_time_secs` and `lease_remaining_secs = lease_time_secs - acquired_at.elapsed().as_secs()` (clamped to 0).

### Data flow

1. CLI attempts to connect to the daemon via Varlink.
2. If daemon is running: call `get_show_info()`. The daemon enumerates all system interfaces via `backend.query_all()`, cross-references with the policy store and factory manager (including DHCPv4 and ipv6auto factories), and returns `ShowInfo`.
3. If daemon is not running (connection refused or socket not found): CLI queries the backend directly for interface names and constructs `ShowInfo` with `daemon.status = "not_running"` and bare interface entries (no policies or DHCP data).
4. CLI formats the `ShowInfo` for display (text or JSON).

### Error handling

- Daemon not running: not an error. The CLI falls back to direct backend query and displays limited information.
- Backend query failure (e.g., netlink error): print `Error: <message>` to stderr, exit 1.
- Varlink protocol error: print `Error: <message>` to stderr, exit 1.

### Exit codes

| Code | Meaning |
|------|---------|
| 0 | Show completed successfully (including daemon-not-running case) |
| 1 | Error querying system state or Varlink protocol error |

## Depends on
- SPEC-010 (daemon test harness)
- SPEC-102 (rtnetlink query -- needed for daemon-free interface enumeration)
- SPEC-301 (CLI infrastructure -- `Cli`, `Commands`, `daemon_socket_path`)
- SPEC-401 (DHCPv4 factory -- lease data source)
- SPEC-403 (daemon -- hosts factories and serves GetShowInfo)
- SPEC-404 (Varlink API -- GetShowInfo method and types)

## Integration test infrastructure

Integration tests use the SPEC-010 daemon test harness (`require_binaries`, `daemon_test_setup`, `setup_journal`, `start_daemon`, `stop_daemon`, `restart_daemon`, `wait_for_address`, `wait_for_no_address`, `setup_dhcp_topology`).

#### 34. Show with static policies only (`356-show-static.sh`)
Verifies that `netfyr show` displays daemon info and managed interfaces with static policies:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Start the daemon.
3. Apply two static policies: one setting mtu=1400 on `veth-e2e0` and another setting mtu=1300 on `veth-e2e1`.
4. Run `netfyr show`.
5. Verify the output contains `Daemon` followed by `Status:` showing `running`.
6. Verify the `Uptime:` line shows a duration (matches a pattern like `Ns`, `Nm`, or `Nm Ns`).
7. Verify the `Interfaces` section lists `veth-e2e0` with a `Policies:` line containing `(static)`.
8. Verify the `Interfaces` section lists `veth-e2e1` with a `Policies:` line containing `(static)`.
9. Verify no `DHCP:` or `Lease:` lines appear in the output.
10. Verify the exit code is 0.

#### 35. Show with DHCP lease (`356-show-dhcp-lease.sh`)
Verifies that `netfyr show` displays DHCP factory details including lease timing per interface:
1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-dhcp1` serving `10.99.1.100-10.99.1.200` with a 120-second lease.
4. Start the daemon.
5. Write a DHCP policy named `e2e-show-dhcp` for `veth-dhcp0` and run `netfyr apply`.
6. Wait for the DHCP address to appear on `veth-dhcp0` (poll up to 10 s).
7. Run `netfyr show` and capture the output.
8. Verify the interface section for `veth-dhcp0` contains `Policies:` with `e2e-show-dhcp` and `(dhcpv4)`.
9. Verify the `DHCP:` line shows `running`.
10. Verify the `Lease:` line contains `120s total`.
11. Verify the `Lease:` line contains `remaining` with a time value.
12. Verify the exit code is 0.

#### 36. Show with DHCP factory in waiting state (`356-show-dhcp-waiting.sh`)
Verifies that `netfyr show` displays a waiting DHCP factory per interface:
1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Do NOT start dnsmasq (no DHCP server available).
3. Start the daemon.
4. Write a DHCP policy named `e2e-show-wait` for `veth-dhcp0` and run `netfyr apply`.
5. Sleep 1 second (allow the factory to start and enter waiting state).
6. Run `netfyr show` and capture the output.
7. Verify the interface section for `veth-dhcp0` contains `Policies:` with `e2e-show-wait`.
8. Verify the `DHCP:` line shows `waiting`.
9. Verify the output does NOT contain a `Lease:` line for `veth-dhcp0`.
10. Verify the exit code is 0.

#### 37. Show JSON output with DHCP lease (`356-show-json.sh`)
Verifies that `netfyr show -o json` produces valid JSON with the new interface-centric structure:
1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-dhcp1` serving `10.99.1.100-10.99.1.200` with a 120-second lease.
4. Start the daemon.
5. Write a DHCP policy named `e2e-show-json` for `veth-dhcp0` and run `netfyr apply`.
6. Wait for the DHCP address to appear on `veth-dhcp0` (poll up to 10 s).
7. Run `netfyr show -o json` and capture the output.
8. Pipe the output through `jq` to validate it is a JSON object.
9. Verify `daemon.status` is `"running"` (use `jq '.daemon.status'`).
10. Verify `daemon.uptime_seconds` is a non-negative integer.
11. Verify `interfaces` is an array with at least 1 element.
12. Find the element with `"name": "veth-dhcp0"` in the `interfaces` array.
13. Verify the element has `policies` array with an entry where `"name"` is `"e2e-show-json"` and `"type"` is `"dhcpv4"`.
14. Verify the element has `dhcp.state` equal to `"running"`.
15. Verify `dhcp.lease_address` contains `10.99.1.` and `/`.
16. Verify `dhcp.lease_time_secs` equals `120`.
17. Verify `dhcp.lease_remaining_secs` is a non-negative integer less than or equal to 120.
18. Verify the exit code is 0.

#### 38. Show JSON output for waiting factory (`356-show-json-waiting.sh`)
Verifies that `netfyr show -o json` correctly represents a waiting DHCP factory:
1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Do NOT start dnsmasq.
3. Start the daemon.
4. Write a DHCP policy named `e2e-show-jwait` for `veth-dhcp0` and run `netfyr apply`.
5. Sleep 1 second.
6. Run `netfyr show -o json` and capture the output.
7. Pipe the output through `jq` to validate it is a JSON object.
8. Find the element with `"name": "veth-dhcp0"` in the `interfaces` array.
9. Verify the element has `dhcp.state` equal to `"waiting"`.
10. Verify `dhcp` does NOT have `lease_time_secs` (use `jq '.interfaces[] | select(.name=="veth-dhcp0") | .dhcp | has("lease_time_secs")' == false`).
11. Verify `dhcp` does NOT have `lease_remaining_secs`.
12. Verify `dhcp` does NOT have `lease_address`.

#### 39. Show when daemon is not running (`356-show-no-daemon.sh`)
Verifies that `netfyr show` works gracefully when the daemon is not running, showing daemon status and basic interface listing:
1. Create veth pair `veth-e2e0`/`veth-e2e1` (interfaces are needed to verify listing).
2. Set `NETFYR_SOCKET_PATH` to a nonexistent path (e.g., `$TMPDIR_TEST/nonexistent.sock`).
3. Do NOT start the daemon.
4. Run `netfyr show` and capture stdout and exit code.
5. Verify the exit code is 0.
6. Verify the output contains `Daemon` followed by `Status:` showing `not running`.
7. Verify the `Interfaces` section lists `veth-e2e0` (the interface exists in the namespace).
8. Verify the output does NOT contain `Policies:`, `DHCP:`, or `Lease:` lines.

#### 40. Show with mixed static and DHCP policies (`356-show-mixed.sh`)
Verifies that `netfyr show` shows both static and DHCP managed interfaces with their policies:
1. Create two veth pairs: `veth-static0`/`veth-static1` and `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-dhcp1` serving `10.99.1.100-10.99.1.200` with a 120-second lease.
4. Start the daemon.
5. Write a static policy for `veth-static0` (mtu=1400) and a DHCP policy for `veth-dhcp0`.
6. Apply both policies.
7. Wait for the DHCP address to appear on `veth-dhcp0` (poll up to 10 s).
8. Run `netfyr show` and capture the output.
9. Verify `veth-static0` has a `Policies:` line with `(static)`.
10. Verify `veth-dhcp0` has a `Policies:` line with `(dhcpv4)` and a `DHCP:` line showing `running`.
11. Verify `veth-dhcp0` has a `Lease:` line with `120s total`.
12. Verify unmanaged interfaces (e.g., `veth-static1`, `veth-dhcp1`) appear as bare names without `Policies:` lines.
13. Run `netfyr show -o json`.
14. Verify `daemon.status` is `"running"`.
15. Verify the `interfaces` array contains entries for both managed and unmanaged interfaces.

#### 41. Show lists all system interfaces including unmanaged (`356-show-unmanaged.sh`)
Verifies that `netfyr show` lists every system interface, not just managed ones:
1. Create three veth pairs: `veth-managed0`/`veth-managed1`, `veth-other0`/`veth-other1`, `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-dhcp1` serving `10.99.1.100-10.99.1.200` with a 120-second lease.
4. Start the daemon.
5. Apply a static policy for `veth-managed0` and a DHCP policy for `veth-dhcp0`.
6. Wait for the DHCP address to appear on `veth-dhcp0` (poll up to 10 s).
7. Run `netfyr show` and capture the output.
8. Verify `veth-managed0` appears with a `Policies:` line containing `(static)`.
9. Verify `veth-dhcp0` appears with a `Policies:` line containing `(dhcpv4)` and a `DHCP:` line.
10. Verify `veth-other0` appears in the output as a bare name (no `Policies:` line).
11. Verify `veth-managed1` appears in the output as a bare name (unmanaged peer).
12. Verify the total number of interfaces listed matches the system's interface count (use `ip -o link show | wc -l` as reference).

#### 42. Show with multiple policies on one interface (`356-show-multi-policy.sh`)
Verifies that `netfyr show` displays multiple policies for the same interface:
1. Create veth pair `veth-multi0`/`veth-multi1`.
2. Configure `veth-multi1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-multi1` serving `10.99.1.100-10.99.1.200` with a 120-second lease.
4. Start the daemon.
5. Write a static policy named `e2e-mtu` for `veth-multi0` setting mtu=1400, and a DHCP policy named `e2e-dhcp` for `veth-multi0`.
6. Apply both policies.
7. Wait for the DHCP address to appear on `veth-multi0` (poll up to 10 s).
8. Run `netfyr show` and capture the output.
9. Verify the `Policies:` line for `veth-multi0` contains both `e2e-mtu (static)` and `e2e-dhcp (dhcpv4)`, comma-separated.
10. Verify the `DHCP:` line shows `running`.
11. Verify the `Lease:` line shows `120s total`.
12. Run `netfyr show -o json` and capture the output.
13. Find the `veth-multi0` entry in the `interfaces` array.
14. Verify `policies` is an array with exactly 2 elements.
15. Verify one element has `"type": "static"` and the other has `"type": "dhcpv4"` (valid types are `"static"`, `"dhcpv4"`, `"ipv6auto"`).

#### 43. Show JSON when daemon is not running (`356-show-json-no-daemon.sh`)
Verifies that `netfyr show -o json` produces valid JSON when the daemon is not running:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Set `NETFYR_SOCKET_PATH` to a nonexistent path (e.g., `$TMPDIR_TEST/nonexistent.sock`).
3. Do NOT start the daemon.
4. Run `netfyr show -o json` and capture the output.
5. Pipe the output through `jq` to validate it is a JSON object.
6. Verify `daemon.status` is `"not_running"`.
7. Verify the `daemon` object does NOT have `uptime_seconds` (use `jq '.daemon | has("uptime_seconds")' == false`).
8. Verify `interfaces` is an array with at least 1 element.
9. Verify each interface element has only a `"name"` field (no `policies` or `dhcp`).
10. Verify the exit code is 0.

## Verification
Run `cargo test -p netfyr-cli` for unit tests and `make integration-test SPEC=356` for shell integration tests. The `netfyr show` command must work both with and without a running daemon.

## Acceptance criteria
```gherkin
Feature: Show CLI
  Scenario: Show displays daemon status and interfaces when daemon is running
    Given the daemon is running with 2 static policies for "veth-e2e0" and "veth-e2e1"
    When `netfyr show` is run
    Then the output contains "Daemon" with a "Status:" line showing "running"
    And the output contains an "Uptime:" line with a duration
    And the "Interfaces" section lists managed interfaces with their policies
    And unmanaged interfaces appear as bare names
    And the exit code is 0

  Scenario: Show displays DHCPv4 factory with lease timing
    Given the daemon is running with a DHCPv4 policy for "veth-dhcp0"
    And the factory has acquired a lease with lease_time=120
    When `netfyr show` is run
    Then the interface entry for "veth-dhcp0" shows "Policies:" with "(dhcpv4)"
    And the DHCP line shows "running"
    And the Lease line shows "120s total" and a remaining time

  Scenario: Show displays ipv6auto factory with DHCPv6 lease timing
    Given the daemon is running with an ipv6auto policy for "veth-v6"
    And the router advertises M flag and DHCPv6 has acquired a lease
    When `netfyr show` is run
    Then the interface entry for "veth-v6" shows "Policies:" with "(ipv6auto)"
    And the DHCP line shows "running"
    And the Lease line shows the total and remaining time

  Scenario: Show displays ipv6auto factory without DHCPv6 (SLAAC only)
    Given the daemon is running with an ipv6auto policy for "veth-v6"
    And the router does not set M or O flags (SLAAC only)
    When `netfyr show` is run
    Then the interface entry for "veth-v6" shows "Policies:" with "(ipv6auto)"
    And no DHCP or Lease lines appear for that interface

  Scenario: Show displays factory in waiting state
    Given the daemon is running with a DHCP policy for an interface with no DHCP server
    When `netfyr show` is run
    Then the interface entry shows "DHCP:" with "waiting"
    And no Lease line is shown for that interface

  Scenario: Show displays static-only interfaces
    Given the daemon is running with only static policies
    When `netfyr show` is run
    Then managed interfaces show "Policies:" with "(static)"
    And no DHCP or Lease lines appear

  Scenario: Show works when daemon is not running
    Given the netfyr daemon is not running
    When `netfyr show` is run
    Then the exit code is 0
    And the output contains "Status:" with "not running"
    And the "Interfaces" section lists system interfaces as bare names
    And no Policies, DHCP, or Lease lines appear

  Scenario: Show lists all system interfaces including unmanaged
    Given the daemon is running with a policy for "veth-e2e0" only
    And "veth-e2e1" and "lo" exist but have no policies
    When `netfyr show` is run
    Then all three interfaces appear in the output
    And "veth-e2e0" has a Policies line
    And "veth-e2e1" and "lo" appear as bare names

  Scenario: Show JSON output when daemon is running
    Given the daemon is running with a DHCP lease on "veth-dhcp0"
    When `netfyr show -o json` is run
    Then the output is valid JSON
    And "daemon.status" is "running"
    And "daemon.uptime_seconds" is a non-negative integer
    And "interfaces" is an array
    And the entry for "veth-dhcp0" has a "policies" array and a "dhcp" object
    And "dhcp.state" is "running"
    And "dhcp.lease_time_secs" matches the server's lease time
    And "dhcp.lease_remaining_secs" is a non-negative integer

  Scenario: Show JSON output for waiting factory
    Given the daemon is running with a DHCP policy but no DHCP server
    When `netfyr show -o json` is run
    Then the interface entry has "dhcp.state": "waiting"
    And the dhcp object does not have "lease_time_secs" or "lease_remaining_secs"

  Scenario: Show JSON output when daemon is not running
    Given the netfyr daemon is not running
    When `netfyr show -o json` is run
    Then the output is valid JSON
    And "daemon.status" is "not_running"
    And "daemon" has no "uptime_seconds" field
    And "interfaces" is an array of objects with only "name" fields

  Scenario: Show with multiple policies on one interface
    Given the daemon is running with static, DHCPv4, and ipv6auto policies for "veth-dhcp0"
    When `netfyr show` is run
    Then the Policies line for "veth-dhcp0" lists all policies comma-separated

  Scenario: Uptime format uses compact two-unit durations
    Given the daemon has been running for 7385 seconds
    When `netfyr show` is run
    Then the Uptime line shows "2h 3m"

  Scenario: Lease remaining format uses compact two-unit durations
    Given a factory with a 3600s lease acquired 3000 seconds ago
    When `netfyr show` is run
    Then the Lease line shows "3600s total, 10m remaining"

Feature: End-to-end show with static policies
  Scenario: Show displays daemon info and managed interfaces with static policies
    Given a namespace with veth pairs and the daemon running
    And two static policies are applied
    When `netfyr show` is run
    Then the output shows Daemon with Status "running" and Uptime
    And managed interfaces show Policies lines with "(static)"
    And no DHCP or Lease lines appear
    And the exit code is 0

Feature: End-to-end show with DHCP lease
  Scenario: Show displays DHCP factory with lease timing per interface
    Given a namespace with a DHCP-configured veth pair and a 120s lease
    And the daemon is running with a DHCP policy applied
    And the factory has acquired a lease
    When `netfyr show` is run
    Then the interface entry shows Policies with "(dhcpv4)"
    And the DHCP line shows "running"
    And the Lease line shows "120s total" and a positive remaining time
    And the exit code is 0

Feature: End-to-end show with waiting factory
  Scenario: Show displays waiting DHCP state per interface
    Given a namespace with a veth pair but no DHCP server
    And the daemon is running with a DHCP policy applied
    When `netfyr show` is run
    Then the interface entry shows DHCP "waiting"
    And no Lease line appears for that interface

Feature: End-to-end show JSON output
  Scenario: Show -o json produces valid JSON with interface-centric structure
    Given a namespace with a DHCP-configured veth pair and a 120s lease
    And the daemon is running and the factory has acquired a lease
    When `netfyr show -o json` is run
    Then the output is a valid JSON object
    And "daemon.status" is "running"
    And "daemon.uptime_seconds" is a non-negative integer
    And the interface entry for the DHCP interface has a "policies" array
    And the entry has "dhcp.state" equal to "running"
    And "dhcp.lease_time_secs" equals 120
    And "dhcp.lease_remaining_secs" is a non-negative integer <= 120
    And "dhcp.lease_address" contains the leased CIDR

  Scenario: Show -o json for waiting factory omits lease fields
    Given a namespace with a DHCP policy but no DHCP server
    When `netfyr show -o json` is run
    Then the interface entry has "dhcp.state": "waiting"
    And the dhcp object does not have "lease_time_secs", "lease_remaining_secs", or "lease_address"

Feature: End-to-end show when daemon is not running
  Scenario: Show works gracefully when daemon is unavailable
    Given a namespace with network interfaces
    And the netfyr daemon is not running
    When `netfyr show` is run
    Then the exit code is 0
    And the output shows Daemon Status "not running"
    And the Interfaces section lists system interfaces as bare names
    And no Policies, DHCP, or Lease lines appear

Feature: End-to-end show with mixed policies
  Scenario: Show displays static, DHCPv4, and ipv6auto managed interfaces
    Given a namespace with static, DHCPv4, and ipv6auto policies applied
    And the DHCPv4 factory has acquired a lease
    When `netfyr show` is run
    Then the static interface shows Policies with "(static)"
    And the DHCPv4 interface shows Policies with "(dhcpv4)" and DHCP "running"
    And the ipv6auto interface shows Policies with "(ipv6auto)"
    And unmanaged interfaces appear as bare names
    And `netfyr show -o json` has daemon.status="running" and all interfaces listed

Feature: End-to-end show lists all interfaces
  Scenario: Show lists all system interfaces including unmanaged
    Given a namespace with managed and unmanaged interfaces
    And the daemon is running with policies for some interfaces
    When `netfyr show` is run
    Then all system interfaces appear in the output
    And managed interfaces have Policies lines
    And unmanaged interfaces appear as bare names

Feature: End-to-end show with multiple policies per interface
  Scenario: Show displays multiple policies on the same interface
    Given a namespace with an interface targeted by static, DHCPv4, and ipv6auto policies
    And the DHCPv4 factory has acquired a lease
    When `netfyr show` is run
    Then the Policies line lists all policies comma-separated
    And the DHCP line shows "running"
    And `netfyr show -o json` shows a policies array with the correct number of elements

Feature: End-to-end show JSON when daemon is not running
  Scenario: Show -o json produces valid JSON without daemon
    Given a namespace with network interfaces
    And the netfyr daemon is not running
    When `netfyr show -o json` is run
    Then the output is a valid JSON object
    And "daemon.status" is "not_running"
    And "daemon" has no "uptime_seconds" field
    And "interfaces" is an array of objects with only "name" fields
```
