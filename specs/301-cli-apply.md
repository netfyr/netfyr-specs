# SPEC-301: CLI Apply Command

## What
Implement the `netfyr apply [path]...` CLI command. This command loads policy definitions from YAML files or directories, and either applies them directly (daemon-free mode) or submits them to the daemon (daemon mode). It supports a `--dry-run` flag to preview changes without applying. When invoked without path arguments, it defaults to `/etc/netfyr/policies/` (overridable via the `NETFYR_APPLY_DEFAULT_DIR` environment variable).

### Two runtime modes

The CLI automatically detects which mode to use:

1. **Daemon-free mode** (daemon not running): The CLI loads policies, runs the reconciliation engine, queries the current system state via the backend, generates a diff, and applies the changes directly. Only static policies are supported -- if any DHCP policy is present, the CLI fails with an error instructing the user to start the daemon.

2. **Daemon mode** (daemon running): The CLI loads policies from YAML files and submits them to the daemon via Varlink (SPEC-404). The daemon reconciles all policies (static + DHCP), applies the effective state, and returns the result. Replace-all semantics: each `netfyr apply` replaces the daemon's entire policy set.

Mode detection: the CLI reads the socket path from the `NETFYR_SOCKET_PATH` environment variable, defaulting to `/run/netfyr/netfyr.sock` if unset. It attempts to connect to that socket. If the connection succeeds, daemon mode is used. If it fails (socket not found or connection refused), daemon-free mode is used. The environment variable override is essential for integration tests, which run in user namespaces where `/run/netfyr/` is not writable.

## Why
`netfyr apply` is the primary user-facing command and the core workflow. It implements a simple mental model: "make the system look like this." The two-mode design keeps simple cases simple (no daemon needed for static configs on servers) while supporting dynamic factories (DHCP) when the daemon is running. The auto-detection means users always run the same command -- `netfyr apply` does the right thing.

## User interaction

### Basic usage
```bash
# Apply all policies in the default directory (/etc/netfyr/policies/)
netfyr apply

# Apply a single policy file
netfyr apply /etc/netfyr/policies/eth0.yaml

# Apply all policies in a directory
netfyr apply /etc/netfyr/policies/

# Apply multiple paths
netfyr apply /etc/netfyr/policies/eth0.yaml /etc/netfyr/policies/dns.yaml

# Preview changes without applying
netfyr apply --dry-run /etc/netfyr/policies/

# Override default policy directory
NETFYR_APPLY_DEFAULT_DIR=/opt/netfyr/policies netfyr apply
```

### Output format

```
# Successful apply (daemon-free mode):
Applied 3 changes (2 entities modified, 1 entity added).
  ~ ethernet eth0: mtu 1500 -> 9000
  ~ ethernet eth0: +ipv4.addresses 10.0.1.51/24
  + ethernet eth1: created

# No changes needed:
No changes needed. System is already in desired state.

# DHCP policy without daemon:
Error: policy "eth0-dhcp" uses factory "dhcpv4"/"ipv6auto" which requires the netfyr daemon.
Start the daemon with: systemctl start netfyr

# Daemon mode:
Submitted 3 policies to daemon. Applied 2 changes.
  ~ ethernet eth0: mtu 1500 -> 9000
  + ethernet eth1: created (DHCP lease acquired: ipv4.addresses [10.0.1.50/24])

# Partial failure:
Applied 2 of 3 changes. 1 failed.
  ~ ethernet eth0: mtu 1500 -> 9000
  ~ ethernet eth0: +ipv4.addresses 10.0.1.51/24
  x ethernet eth99: failed -- interface not found

# Conflicts detected:
Warning: 1 field conflict detected. Conflicting fields were not applied.
  ethernet eth0 mtu: policy "team-a" sets 9000, policy "team-b" sets 1500 (both priority 100)
Applied 2 changes (1 entity modified).
  ~ ethernet eth0: +ipv4.addresses 10.0.1.51/24
  ~ dns global: +ipv4.dns_servers 10.0.1.2

# Dry-run:
Dry run: 2 changes would be applied.
  ~ ethernet eth0: mtu 1500 -> 9000
  + ethernet eth1: mtu 1500, ipv4.addresses [10.0.1.50/24]
```

