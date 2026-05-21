# SPEC-010: Daemon-Mode Test Harness

## What
Extend `tests/helpers.sh` with higher-level functions for daemon-mode integration tests. These helpers encapsulate the boilerplate that every daemon test needs: binary resolution, temp directory setup, daemon lifecycle (start/stop/restart), journal directory setup, and polling helpers for async operations like DHCP lease acquisition.

Individual stories that need daemon-mode testing depend on this story and write concise test scripts using these helpers, instead of duplicating 30+ lines of setup boilerplate per test.

## Why
Without shared daemon-mode helpers, every story that needs integration testing with the daemon must duplicate the same boilerplate: resolve binary paths, check binaries exist, create temp directories, start the daemon, wait for the socket, set up EXIT traps, etc. This creates two problems:

1. **Duplication**: each test script repeats ~35 lines of identical setup code.
2. **Centralization pressure**: to avoid duplication, all daemon-mode tests get crammed into a single story (SPEC-600), which becomes too large for the factory to process in one session and delays test feedback until the end of the project.

By providing daemon-mode helpers alongside the existing namespace helpers, each story can include its own integration tests with minimal boilerplate, catching bugs at the point they are introduced rather than deferring all integration testing to the end.

## User interaction
Test script authors source `helpers.sh` and call the new helpers:

```bash
#!/bin/bash
# 353-external-change-mtu.sh -- Verify daemon detects external MTU change.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

require_binaries
netns_setup "$@"
daemon_test_setup
setup_journal

create_veth veth-e2e0 veth-e2e1
start_daemon

cat > "$POLICY_DIR/static.yaml" <<EOF
kind: policy
name: test-static
selector:
  name: veth-e2e0
state:
  mtu: 1400
EOF

"$NETFYR_BIN" apply "$POLICY_DIR/static.yaml"

ip link set veth-e2e0 mtu 1500
sleep 1

LATEST=$("$NETFYR_BIN" history -n 1 -o json | jq '.[0]')
assert_eq "$(echo "$LATEST" | jq -r '.trigger.type')" "external_change"

echo "PASS: 353-external-change-mtu"
```

Compare with the current pattern which needs ~35 lines of boilerplate before the test logic begins.

## Implementation details
- Crate: (none -- shell infrastructure only)
- Files: `tests/helpers.sh` (additions to existing file)
- Dependencies (external crates): none

### New helper functions

All new functions are added to `tests/helpers.sh` alongside the existing helpers.

#### `require_binaries`

Resolves `NETFYR_BIN` and `NETFYR_DAEMON_BIN` from environment or default paths, then validates both exist and are executable. Exits 1 if either is missing.

```bash
require_binaries() {
    NETFYR_BIN="${NETFYR_BIN:-$SCRIPT_DIR/../target/debug/netfyr}"
    NETFYR_DAEMON_BIN="${NETFYR_DAEMON_BIN:-$SCRIPT_DIR/../target/debug/netfyr-daemon}"

    if [[ ! -x "$NETFYR_BIN" ]]; then
        echo "FAIL: netfyr binary not found at $NETFYR_BIN" >&2
        exit 1
    fi
    if [[ ! -x "$NETFYR_DAEMON_BIN" ]]; then
        echo "FAIL: netfyr-daemon binary not found at $NETFYR_DAEMON_BIN" >&2
        exit 1
    fi
}
```

#### `daemon_test_setup`

Creates a temporary directory with socket and policy subdirectories, exports environment variables, and registers an EXIT trap that cleans up the daemon, dnsmasq, and temp directory.

After this call, the following variables are available:
- `TMPDIR_TEST` -- root temp directory for this test
- `SOCKET_PATH` -- path to the daemon socket (also exported as `NETFYR_SOCKET_PATH`)
- `POLICY_DIR` -- path to the policy directory (also exported as `NETFYR_POLICY_DIR`)

