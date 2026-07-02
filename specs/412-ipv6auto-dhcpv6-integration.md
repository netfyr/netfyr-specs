# SPEC-412: IPv6 Autoconfiguration — DHCPv6 Integration

## What
Extend the `Ipv6AutoFactory` (SPEC-410) to start and stop the `Dhcpv6Client` (SPEC-411) based on M/O flags in Router Advertisements. When the router sets the M flag, the factory starts DHCPv6 in stateful mode (acquiring addresses and options). When the router sets the O flag (without M), the factory starts DHCPv6 in stateless mode (acquiring options only). The factory merges DHCPv6-acquired data with SLAAC-acquired data into a single produced state.

This spec completes the `ipv6auto` factory: after SPEC-410 (SLAAC core) and SPEC-411 (DHCPv6 client protocol), this spec wires them together so the factory responds to RA flags automatically.

## Why
In IPv6 networks, the router tells clients how to configure themselves. The M flag means "use DHCPv6 for addresses" (stateful), while the O flag means "use DHCPv6 for other configuration like DNS" (stateless). Per RFC 4861, M implies O. The user should not have to choose — the `ipv6auto` factory reads the RA flags and starts the appropriate DHCPv6 mode automatically, adapting if the flags change in subsequent RAs.

This separation from SPEC-410 and SPEC-411 keeps each spec focused: SPEC-410 handles RA parsing and SLAAC, SPEC-411 handles the DHCPv6 protocol, and this spec handles the integration logic (when to start/stop DHCPv6, how to merge results).

## Implementation details
- Crate: `netfyr-daemon`
- Files: `src/ipv6auto/mod.rs` (extends `Ipv6AutoFactory`)
- Dependencies (external crates): none beyond SPEC-410 and SPEC-411

### M/O flag state machine

The `Ipv6AutoFactory` tracks M/O flag state and manages the `Dhcpv6Client` lifecycle:

```
                  RA received
                      │
              ┌───────┴───────┐
              │  Parse M/O    │
              │  flags        │
              └───────┬───────┘
                      │
        ┌─────────────┼─────────────┐
        │             │             │
    M=1 (any O)   M=0, O=1     M=0, O=0
        │             │             │
   Start/keep     Start/keep    Stop DHCPv6
   stateful       stateless     if running
   DHCPv6         DHCPv6
```

State transitions:

| Previous | New M/O | Action |
|---|---|---|
| No DHCPv6 | M=1 | Start `Dhcpv6Client` stateful |
| No DHCPv6 | O=1, M=0 | Start `Dhcpv6Client` stateless |
| No DHCPv6 | M=0, O=0 | No action |
| Stateful running | M=1 | No action (already running) |
| Stateful running | O=1, M=0 | Stop stateful (release), start stateless |
| Stateful running | M=0, O=0 | Stop stateful (release) |
| Stateless running | M=1 | Stop stateless, start stateful |
| Stateless running | O=1, M=0 | No action (already running) |
| Stateless running | M=0, O=0 | Stop stateless |

Per RFC 4861, M implies O: when M=1, the client should use stateful DHCPv6 which provides both addresses and options. The O flag is redundant when M is set.

### Extended factory struct

```rust
pub struct Ipv6AutoFactory {
    // ... fields from SPEC-410 ...
    dhcpv6_client: Option<Dhcpv6Client>,
    dhcpv6_result_rx: Option<mpsc::Receiver<Dhcpv6Result>>,
    dhcpv6_lease: Option<Dhcpv6Lease>,
}
```

### State merging

When both SLAAC and DHCPv6 produce data, the factory merges them into a single `ipv6` sub-object in the produced state:

- **`ipv6.addresses`**: SLAAC-generated addresses + DHCPv6 stateful addresses (if M flag). Deduplicated by address value — if both sources provide the same address, prefer the DHCPv6 version (it has server-assigned lifetimes).
- **`ipv6.routes`**: from SLAAC only (DHCPv6 does not provide routes). Default route via router link-local, plus Route Information options.
- **`ipv6.dns_servers`**: merged from both sources. SLAAC provides RDNSS; DHCPv6 provides option 23. Deduplicated by address. When both provide the same server, either source suffices (they are the same address).
- **`ipv6.dns_search`**: merged from both sources. SLAAC provides DNSSL; DHCPv6 provides option 24. Deduplicated by domain name.
- **`ipv6.nat64_prefix`**: from SLAAC only (PREF64 RA option). DHCPv6 does not carry this.