Skipped operations (from `ApplyReport.skipped`) are not displayed. They represent internal backend decisions (e.g., idempotent no-ops for addresses already present or absent) that are not actionable by the user. Only succeeded (`~`, `+`, `-`) and failed (`x`) operations appear in the output.

### Exit codes
- `0`: All operations succeeded (or no changes needed).
- `1`: Partial failure (some operations succeeded, some failed) or conflicts detected.
- `2`: Total failure or fatal error (e.g., cannot parse YAML, cannot connect to netlink, DHCP policy without daemon).

## Implementation details
- Crate: `netfyr-cli`
- Files: `src/main.rs`, `src/apply.rs`
- Dependencies (external crates): `clap` (CLI argument parsing), `tokio` (async runtime), `anyhow` (error handling), `colored` (terminal colors)

### CLI argument parsing (`src/main.rs`)

Running `netfyr` without arguments must print usage help (listing available subcommands) and exit with code 2. This is the default behavior of clap when no subcommand is provided, using `SubcommandRequiredElseHelp`:

```rust
#[derive(Parser)]
#[command(name = "netfyr", about = "Declarative Linux network configuration")]
#[command(subcommand_required = true, arg_required_else_help = true)]
struct Cli {
    /// Control color output: auto (default), always, never.
    #[arg(long, global = true, default_value = "auto")]
    color: ColorMode,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Clone, ValueEnum)]
enum ColorMode {
    /// Enable colors when stdout is a TTY (default).
    Auto,
    /// Always enable colors, even when piped.
    Always,
    /// Disable colors.
    Never,
}

#[derive(Subcommand)]
enum Commands {
    /// Apply network policies to the system
    Apply(ApplyArgs),
    /// Query current system network state
    Query(QueryArgs),
}
```

### Global color behavior

The `--color` flag controls colored output for all subcommands. It is a global argument available on any subcommand (e.g., `netfyr apply --color=never ...`, `netfyr history --color=always`).