Since `NETFYR_SOCKET_PATH` and `NETFYR_POLICY_DIR` are exported, the `netfyr` CLI and `netfyr-daemon` binary pick them up automatically. Test scripts use `"$NETFYR_BIN" apply ...` directly without specifying paths.

```bash
daemon_test_setup() {
    TMPDIR_TEST=$(mktemp -d)
    SOCKET_PATH="$TMPDIR_TEST/netfyr.sock"
    POLICY_DIR="$TMPDIR_TEST/policies"
    mkdir -p "$POLICY_DIR"

    export NETFYR_SOCKET_PATH="$SOCKET_PATH"
    export NETFYR_POLICY_DIR="$POLICY_DIR"

    trap '_daemon_test_cleanup' EXIT
}

_daemon_test_cleanup() {
    kill "${DAEMON_PID:-}" 2>/dev/null || true
    wait "${DAEMON_PID:-}" 2>/dev/null || true
    kill_dnsmasq
    cleanup
    rm -rf "${TMPDIR_TEST:-}"
}
```

#### `setup_journal`

Creates a journal subdirectory and exports `NETFYR_JOURNAL_DIR`. Must be called after `daemon_test_setup`.

```bash
setup_journal() {
    JOURNAL_DIR="$TMPDIR_TEST/journal"
    mkdir -p "$JOURNAL_DIR"
    export NETFYR_JOURNAL_DIR="$JOURNAL_DIR"
}
```

#### `start_daemon [ENV_PAIRS...]`

Starts the daemon in the background with the exported environment variables. Accepts optional extra environment variable assignments (e.g., `RUST_LOG=netfyr_daemon=debug`). Waits up to 5 seconds for the socket to appear. Sets `DAEMON_PID`. Exits 1 if the socket does not appear.

The daemon's stderr can optionally be captured to a file by setting `DAEMON_STDERR=/path/to/file` before calling.

```bash
start_daemon() {
    local daemon_stderr="${DAEMON_STDERR:-/dev/null}"

    env "$@" \
        NETFYR_SOCKET_PATH="$SOCKET_PATH" \
        NETFYR_POLICY_DIR="$POLICY_DIR" \
        ${NETFYR_JOURNAL_DIR:+NETFYR_JOURNAL_DIR="$NETFYR_JOURNAL_DIR"} \
        "$NETFYR_DAEMON_BIN" 2>"$daemon_stderr" &
    DAEMON_PID=$!

    local i
    for i in $(seq 1 50); do
        [[ -S "$SOCKET_PATH" ]] && return 0
        sleep 0.1
    done
    echo "FAIL: daemon socket did not appear at $SOCKET_PATH" >&2
    exit 1
}
```

#### `stop_daemon`

Kills the daemon and waits for it to exit. Clears `DAEMON_PID`. Removes the socket file so a subsequent `start_daemon` can create a fresh one.

```bash
stop_daemon() {
    if [[ -n "${DAEMON_PID:-}" ]]; then
        kill "$DAEMON_PID" 2>/dev/null || true
        wait "$DAEMON_PID" 2>/dev/null || true
        DAEMON_PID=""
    fi
    rm -f "$SOCKET_PATH"
}
```

#### `restart_daemon [ENV_PAIRS...]`

Stops the current daemon and starts a new one with the same directories. Passes extra env vars to the new daemon instance.

```bash
restart_daemon() {
    stop_daemon
    start_daemon "$@"
}
```

#### `wait_for_address IFACE PATTERN TIMEOUT_SECS`

Polls `ip addr show IFACE` until a line matching PATTERN appears, or times out. PATTERN is a grep-compatible string (e.g., `10.99.0.` or `inet 10.99.1.`). Exits 1 on timeout.

```bash
wait_for_address() {
    local iface="$1" pattern="$2" timeout="$3"
    local deadline=$((SECONDS + timeout))
    while (( SECONDS < deadline )); do
        if ip addr show dev "$iface" 2>/dev/null | grep -q "$pattern"; then
            return 0
        fi
        sleep 0.1
    done
    echo "FAIL: address matching '$pattern' did not appear on $iface within ${timeout}s" >&2
    exit 1
}
```

