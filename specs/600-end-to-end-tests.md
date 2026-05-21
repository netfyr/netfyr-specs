# SPEC-600: Cross-Cutting Integration Tests

## What
A suite of cross-cutting shell integration tests that exercise interactions between 3+ feature areas simultaneously. Unlike per-story tests (which verify a single feature), these tests combine multiple subsystems in a single scenario -- for example, DHCP and static policies coexisting on different interfaces while verifying reconciliation, journaling, and CLI output together.

Individual feature tests belong in their own story specs (see SPEC-010 for the daemon test harness). SPEC-600 is reserved for scenarios that cannot be attributed to a single story because they span multiple feature areas and would be artificial to split.

## Why
Per-story shell tests verify that individual features work, and each story owns its own integration tests using the SPEC-010 daemon test harness. However, some scenarios are inherently cross-cutting: they exercise the interaction between 3+ feature areas (e.g., DHCP factory + static policy reconciliation + journal + CLI history) in a single workflow. These scenarios cannot be meaningfully attributed to any single story, so they live here.

## User interaction
Developers run cross-cutting tests the same way as all other shell integration tests:

```bash
# Run all integration tests (including cross-cutting)
make integration-test

# Run a single cross-cutting test
bash tests/600-e2e-dhcp-and-static.sh
```

## Implementation details
- Crate: (none -- test-only story, no Rust code changes)
- Files: `tests/600-e2e-*.sh` (shell test scripts only)
- Dependencies (external crates): none

### Common test structure

Cross-cutting tests use the SPEC-010 daemon test harness helpers for setup boilerplate. Each test script follows this pattern:

```bash
#!/bin/bash
# 600-e2e-description.sh -- Cross-cutting: <what this tests>.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

require_binaries
netns_setup "$@"
daemon_test_setup
setup_journal

# Set up network topology (veth pairs, addresses, dnsmasq as needed)
# ...

start_daemon

# Write policies, apply, verify
# ...

echo "PASS: 600-e2e-description"
```

### Test scenarios

#### 2. DHCP and static coexistence (`600-e2e-dhcp-and-static.sh`)
Simulates a system with a DHCP-configured interface alongside a statically configured one:
1. Create two veth pairs: `veth-static0`/`veth-static1` and `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24` and start dnsmasq serving `10.99.1.100-10.99.1.200`. The `start_dnsmasq` helper must record the PID so `kill_dnsmasq` can stop it in the EXIT trap.
3. Write two policy files: a static policy for `veth-static0` (mtu=1400, address `10.99.0.1/24`) and a DHCP policy for `veth-dhcp0`.
4. Start the daemon and apply both policies.
5. Wait for the DHCP lease (poll up to 10 s).
6. Verify `veth-static0` has mtu=1400 and address `10.99.0.1/24`.
7. Verify `veth-dhcp0` has an address in the `10.99.1.0/24` range.
8. Verify neither interface's configuration interferes with the other.
9. Set `NETFYR_JOURNAL_DIR` to a temp directory (or ensure it was set before step 4).
10. Run `netfyr history -n 5` and verify that a DHCP lease entry shows `dhcp-acquire` in the TRIGGER column.

## Depends on
- SPEC-001 (test infrastructure, helpers.sh, Makefile)
- SPEC-010 (daemon test harness)
- SPEC-103 (backend apply -- needed for static policies to take effect)
- SPEC-201 (reconciliation -- merges multiple policies)
- SPEC-301 (CLI apply -- the command being tested)
- SPEC-302 (CLI query -- used for verification)
- SPEC-351 (journal infrastructure -- needed for journal verification)
- SPEC-352 (history CLI -- needed for history verification)
- SPEC-401 (DHCP factory -- needed for DHCP side of the test)
- SPEC-403 (daemon -- needed for daemon-mode testing)

## Integration test infrastructure
This story produces only shell test scripts -- no Rust code. All tests are shell scripts in `tests/`.

Shell test script rules (from SPEC-001):
- **Naming**: `600-e2e-description.sh` -- the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure. Never wrap `netns_setup` or `start_dnsmasq` with `|| exit 0`.
- **Binary path**: locate binaries via `require_binaries` from SPEC-010 helpers.
- **Helpers**: source `tests/helpers.sh` which provides `netns_setup`, `create_veth`, `add_address`, `start_dnsmasq`, `kill_dnsmasq`, `cleanup`, assertion functions, and the SPEC-010 daemon test harness helpers (`require_binaries`, `daemon_test_setup`, `setup_journal`, `start_daemon`, `stop_daemon`, `restart_daemon`, `wait_for_address`, `wait_for_no_address`, `setup_dhcp_topology`).
- **No process leaks**: every test script must kill all background processes it started (daemon, dnsmasq, etc.) in its EXIT trap. The `daemon_test_setup` helper registers a cleanup trap automatically.

## Verification
Run `make integration-test SPEC=600` to execute the cross-cutting shell integration test. The test must pass. Since this story produces no Rust code, `cargo test` is still run (to verify no regressions) but the primary verification is `make integration-test`.

## Acceptance criteria
```gherkin
Feature: End-to-end DHCP and static coexistence
  Scenario: DHCP and static policies on different interfaces do not interfere
    Given a namespace with veth pairs for static and DHCP
    And dnsmasq serving 10.99.1.100-10.99.1.200 on the DHCP server end
    And the daemon is running
    And a static policy for veth-static0 and a DHCP policy for veth-dhcp0
    When both policies are applied
    Then veth-static0 has mtu=1400 and address 10.99.0.1/24
    And veth-dhcp0 has an address in the 10.99.1.0/24 range
    And neither interface's configuration is affected by the other
    And `netfyr history` shows a DHCP lease entry with TRIGGER "dhcp-acquire"
```