The merge happens every time either SLAAC or DHCPv6 state changes. The factory rebuilds the complete `ipv6` sub-object and sends a `FactoryEvent::LeaseRenewed`.

### Event loop extension

The `Ipv6AutoFactory` event loop (from SPEC-410) is extended to also monitor the `Dhcpv6Result` channel:

```rust
loop {
    tokio::select! {
        // RA received on ICMPv6 socket (SPEC-410)
        ra = icmpv6_socket.recv() => {
            // Parse RA, update SLAAC state
            // Check M/O flags, start/stop DHCPv6 client
            // Rebuild produced state, send FactoryEvent
        }
        // DHCPv6 client result (this spec)
        result = dhcpv6_rx.recv(), if dhcpv6_rx.is_some() => {
            match result {
                Dhcpv6Result::Acquired(lease) | Dhcpv6Result::Renewed(lease) => {
                    // Store lease, rebuild produced state, send FactoryEvent::LeaseRenewed
                }
                Dhcpv6Result::Expired => {
                    // Clear DHCPv6 data, rebuild produced state, send FactoryEvent::LeaseRenewed
                }
                Dhcpv6Result::Error(msg) => {
                    // Forward as FactoryEvent::Error
                }
            }
        }
        // Lifetime timer (SPEC-410)
        _ = next_lifetime_expiry() => {
            // Handle expired lifetimes, rebuild state
        }
    }
}
```

### Stop behavior

When `Ipv6AutoFactory::stop()` is called:
1. Stop the `Dhcpv6Client` if running (sends Release in stateful mode).
2. Close the ICMPv6 socket.
3. No further events are sent.

## Depends on
- SPEC-410 (ipv6auto factory — SLAAC core, M/O flag parsing, FactoryEvent::Ipv6AutoFlags)
- SPEC-411 (DHCPv6 client protocol — Dhcpv6Client, Dhcpv6Result, Dhcpv6Lease)

## Integration test infrastructure
Integration tests are shell scripts in `tests/412-*.sh`. They exercise the M/O flag integration by configuring dnsmasq to send RAs with specific flag combinations and verifying that the ipv6auto factory starts DHCPv6 accordingly.

Shell test script rules (from SPEC-001):
- **Naming**: `412-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure.
- **Binary path**: locate binaries via `require_binaries` from SPEC-010 helpers.
- **Helpers**: source `tests/helpers.sh`.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=412` to execute this story's shell integration tests. All tests must pass.