#### `wait_for_no_address IFACE PATTERN TIMEOUT_SECS`

Polls `ip addr show IFACE` until no line matches PATTERN, or times out. Exits 1 on timeout.

```bash
wait_for_no_address() {
    local iface="$1" pattern="$2" timeout="$3"
    local deadline=$((SECONDS + timeout))
    while (( SECONDS < deadline )); do
        if ! ip addr show dev "$iface" 2>/dev/null | grep -q "$pattern"; then
            return 0
        fi
        sleep 0.1
    done
    echo "FAIL: address matching '$pattern' still present on $iface after ${timeout}s" >&2
    exit 1
}
```

#### `setup_dhcp_topology CLIENT_VETH SERVER_VETH SERVER_IP RANGE_START RANGE_END [LEASE_TIME]`

Convenience function that creates a veth pair, assigns the server IP, and starts dnsmasq. LEASE_TIME defaults to 120. Encapsulates the common 3-step DHCP test setup into one call.

```bash
setup_dhcp_topology() {
    local client_veth="$1" server_veth="$2"
    local server_ip="$3" range_start="$4" range_end="$5"
    local lease_time="${6:-120}"

    create_veth "$client_veth" "$server_veth"
    add_address "$server_veth" "${server_ip}/24"
    start_dnsmasq "$server_veth" "$server_ip" "$range_start" "$range_end" "$lease_time"
}
```

### Before and after comparison

**Before** (current pattern, ~35 lines of boilerplate per test):

```bash
#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

NETFYR_BIN="${NETFYR_BIN:-$SCRIPT_DIR/../target/debug/netfyr}"
NETFYR_DAEMON_BIN="${NETFYR_DAEMON_BIN:-$SCRIPT_DIR/../target/debug/netfyr-daemon}"
if [[ ! -x "$NETFYR_BIN" ]]; then
    echo "FAIL: netfyr binary not found" >&2; exit 1
fi
if [[ ! -x "$NETFYR_DAEMON_BIN" ]]; then
    echo "FAIL: netfyr-daemon binary not found" >&2; exit 1
fi

netns_setup "$@"

TMPDIR_TEST=$(mktemp -d)
trap 'kill "${DAEMON_PID:-}" 2>/dev/null; kill_dnsmasq; cleanup; rm -rf "$TMPDIR_TEST"' EXIT
SOCKET_PATH="$TMPDIR_TEST/netfyr.sock"
POLICY_DIR="$TMPDIR_TEST/policies"
mkdir -p "$POLICY_DIR"

NETFYR_SOCKET_PATH="$SOCKET_PATH" \
NETFYR_POLICY_DIR="$POLICY_DIR" \
    "$NETFYR_DAEMON_BIN" &
DAEMON_PID=$!
for i in $(seq 1 50); do
    [[ -S "$SOCKET_PATH" ]] && break
    sleep 0.1
done
if [[ ! -S "$SOCKET_PATH" ]]; then
    echo "FAIL: daemon socket did not appear" >&2; exit 1
fi

# ... actual test logic starts here ...
```

**After** (with harness, 6 lines of setup):

```bash
#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/helpers.sh"

require_binaries
netns_setup "$@"
daemon_test_setup
start_daemon

# ... actual test logic starts here ...
```

### Backward compatibility

Existing test scripts (e.g., `401-dhcpv4-lease.sh`, `403-daemon-static.sh`) are not modified by this story. They continue to use the inline boilerplate pattern and work as-is. The new helpers are purely additive. Future stories and any rewrites of existing tests should use the new helpers.

## Depends on
- SPEC-001 (existing helpers.sh and test infrastructure)

## Verification
Run `make integration-test` to verify existing tests still pass -- this story only adds new functions to `helpers.sh` and does not modify existing functions. Since no test scripts use the new helpers yet (they will be used by subsequent stories), the verification is that existing tests are unaffected.

