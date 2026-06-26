# SPEC-408: DHCPv4 Renewal Stability

## What
Ensure that DHCP lease renewals with identical parameters produce no spurious diffs or duplicate journal entries. This requires the diff engine to use schema-defined comparison keys (`x-netfyr-comparison-keys`) when comparing list fields, so that address lifetime changes (`valid_lft`, `preferred_lft`) during renewal are not treated as address changes.

## Why
DHCP renewals happen periodically (at T1, typically 50% of lease time). Each renewal refreshes the lease timing but usually keeps the same IP, gateway, and DNS servers. Without comparison-key-aware diffing, every renewal generates a spurious remove+add cycle on the address field (because `valid_lft` changed), which produces noisy journal entries and potentially causes brief address removal on the interface.

## Implementation details
- Crates: `netfyr-reconcile` (diff engine), `netfyr-state` (schema registry)
- Files: `netfyr-reconcile/src/diff.rs`, `netfyr-state/src/schema.rs`

### Diff engine changes

The `generate_diff()` function in `diff.rs` must check `x-netfyr-comparison-keys` on list fields via the `SchemaRegistry`. When comparing a list field:

1. Query `SchemaRegistry::comparison_keys(entity_type, field_name)`.
2. If `Some(keys)` is returned: match list elements by extracting only the key fields from each element. Two elements with the same key values are considered the same item regardless of other fields.
3. If `None`: use full-value equality (existing behavior).

The `addresses` field inside the `ipv4` sub-object in `ip.json` already has `"x-netfyr-comparison-keys": ["address"]`. This means `{"address": "10.0.1.50/24", "valid_lft": 3600}` and `{"address": "10.0.1.50/24", "valid_lft": 1800}` are the same element — no diff.

### Schema registry

`SchemaRegistry` must expose:
```rust
pub fn comparison_keys(&self, entity_type: &str, field_name: &str) -> Option<Vec<String>>;
```

This reads the `x-netfyr-comparison-keys` annotation from the field's JSON schema definition.

## Integration test infrastructure

### Test scenario: DHCP renewal produces no spurious diff (`408-dhcpv4-renewal-no-spurious-diff.sh`)
1. Set up DHCP topology with a short lease time (120s, T1 at ~60s).
2. Start daemon with journal enabled.
3. Apply DHCP policy and wait for initial lease.
4. Record the number of journal entries after initial acquisition.
5. Wait for T1 renewal to occur (~60s).
6. Check that no new journal entries with non-empty diffs were created after the renewal.

### Test scenario: DHCP renewal no double-count (`408-dhcpv4-renewal-no-double-count.sh`)
1. Set up DHCP topology and acquire a lease.
2. Wait for a renewal.
3. Verify that renewal entries appear distinct (no duplicate history entries for the same event).

## Depends on
- SPEC-203 (Diff generation — `x-netfyr-comparison-keys` feature)
- SPEC-401 (DHCPv4 factory — provides LeaseRenewed events)
- SPEC-010 (Daemon test harness)

## Verification
Run `make integration-test SPEC=408`.

## Acceptance criteria
```gherkin
Feature: DHCP renewal produces no spurious diff
  Scenario: Renewal with identical address produces no diff
    Given a namespace with an active DHCP lease on veth-dhcp0
    And the journal has N entries after initial lease acquisition
    When T1 renewal occurs with the same IP, gateway, and DNS
    Then no new journal entries with non-empty diffs are created
    And the address remains on veth-dhcp0 without interruption

  Scenario: Renewal with changed address produces a diff
    Given a namespace with an active DHCP lease (IP 10.99.1.100)
    When renewal assigns a different IP (10.99.1.101)
    Then a journal entry with a diff is created showing the address change

Feature: DHCP renewal no double-count
  Scenario: Renewals with no effective change do not produce duplicate history entries
    Given a namespace with an active DHCP lease
    When the lease is renewed with no effective change
    Then no duplicate history entries are produced
```