## Acceptance criteria
```gherkin
Feature: ipv6auto DHCPv6 integration — M flag (stateful)
  Scenario: M flag triggers stateful DHCPv6
    Given an Ipv6AutoFactory running on interface "eth0"
    And a router sending RAs with prefix 2001:db8::/64 and M=1
    And a DHCPv6 server on the network
    When the factory receives the RA
    Then the factory starts a Dhcpv6Client in stateful mode
    And after DHCPv6 lease acquisition, ipv6.addresses contains both SLAAC and DHCPv6 addresses
    And ipv6.dns_servers contains DNS from DHCPv6

  Scenario: M flag implies O — DNS from DHCPv6 even when RDNSS present
    Given an RA with M=1, O=1, prefix 2001:db8::/64, RDNSS [2001:db8::53]
    And a DHCPv6 server providing DNS [2001:db8::54]
    When the factory processes the RA and DHCPv6 lease
    Then ipv6.dns_servers contains both 2001:db8::53 (RDNSS) and 2001:db8::54 (DHCPv6)

Feature: ipv6auto DHCPv6 integration — O flag (stateless)
  Scenario: O flag triggers stateless DHCPv6
    Given an Ipv6AutoFactory running on interface "eth0"
    And a router sending RAs with prefix 2001:db8::/64, M=0, O=1
    And a DHCPv6 server providing DNS options
    When the factory receives the RA
    Then the factory starts a Dhcpv6Client in stateless mode
    And ipv6.addresses contains only SLAAC addresses (no DHCPv6 addresses)
    And ipv6.dns_servers contains DNS from DHCPv6

  Scenario: Stateless DHCPv6 refreshes options periodically
    Given a factory with a running stateless DHCPv6 client
    When the information refresh time elapses
    Then the client sends a new Information-Request
    And ipv6.dns_servers is updated with the refreshed values

Feature: ipv6auto DHCPv6 integration — flag transitions
  Scenario: M flag cleared — stop stateful, release lease
    Given a factory with a running stateful DHCPv6 client
    When a new RA arrives with M=0, O=0
    Then the factory stops the DHCPv6 client (sending Release)
    And DHCPv6 addresses are removed from ipv6.addresses
    And DHCPv6 DNS is removed from ipv6.dns_servers
    And SLAAC addresses remain unchanged

  Scenario: Transition from stateless to stateful
    Given a factory with a running stateless DHCPv6 client
    When a new RA arrives with M=1
    Then the factory stops the stateless client
    And starts a stateful DHCPv6 client
    And after lease acquisition, ipv6.addresses includes DHCPv6 addresses

  Scenario: Transition from stateful to stateless
    Given a factory with a running stateful DHCPv6 client
    When a new RA arrives with M=0, O=1
    Then the factory stops the stateful client (sending Release)
    And starts a stateless DHCPv6 client
    And DHCPv6 addresses are removed from ipv6.addresses
    And DHCPv6 DNS options are acquired via stateless mode

  Scenario: No M or O flags — no DHCPv6
    Given a router sending RAs with M=0, O=0
    When the factory processes the RA
    Then no DHCPv6 client is started
    And ipv6.addresses contains only SLAAC addresses
    And ipv6.dns_servers contains only RDNSS (if present in RA)

Feature: ipv6auto DHCPv6 integration — state merging
  Scenario: SLAAC and DHCPv6 stateful addresses are merged
    Given SLAAC provides address 2001:db8::a8bb:ccff:fedd:eeff/64
    And DHCPv6 stateful provides address 2001:db8::100/128
    When the factory rebuilds the produced state
    Then ipv6.addresses contains both addresses

  Scenario: Duplicate DNS servers are deduplicated
    Given SLAAC RDNSS provides DNS [2001:db8::53]
    And DHCPv6 provides DNS [2001:db8::53, 2001:db8::54]
    When the factory merges DNS servers
    Then ipv6.dns_servers = [2001:db8::53, 2001:db8::54] (no duplicates)

  Scenario: DHCPv6 error does not affect SLAAC state
    Given a factory with active SLAAC addresses and a running DHCPv6 client
    When the DHCPv6 client reports an error
    Then the factory forwards the error as FactoryEvent::Error
    And SLAAC addresses and routes remain in the produced state

Feature: Integration tests for M/O flag integration (shell scripts)
  Scenario: Stateful DHCPv6 triggered by M flag in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-v6-0"/"veth-v6-1"
    And dnsmasq on "veth-v6-1" sending RAs with M flag and serving DHCPv6 addresses
    And the daemon is started and an ipv6auto policy is applied for "veth-v6-0"
    When the script waits up to 15 seconds
    Then `ip -6 addr show veth-v6-0` includes both a SLAAC address and a DHCPv6 address
    And `netfyr query --selector name=veth-v6-0` shows ipv6.dns_servers

  Scenario: Stateless DHCPv6 triggered by O flag in namespace
    Given dnsmasq on "veth-v6-1" sending RAs with O flag (no M) and DHCPv6 stateless options
    And the daemon is started and an ipv6auto policy is applied for "veth-v6-0"
    When the script waits up to 15 seconds
    Then `netfyr query --selector name=veth-v6-0` shows ipv6.dns_servers from DHCPv6
    And `ip -6 addr show veth-v6-0` shows SLAAC addresses but no DHCPv6-assigned addresses
```