## Acceptance criteria
```gherkin
Feature: Daemon-mode test harness helpers
  Scenario: require_binaries resolves and validates CLI binaries
    Given helpers.sh is sourced in a test script
    When require_binaries is called
    Then NETFYR_BIN is set to $SCRIPT_DIR/../target/debug/netfyr (or env override)
    And NETFYR_DAEMON_BIN is set to $SCRIPT_DIR/../target/debug/netfyr-daemon (or env override)
    And if either binary is missing the script exits with code 1

  Scenario: daemon_test_setup creates temp directories and exports env vars
    Given helpers.sh is sourced and netns_setup has run
    When daemon_test_setup is called
    Then TMPDIR_TEST is a new temporary directory
    And SOCKET_PATH and NETFYR_SOCKET_PATH point to $TMPDIR_TEST/netfyr.sock
    And POLICY_DIR and NETFYR_POLICY_DIR point to $TMPDIR_TEST/policies/
    And an EXIT trap is registered that kills the daemon and dnsmasq and removes temp files

  Scenario: setup_journal creates journal directory
    Given daemon_test_setup has been called
    When setup_journal is called
    Then JOURNAL_DIR and NETFYR_JOURNAL_DIR point to $TMPDIR_TEST/journal/
    And the directory exists

  Scenario: start_daemon starts the daemon and waits for socket
    Given daemon_test_setup has been called
    When start_daemon is called
    Then the daemon process is started in the background
    And DAEMON_PID is set
    And the function returns after the socket file appears (up to 5s)

  Scenario: start_daemon fails if socket does not appear
    Given daemon_test_setup has been called
    And the daemon binary exits immediately without creating a socket
    When start_daemon is called
    Then the script exits with code 1 and a FAIL message

  Scenario: start_daemon passes extra environment variables
    Given daemon_test_setup has been called
    When start_daemon RUST_LOG=netfyr_daemon=debug is called
    Then the daemon runs with RUST_LOG=netfyr_daemon=debug in its environment

  Scenario: stop_daemon stops the daemon cleanly
    Given start_daemon has been called
    When stop_daemon is called
    Then the daemon process is killed and waited for
    And DAEMON_PID is cleared
    And the socket file is removed

  Scenario: restart_daemon restarts with same directories
    Given start_daemon has been called and a policy applied
    When restart_daemon is called
    Then the old daemon is stopped
    And a new daemon is started with the same POLICY_DIR and SOCKET_PATH
    And the new daemon reloads persisted policies

  Scenario: wait_for_address polls until address appears
    Given an interface veth0 exists
    When wait_for_address veth0 "10.99.0." 10 is called
    And an address matching 10.99.0.* appears within 10 seconds
    Then the function returns 0

  Scenario: wait_for_address times out
    Given an interface veth0 exists with no addresses
    When wait_for_address veth0 "10.99.0." 1 is called
    And no matching address appears within 1 second
    Then the script exits with code 1

  Scenario: wait_for_no_address polls until address disappears
    Given an interface veth0 has address 10.99.0.1/24
    When wait_for_no_address veth0 "10.99.0." 10 is called
    And the address is removed within 10 seconds
    Then the function returns 0

  Scenario: setup_dhcp_topology creates veth pair with DHCP server
    Given helpers.sh is sourced and netns_setup has run
    When setup_dhcp_topology veth-dhcp0 veth-dhcp1 10.99.1.1 10.99.1.100 10.99.1.200 is called
    Then veth-dhcp0 and veth-dhcp1 exist and are up
    And veth-dhcp1 has address 10.99.1.1/24
    And dnsmasq is running on veth-dhcp1 serving 10.99.1.100-10.99.1.200

  Scenario: EXIT trap cleans up all resources
    Given daemon_test_setup, start_daemon, and start_dnsmasq were called
    When the script exits (normally or on error)
    Then the daemon process is killed
    And all dnsmasq processes are killed
    And the temp directory is removed
```
