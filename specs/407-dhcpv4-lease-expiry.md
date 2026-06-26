# SPEC-407: DHCPv4 Lease Expiry and Re-acquisition

## What
Implement daemon-side handling of DHCP lease expiry: when the DHCPv4 factory sends a `LeaseExpired` event, the daemon removes the factory's produced state and triggers re-reconciliation so the expired address is removed from the interface. When the factory subsequently re-acquires a lease (via `LeaseAcquired`), the address is restored.

## Why
A DHCP lease has a finite lifetime. When the lease expires without successful renewal or rebind, the client no longer has permission to use the address. Continuing to hold the address violates the DHCP protocol and can cause IP conflicts. The daemon must remove the address promptly and allow the factory to restart discovery.

## Implementation details
- Crate: `netfyr-daemon`
- Files: `src/factory_manager.rs`, `src/reconciler.rs`

### Daemon handling of LeaseExpired

When the daemon receives `FactoryEvent::LeaseExpired`:
1. Remove the factory's produced state from the policy store (the produced state reverts to the pending state with only `enabled: true`).
2. Trigger re-reconciliation. The reconciler will see that the desired state's `ipv4` sub-object no longer includes the DHCP address and will generate a Remove operation for the address.
3. The factory internally tears down the UDP socket and creates a fresh packet socket to restart DHCP discovery from scratch.

### Re-acquisition after expiry

After the factory restarts discovery and receives a new lease:
1. The factory sends `LeaseAcquired` with the new state.
2. The daemon updates the produced state and triggers re-reconciliation.
3. The new address is applied to the interface.

This re-acquisition path is already implemented via the existing `LeaseAcquired` handler in the daemon (SPEC-401/403). The new work is handling `LeaseExpired` correctly.

## Integration test infrastructure

### Test scenario: DHCP lease expiry and re-acquisition (`407-dhcpv4-lease-expiry.sh`)

This test takes approximately 2-3 minutes because the minimum dnsmasq lease time is 120 seconds.

1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-dhcp1` serving `10.99.1.100-10.99.1.200` with a 120-second lease.
4. Start the daemon with `NETFYR_JOURNAL_DIR` set to a temp directory.
5. Write a DHCP policy for `veth-dhcp0` and run `netfyr apply`.
6. Wait for the DHCP address to appear on `veth-dhcp0` (poll up to 10 s).
7. Kill the dnsmasq process so that T1 renewal and T2 rebind requests fail silently.
8. Wait for the address to disappear from `veth-dhcp0` (poll up to 150 s — the 120 s lease plus margin for event processing and reconciliation).
9. Verify `veth-dhcp0` has no IPv4 address in the `10.99.1.` range.
10. Restart dnsmasq on `veth-dhcp1` with the same DHCP range and lease time.
11. Wait for a DHCP address to reappear on `veth-dhcp0` (poll up to 30 s).
12. Verify `veth-dhcp0` has an address in the `10.99.1.` range.

## Depends on
- SPEC-401 (DHCPv4 factory — provides the LeaseExpired event)
- SPEC-403 (Daemon — factory lifecycle management)
- SPEC-010 (Daemon test harness)

## Verification
Run `make integration-test SPEC=407`. Note: this test takes ~2-3 minutes due to the minimum dnsmasq lease time.

## Acceptance criteria
```gherkin
Feature: DHCPv4 lease expiry handling
  Scenario: Daemon removes address when lease expires
    Given a namespace with an active DHCP lease on veth-dhcp0
    And the DHCP server is killed so renewal/rebind fails
    When the lease expires (120 seconds)
    Then the daemon receives LeaseExpired from the factory
    And re-reconciliation removes the DHCP address from veth-dhcp0
    And veth-dhcp0 has no address in the DHCP range

  Scenario: Factory re-acquires lease after expiry
    Given a namespace where the DHCP lease has expired
    And the DHCP server is restarted
    When the factory completes a new DHCP handshake
    Then a LeaseAcquired event is sent
    And re-reconciliation applies the new address to veth-dhcp0

Feature: End-to-end lease expiry and re-acquisition
  Scenario: Address is removed when DHCP lease expires and restored when server returns
    Given a namespace with veth pair "veth-dhcp0"/"veth-dhcp1"
    And dnsmasq serving 10.99.1.100-10.99.1.200 with a 120-second lease on veth-dhcp1
    And the daemon is running with a DHCP policy for veth-dhcp0
    And veth-dhcp0 has acquired an address in the 10.99.1.0/24 range
    When dnsmasq is killed
    And the 120-second lease expires without renewal or rebind
    Then veth-dhcp0 has no address in the 10.99.1.0/24 range
    When dnsmasq is restarted with the same configuration
    Then veth-dhcp0 acquires a new address in the 10.99.1.0/24 range within 30 seconds
```
