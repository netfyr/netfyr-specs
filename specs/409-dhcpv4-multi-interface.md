# SPEC-409: DHCPv4 Multi-Interface Journal Attribution

## What
Verify that when multiple DHCP policies are active on different interfaces simultaneously, journal entries correctly attribute state changes to the right interface. Each interface's DHCP lease acquisition should produce journal entries that reference only that interface's changes.

## Why
In production, a host may have multiple DHCP-configured interfaces (e.g., a management network and a data network). If journal entries incorrectly attribute changes across interfaces, operators cannot determine which interface changed or why, making troubleshooting unreliable.

## Implementation details
- Crate: `netfyr-daemon`
- No new code expected — this spec validates that the existing journal attribution in the reconciler (SPEC-403) works correctly when multiple DHCP factories produce state concurrently.

### Concurrency considerations

Running multiple DHCP clients simultaneously in the same network namespace requires that:
1. Each client binds its packet socket to a different interface (`sll_ifindex`), so packets are not shared between clients.
2. Each dnsmasq instance listens on a different server-side veth interface with `--bind-dynamic`.
3. The daemon's factory manager handles concurrent `FactoryEvent` messages from multiple factories without race conditions.

If the DHCP client uses `SO_BINDTODEVICE` or interface-specific packet socket binding (as specified in SPEC-401), the clients should not interfere with each other.

## Integration test infrastructure

### Test scenario: DHCP journal entries per interface (`409-dhcpv4-journal-per-interface.sh`)
1. Create two veth pairs: `veth-dhcp0`/`veth-dhcp1` and `veth-dhcp2`/`veth-dhcp3`.
2. Configure server-side addresses: `veth-dhcp1` at `10.99.1.1/24`, `veth-dhcp3` at `10.99.2.1/24`.
3. Start two dnsmasq instances: one on `veth-dhcp1` serving `10.99.1.100-10.99.1.200`, one on `veth-dhcp3` serving `10.99.2.100-10.99.2.200`.
4. Start the daemon with journal enabled.
5. Apply DHCP policies for both `veth-dhcp0` and `veth-dhcp2`.
6. Wait for both interfaces to acquire addresses (poll up to 20s each).
7. Examine journal entries and verify that changes for `veth-dhcp0` reference the `10.99.1.` range and changes for `veth-dhcp2` reference the `10.99.2.` range.

## Depends on
- SPEC-401 (DHCPv4 factory)
- SPEC-351 (Journal infrastructure)
- SPEC-010 (Daemon test harness)

## Verification
Run `make integration-test SPEC=409`.

## Acceptance criteria
```gherkin
Feature: DHCP journal entries per interface
  Scenario: Journal entries attribute changes to the correct interface
    Given a namespace with two DHCP policies on veth-dhcp0 and veth-dhcp2
    And separate DHCP servers on veth-dhcp1 (10.99.1.x) and veth-dhcp3 (10.99.2.x)
    When both interfaces acquire DHCP leases
    Then journal entries for veth-dhcp0 reference addresses in 10.99.1.0/24
    And journal entries for veth-dhcp2 reference addresses in 10.99.2.0/24
    And no journal entry mixes changes from both interfaces
```