Color resolution logic:
1. If the `NO_COLOR` environment variable is set (any value, per https://no-color.org/), colors are disabled regardless of the `--color` flag.
2. Otherwise, `--color=auto` (default) enables colors when stdout is a TTY. `--color=always` forces colors. `--color=never` disables colors.

Colors are used for:
- Diff output in `apply`, `apply --dry-run`, `revert --dry-run`, and `history --show`: `+` lines/prefixes in green, `-` in red, `~` in yellow.
- The CHANGES column in `history` list output: `+` counts/prefixes in green, `-` in red, `~` in yellow.

Colors reinforce but never replace textual indicators. Output is always unambiguous without color.

#[derive(Args)]
struct ApplyArgs {
    /// Paths to YAML files or directories containing policies.
    /// Defaults to /etc/netfyr/policies/ if none given.
    paths: Vec<PathBuf>,

    /// Show what would change without applying
    #[arg(long)]
    dry_run: bool,
}
```

### Apply flow (`src/apply.rs`)

```rust
fn default_policy_dir() -> PathBuf {
    std::env::var("NETFYR_APPLY_DEFAULT_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("/etc/netfyr/policies"))
}

pub async fn run_apply(args: ApplyArgs) -> Result<ExitCode> {
    // 1. Load policies from paths (or default directory)
    let paths = if args.paths.is_empty() {
        vec![default_policy_dir()]
    } else {
        args.paths.clone()
    };
    let policy_set = load_policies(&paths)?;

    // 2. Detect mode: try connecting to daemon via Varlink
    let socket_path = std::env::var("NETFYR_SOCKET_PATH")
        .unwrap_or_else(|_| "/run/netfyr/netfyr.sock".to_string());
    if let Ok(client) = varlink_connect(&socket_path) {
        // Daemon mode
        return run_apply_daemon(client, policy_set, args.dry_run).await;
    }

    // Daemon-free mode
    // 3. Check for non-static policies
    if policy_set.iter().any(|p| p.factory_type != FactoryType::Static) {
        let dhcp_policies: Vec<_> = policy_set.iter()
            .filter(|p| p.factory_type != FactoryType::Static)
            .map(|p| &p.name)
            .collect();
        return Err(anyhow!(
            "policies {:?} use non-static factories which require the netfyr daemon.\n\
             Start the daemon with: systemctl start netfyr",
            dhcp_policies
        ));
    }

    // 4. Run reconciliation (static only)
    let reconciliation_result = reconcile(policy_set)?;

    // 5. Report conflicts (if any)
    if !reconciliation_result.conflicts.is_empty() {
        report_conflicts(&reconciliation_result.conflicts);
    }

    // 6. Query current system state
    let registry = create_backend_registry();
    let actual_state = registry.query_all().await?;

    // 7. Generate diff
    let diff = generate_diff(&reconciliation_result.effective_state, &actual_state);

    // 8. If dry-run, display and exit
    if args.dry_run {
        display_diff_report(&diff);
        let code = if diff.is_empty() { 0 } else { 1 };
        return Ok(ExitCode::from(code));
    }

    // 9. If no changes, exit
    if diff.is_empty() {
        println!("No changes needed. System is already in desired state.");
        return Ok(ExitCode::from(0));
    }

    // 10. Apply
    let report = registry.apply(&diff).await?;

    // 11. Display results
    display_apply_report(&report);

    // 12. Determine exit code
    Ok(exit_code_from_report(&report, &reconciliation_result.conflicts))
}

async fn run_apply_daemon(
    client: VarlinkClient,
    policy_set: PolicySet,
    dry_run: bool,
) -> Result<ExitCode> {
    if dry_run {
        let diff = client.dry_run(policy_set).await?;
        display_diff_report(&diff);
        let code = if diff.is_empty() { 0 } else { 1 };
        return Ok(ExitCode::from(code));
    }

    let result = client.submit_policies(policy_set).await?;
    display_apply_report(&result);
    Ok(exit_code_from_report(&result, &[]))
}
```

### Policy loading

1. For each path in `args.paths`:
   - If it's a file: parse the YAML file.
   - If it's a directory: recursively find all `.yaml` and `.yml` files and parse each.
2. For each YAML document:
   - If it has `kind: policy`: parse as a Policy definition. A policy has `selector:` (matching criteria) and `state:` (desired configuration) as separate sections.
   - If it has no `kind` field (bare shorthand): it has a `selector:` section and top-level state fields (e.g., `mtu`, `ipv4`, `ipv6`). Auto-wrap into a static policy with default priority (100). The policy name is derived from the filename (without extension).
3. Multi-document YAML files (separated by `---`) produce multiple policies.

### Error handling

- YAML parse errors: print the file path, line number, and error message. Exit code 2.
- Reconciliation errors: print the error. Exit code 2.
- Backend connection failure: print the error. Exit code 2.
- DHCP policy without daemon: print the error with instructions to start daemon. Exit code 2.
- Per-operation failures: continue and report. Exit code 1 (partial) or 2 (total failure).

## Depends on
- SPEC-007 (Policy types and parsing)
- SPEC-008 (Bare state shorthand auto-wrapping)
- SPEC-010 (daemon test harness)
- SPEC-103 (Backend apply implementation)
- SPEC-201 (Reconciliation engine)
- SPEC-203 (Diff generation)
- SPEC-404 (Varlink API for daemon mode)

## Integration test infrastructure
Integration tests are shell scripts in `tests/`. Each script uses `unshare --user --net` to create an unprivileged network namespace, sets up veth pairs, writes YAML policy files, runs `netfyr apply`, and verifies the kernel state with `ip` commands. No root required.

Shell test script rules (from SPEC-001):
- **Naming**: `301-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure. Never wrap `netns_setup` or `start_dnsmasq` with `|| exit 0`.
- **Binary path**: locate binaries via `SCRIPT_DIR/../target/debug/netfyr` (overridable with `NETFYR_BIN` env var). Check with `[[ ! -x "$NETFYR_BIN" ]]` and `exit 1` if missing.
- **Helpers**: source `tests/helpers.sh` which provides `netns_setup`, `create_veth`, `add_address`, `start_dnsmasq`, `cleanup`, and assertion functions.

### Daemon-mode test scenarios

Daemon-mode tests use the SPEC-010 harness (`require_binaries`, `daemon_test_setup`, `start_daemon`, etc.). Test scripts are named `301-daemon-description.sh`.

#### 1. Static policy apply and query (`301-daemon-static-apply.sh`)
Simulates a user configuring a static interface:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Write a static policy YAML setting `veth-e2e0` to mtu=1400 and ipv4={addresses: ["10.99.0.1/24"]}.
3. Start the daemon.
4. Run `netfyr apply` with the policy.
5. Verify with `ip link show veth-e2e0` that mtu is 1400.
6. Verify with `ip addr show veth-e2e0` that the address is present.
7. Run `netfyr query -s name=veth-e2e0 -o json` and verify the JSON output contains mtu=1400 and the address.

#### 6. Dry-run does not modify state (`301-daemon-dry-run.sh`)
Simulates a user previewing changes:
1. Create veth pair `veth-e2e0`/`veth-e2e1`.
2. Start the daemon.
3. Run `netfyr apply --dry-run policy.yaml` with a policy setting mtu=1400.
4. Verify `ip link show veth-e2e0` still shows the default mtu (not 1400).
5. Verify the dry-run output mentions the mtu change that would be applied.

#### 7. Apply directory of policies (`301-daemon-apply-directory.sh`)
Simulates a user with a policy directory (like `/etc/netfyr/policies/`):
1. Create two veth pairs: `veth-a0`/`veth-a1` and `veth-b0`/`veth-b1`.
2. Write two YAML files in a directory: one for `veth-a0` (mtu=1400) and one for `veth-b0` (mtu=1300).
3. Start the daemon.
4. Run `netfyr apply $POLICY_DIR/` (passing the directory).
5. Verify `veth-a0` has mtu=1400 and `veth-b0` has mtu=1300.

#### 8. Single address applied and preserved (`301-daemon-addr-single.sh`)
Verifies basic address application:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Write a policy with ipv4={addresses: ["10.99.0.1/24"]}.
4. Run `netfyr apply`.
5. Verify with `ip addr show veth-addr0` that `10.99.0.1/24` is present.
6. Verify with `netfyr query -s name=veth-addr0 -o json` that ipv4.addresses contains exactly `["10.99.0.1/24"]`.

#### 9. Five addresses applied in order (`301-daemon-addr-five.sh`)
Verifies that multiple addresses are applied and their order is preserved:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Write a policy with ipv4={addresses: ["10.99.0.1/24", "10.99.0.2/24", "10.99.0.3/24", "10.99.0.4/24", "10.99.0.5/24"]}.
4. Run `netfyr apply`.
5. Verify with `ip addr show veth-addr0` that all 5 addresses are present.
6. Verify with `netfyr query -s name=veth-addr0 -o json` that ipv4.addresses contains all 5 addresses in the same order as the YAML.

#### 10. Twenty addresses applied in order (`301-daemon-addr-twenty.sh`)
Stress test with many addresses:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Write a policy with ipv4={addresses: ["10.99.0.1/24" through "10.99.0.20/24"]}.
4. Run `netfyr apply`.
5. Verify with `ip addr show veth-addr0` that all 20 addresses are present.
6. Verify with `netfyr query -s name=veth-addr0 -o json` that ipv4.addresses contains all 20 addresses in the same order as the YAML.

#### 11. Address replacement (`301-daemon-addr-replace.sh`)
Verifies that replacing the address set works correctly:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Apply policy A with ipv4={addresses: ["10.99.0.1/24" through "10.99.0.5/24"]}.
4. Verify all 5 are present.
5. Apply policy B with ipv4={addresses: ["10.99.1.1/24" through "10.99.1.5/24"]}.
6. Verify with `ip addr show` that none of the old addresses (`10.99.0.*`) are present.
7. Verify with `netfyr query` that the new 5 addresses are present in the correct order.

#### 12. Idempotent address re-apply (`301-daemon-addr-idempotent.sh`)
Verifies that applying the same addresses twice is clean:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Apply a policy with ipv4={addresses: ["10.99.0.1/24" through "10.99.0.5/24"]}.
4. Verify all 5 are present in order.
5. Apply the exact same policy again.
6. Verify all 5 are still present in the same order.
7. Verify no duplicates (each address appears exactly once in `ip addr show`).

#### 13. Duplicate address in YAML is rejected (`301-daemon-addr-duplicate-reject.sh`)
Verifies that duplicate addresses in YAML produce a validation error:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Write a policy with ipv4={addresses: ["10.99.0.1/24", "10.99.0.2/24", "10.99.0.1/24"]} (duplicate).
4. Run `netfyr apply`.
5. Verify the exit code is non-zero (2 for validation error).
6. Verify the error output mentions duplicate address.
7. Verify `ip addr show veth-addr0` has no addresses (nothing was applied).

#### 14. Overlapping subnets (`301-daemon-addr-overlapping-subnets.sh`)
Verifies that multiple addresses on different subnets work:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Write a policy with ipv4={addresses: ["10.99.0.1/24", "10.99.1.1/24", "10.99.2.1/24"]}.
4. Run `netfyr apply`.
5. Verify all 3 addresses are present with `ip addr show`.
6. Verify order is preserved via `netfyr query`.

#### 15. Address removal via replace-all (`301-daemon-addr-removal.sh`)
Verifies that addresses are cleaned up when a policy with no addresses replaces one that had them:
1. Create veth pair `veth-addr0`/`veth-addr1`.
2. Start the daemon.
3. Apply a policy with mtu=1400 and ipv4={addresses: ["10.99.0.1/24", "10.99.0.2/24", "10.99.0.3/24"]}.
4. Verify all 3 addresses are present.
5. Apply a new policy with only mtu=1400 (no addresses field).
6. Verify all 3 addresses have been removed from the interface.
7. Verify mtu is still 1400 (only addresses were removed).

#### 60. Route idempotent re-apply (`301-daemon-route-idempotent.sh`)
Verifies that applying the same route twice is idempotent (no errors, no duplicates).

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=301` to execute this story's shell integration tests. All tests must pass. This is a required verification step — the story is not complete until shell tests pass.

## Acceptance criteria
```gherkin
Feature: netfyr apply CLI command (daemon-free mode)
  Scenario: Apply a single YAML policy file
    Given a valid YAML file "/tmp/eth0.yaml" with selector name=eth0 and state mtu=1500
    And the system interface eth0 exists with mtu=1500
    When the user runs "netfyr apply /tmp/eth0.yaml"
    Then the output says "No changes needed. System is already in desired state."
    And the exit code is 0

  Scenario: Apply a YAML file with changes needed
    Given a valid YAML file with selector name=eth0 and state mtu=9000
    And the system interface eth0 has mtu=1500
    When the user runs "netfyr apply /tmp/eth0.yaml"
    Then the output shows "Applied 1 change"
    And the output shows "mtu: 1500 -> 9000"
    And the system interface eth0 now has mtu=9000
    And the exit code is 0

  Scenario: Apply all files in a directory
    Given a directory "/tmp/policies/" containing "eth0.yaml" and "dns.yaml"
    When the user runs "netfyr apply /tmp/policies/"
    Then both policy files are loaded and reconciled
    And changes for both entities are applied

  Scenario: Bare state YAML is auto-wrapped into static policy
    Given a YAML file with no "kind" field, containing selector name=eth0 and state mtu=1500
    When the user runs "netfyr apply /tmp/eth0.yaml"
    Then the file is auto-wrapped into a static policy with default priority 100
    And the policy name is derived from the filename ("eth0")

  Scenario: DHCP policy without daemon fails with clear error
    Given a YAML file defining a dhcpv4 policy for eth0
    And the netfyr daemon is not running
    When the user runs "netfyr apply /tmp/eth0-dhcp.yaml"
    Then the output shows an error mentioning "requires the netfyr daemon"
    And the output includes "systemctl start netfyr"
    And the exit code is 2

  Scenario: Dry-run shows diff without applying
    Given a YAML file with selector name=eth0 and state mtu=9000
    And the system has eth0 with mtu=1500
    When the user runs "netfyr apply --dry-run /tmp/eth0.yaml"
    Then the output shows the diff (mtu: 1500 -> 9000)
    And the system mtu is still 1500

  Scenario: Dry-run with no changes needed
    Given a YAML file matching the current system state
    When the user runs "netfyr apply --dry-run /tmp/eth0.yaml"
    Then the output says "No changes needed"
    And the exit code is 0

  Scenario: Partial failure reports mixed results
    Given YAML files with selectors for eth0 (exists) and eth99 (does not exist)
    When the user runs "netfyr apply /tmp/policies/"
    Then the output shows the successful change for eth0
    And the output shows the failure for eth99
    And the exit code is 1

  Scenario: Total failure returns exit code 2
    Given a YAML file with selector name=eth99 (does not exist)
    When the user runs "netfyr apply /tmp/eth99.yaml"
    Then the output shows the failure
    And the exit code is 2

  Scenario: YAML parse error returns exit code 2
    Given an invalid YAML file with syntax errors
    When the user runs "netfyr apply /tmp/bad.yaml"
    Then the output shows the parse error with file path and line number
    And the exit code is 2

  Scenario: Conflicts are reported as warnings
    Given two YAML files where both set eth0 mtu at the same priority with different values
    When the user runs "netfyr apply /tmp/policies/"
    Then the output shows a conflict warning for eth0 mtu
    And the conflicting field is not applied
    And other non-conflicting changes are applied
    And the exit code is 1

  Scenario: No subcommand shows usage help
    When the user runs "netfyr" with no arguments
    Then the output shows usage help listing available subcommands (apply, query)
    And the exit code is 2

  Scenario: No path arguments uses default policy directory
    Given the directory /etc/netfyr/policies/ exists and contains valid YAML policies
    When the user runs "netfyr apply" with no arguments
    Then policies are loaded from /etc/netfyr/policies/
    And the apply proceeds normally

  Scenario: NETFYR_APPLY_DEFAULT_DIR overrides the default
    Given NETFYR_APPLY_DEFAULT_DIR is set to "/opt/netfyr/policies"
    And that directory contains valid YAML policies
    When the user runs "netfyr apply" with no arguments
    Then policies are loaded from /opt/netfyr/policies

  Scenario: Path does not exist shows error
    When the user runs "netfyr apply /nonexistent/path"
    Then the output shows "path not found: /nonexistent/path"
    And the exit code is 2

Feature: netfyr apply CLI command (daemon mode)
  Scenario: Apply submits policies to daemon when running
    Given the netfyr daemon is running and listening on /run/netfyr/netfyr.sock
    And a YAML file with selector name=eth0 and state mtu=9000
    When the user runs "netfyr apply /tmp/eth0.yaml"
    Then the CLI connects to the daemon via Varlink
    And submits all policies with replace-all semantics
    And the daemon reconciles and applies the changes
    And the output shows "Submitted 1 policy to daemon"

  Scenario: Daemon mode supports DHCP policies
    Given the netfyr daemon is running
    And a YAML file defining a dhcpv4 policy for eth0
    When the user runs "netfyr apply /tmp/eth0-dhcp.yaml"
    Then the CLI submits the DHCP policy to the daemon
    And the daemon starts a DHCP client on eth0
    And the exit code is 0

  Scenario: Dry-run in daemon mode asks daemon for diff
    Given the netfyr daemon is running
    And a YAML file with selector name=eth0 and state mtu=9000
    When the user runs "netfyr apply --dry-run /tmp/eth0.yaml"
    Then the CLI calls DryRun on the daemon via Varlink
    And the output shows the diff without applying

  Scenario: Replace-all semantics in daemon mode
    Given the netfyr daemon is running with previously submitted policies for eth0 and eth1
    And a YAML file with only a policy for eth0
    When the user runs "netfyr apply /tmp/eth0.yaml"
    Then the daemon replaces its entire policy set with just the eth0 policy
    And the eth1 policy is removed
    And reconciliation re-runs (eth1 state may be cleaned up)

Feature: Integration tests for CLI apply (shell scripts)
  Scenario: Apply static policy in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-test0"/"veth-test1" with default mtu 1500
    And a YAML file with selector name="veth-test0" and state mtu=1400
    When `netfyr apply policy.yaml` is run
    Then the exit code is 0
    And `ip link show veth-test0` shows mtu 1400

  Scenario: Apply with address in namespace
    Given a namespace with a veth pair "veth-test0"/"veth-test1"
    And a YAML file with selector name="veth-test0" and state mtu=1400, ipv4={addresses: ["10.99.0.1/24"]}
    When `netfyr apply policy.yaml` is run
    Then the exit code is 0
    And `ip addr show veth-test0` includes "10.99.0.1/24"

  Scenario: Dry-run does not change state in namespace
    Given a namespace with a veth pair "veth-test0" at mtu 1500
    And a YAML file with selector name="veth-test0" and state mtu=1400
    When `netfyr apply --dry-run policy.yaml` is run
    Then `ip link show veth-test0` still shows mtu 1500

Feature: End-to-end static policy workflow
  Scenario: Apply static policy and verify with ip and netfyr query
    Given a namespace with a veth pair "veth-e2e0"/"veth-e2e1"
    And the daemon is running
    And a YAML policy with selector name=veth-e2e0 and state mtu=1400, ipv4={addresses: ["10.99.0.1/24"]}
    When `netfyr apply policy.yaml` is run
    Then `ip link show veth-e2e0` shows mtu 1400
    And `ip addr show veth-e2e0` shows 10.99.0.1/24
    And `netfyr query -s name=veth-e2e0 -o json` includes mtu=1400 and the address

Feature: End-to-end dry-run
  Scenario: Dry-run shows changes without applying them
    Given a namespace with a veth pair and the daemon running
    When `netfyr apply --dry-run policy.yaml` is run with a policy setting mtu=1400
    Then the output mentions the mtu change
    And `ip link show` still shows the original mtu (not 1400)

Feature: End-to-end apply directory
  Scenario: Applying a directory of policies configures multiple interfaces
    Given a namespace with two veth pairs and the daemon running
    And a directory containing policies for veth-a0 (mtu=1400) and veth-b0 (mtu=1300)
    When `netfyr apply $DIR/` is run
    Then veth-a0 has mtu=1400 and veth-b0 has mtu=1300

Feature: End-to-end single address
  Scenario: Apply a single address and verify it is present
    Given a namespace with a veth pair "veth-addr0"/"veth-addr1" and the daemon running
    And a YAML policy with selector name=veth-addr0 and state ipv4={addresses: ["10.99.0.1/24"]}
    When `netfyr apply policy.yaml` is run
    Then `ip addr show veth-addr0` shows 10.99.0.1/24
    And `netfyr query -s name=veth-addr0 -o json` shows ipv4.addresses=["10.99.0.1/24"]

Feature: End-to-end five addresses in order
  Scenario: Apply five addresses and verify order is preserved
    Given a namespace with a veth pair "veth-addr0"/"veth-addr1" and the daemon running
    And a YAML policy with selector name=veth-addr0 and state ipv4={addresses: ["10.99.0.1/24", "10.99.0.2/24", "10.99.0.3/24", "10.99.0.4/24", "10.99.0.5/24"]}
    When `netfyr apply policy.yaml` is run
    Then `ip addr show veth-addr0` shows all 5 addresses
    And `netfyr query -s name=veth-addr0 -o json` returns ipv4.addresses in the same order as the YAML

Feature: End-to-end twenty addresses in order
  Scenario: Apply twenty addresses and verify order is preserved
    Given a namespace with a veth pair "veth-addr0"/"veth-addr1" and the daemon running
    And a YAML policy with selector name=veth-addr0 and state ipv4={addresses: ["10.99.0.1/24" through "10.99.0.20/24"]}
    When `netfyr apply policy.yaml` is run
    Then `ip addr show veth-addr0` shows all 20 addresses
    And `netfyr query -s name=veth-addr0 -o json` returns all 20 ipv4.addresses in the same order as the YAML

Feature: End-to-end address replacement
  Scenario: Replacing all addresses removes old ones and adds new ones in order
    Given a namespace with a veth pair and the daemon running
    And policy A is applied with ipv4={addresses: ["10.99.0.1/24" through "10.99.0.5/24"]}
    And all 5 addresses are confirmed present
    When policy B is applied with ipv4={addresses: ["10.99.1.1/24" through "10.99.1.5/24"]}
    Then none of the 10.99.0.* addresses are present
    And all 5 new 10.99.1.* addresses are present in the correct order

Feature: End-to-end idempotent address re-apply
  Scenario: Applying the same addresses twice produces no duplicates
    Given a namespace with a veth pair and the daemon running
    And a policy with ipv4={addresses: ["10.99.0.1/24" through "10.99.0.5/24"]} is applied
    And all 5 are confirmed present in order
    When the exact same policy is applied again
    Then all 5 addresses are still present in the same order
    And no address appears more than once in `ip addr show`

Feature: End-to-end duplicate address rejection
  Scenario: Duplicate addresses in YAML produce a validation error
    Given a namespace with a veth pair and the daemon running
    And a YAML policy with ipv4={addresses: ["10.99.0.1/24", "10.99.0.2/24", "10.99.0.1/24"]}
    When `netfyr apply policy.yaml` is run
    Then the exit code is 2 (validation error)
    And the error output mentions duplicate address "10.99.0.1/24"
    And `ip addr show veth-addr0` has no addresses (nothing was applied)

Feature: End-to-end overlapping subnets
  Scenario: Addresses on different subnets coexist on the same interface
    Given a namespace with a veth pair and the daemon running
    And a YAML policy with ipv4={addresses: ["10.99.0.1/24", "10.99.1.1/24", "10.99.2.1/24"]}
    When `netfyr apply policy.yaml` is run
    Then all 3 addresses are present on the interface
    And `netfyr query` returns them in the same order as the YAML

Feature: End-to-end address removal via replace-all
  Scenario: Replacing a policy that has addresses with one that has none removes all addresses
    Given a namespace with a veth pair and the daemon running
    And a policy with mtu=1400 and ipv4={addresses: ["10.99.0.1/24", "10.99.0.2/24", "10.99.0.3/24"]} is applied
    And all 3 addresses are confirmed present
    When a new policy with only mtu=1400 (no addresses) is applied
    Then all 3 addresses are removed from the interface
    And mtu is still 1400

Feature: End-to-end route handling
  Scenario: Route re-apply is idempotent
    Given a namespace with a policy that includes routes
    And the policy has been applied once
    When the same policy is applied again
    Then no errors occur and routes are not duplicated
```
