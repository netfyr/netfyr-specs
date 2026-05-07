# SPEC-406: Non-root Socket Authorization

## What

Allow non-root users to call read-only Varlink methods on the daemon
socket. Write methods that mutate system state (`SubmitPolicies`, and
`Revert` when `dry_run` is false) still require uid 0. All other
methods (`Query`, `DryRun`, `GetStatus`, `GetHistory`,
`GetJournalEntry`, `GetShowInfo`, and `Revert` with `dry_run: true`)
are permitted for any uid.

## Why

Non-root users need to inspect network state (`netfyr query`,
`netfyr show`, `netfyr history`, `netfyr diagnose`) without sudo.
Restricting all methods to root forces unnecessary privilege escalation
for read-only operations. A per-method authorization check keeps the
security boundary tight while making the CLI usable for non-privileged
operators.

## Implementation details

- Crate: `netfyr-daemon`
- Files:
  - `crates/netfyr-daemon/src/server.rs`
- Dependencies: none new

### Socket permissions

The daemon creates its Unix socket at `/run/netfyr/netfyr.sock` with
mode `0o666` (world-accessible). Access control is enforced at the
method level, not at the socket level.

### Authorization function

A `requires_root(method, params)` function inspects each incoming
request and returns `true` if the method requires root (uid 0):

```rust
fn requires_root(method: &str, params: &serde_json::Value) -> bool {
    match method {
        "io.netfyr.SubmitPolicies" => true,
        "io.netfyr.Revert" => {
            !params
                .get("dry_run")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
        }
        _ => false,
    }
}
```

### Authorization table

| Method             | Root required? | Rationale |
|--------------------|---------------|-----------|
| `SubmitPolicies`   | Yes           | Mutates system network state |
| `Revert`           | When `dry_run` is false | Mutates system network state; dry-run is read-only |
| `Query`            | No            | Reads live kernel state |
| `DryRun`           | No            | Computes diff without applying |
| `GetStatus`        | No            | Reads daemon status |
| `GetHistory`       | No            | Reads journal entries |
| `GetJournalEntry`  | No            | Reads a single journal entry |
| `GetShowInfo`      | No            | Reads combined state view |

### Peer credential check

Before dispatching a request, the server retrieves the peer uid from
the Unix socket using `UCred`. If `requires_root()` returns `true` and
the peer uid is not 0, the server returns a `PermissionDenied` Varlink
error without executing the method:

```json
{
  "error": "io.netfyr.PermissionDenied",
  "parameters": {"reason": "method io.netfyr.SubmitPolicies requires root"}
}
```

## Depends on

- SPEC-403 (daemon event loop and socket creation)
- SPEC-404 (Varlink API — defines the methods and error types)

## Acceptance criteria

```gherkin
Feature: Non-root socket authorization

  Scenario: Non-root user calls Query
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a Query request
    Then the daemon returns the query results
    And no PermissionDenied error is returned

  Scenario: Non-root user calls GetStatus
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a GetStatus request
    Then the daemon returns the daemon status

  Scenario: Non-root user calls GetHistory
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a GetHistory request
    Then the daemon returns the history entries

  Scenario: Non-root user calls GetShowInfo
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a GetShowInfo request
    Then the daemon returns the show info

  Scenario: Non-root user calls Revert with dry_run true
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a Revert request with dry_run=true
    Then the daemon returns the dry-run diff
    And no PermissionDenied error is returned

  Scenario: Non-root user calls SubmitPolicies
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a SubmitPolicies request
    Then the daemon returns a PermissionDenied error
    And the error reason mentions "requires root"

  Scenario: Non-root user calls Revert without dry_run
    Given the daemon is running
    And a non-root user connects to the socket
    When the user sends a Revert request with dry_run=false
    Then the daemon returns a PermissionDenied error

  Scenario: Root user calls SubmitPolicies
    Given the daemon is running
    And a root user connects to the socket
    When the user sends a SubmitPolicies request
    Then the request is processed normally
    And no PermissionDenied error is returned
```
