# netfyr specs

This repository contains user story specifications for the netfyr network configuration tool. The factory at `~/work/factory2` processes these specs to generate a Rust project.

## Spec structure

Every spec should have these sections:

- `## What` -- what is being implemented
- `## Why` -- rationale for the design
- `## Implementation details` -- crate, files, dependencies
- `## Acceptance criteria` -- Gherkin-style scenarios (Feature/Scenario/Given/When/Then)
- `## Depends on` -- list of dependencies as `SPEC-NNN (description)`

Optional: `## Verification`, `## User interaction`, `## Integration test infrastructure`.

## Numbering ranges

| Range | Layer | Examples |
|-------|-------|---------|
| 0xx | State types, YAML, schema, policy wrapping, test infrastructure | 001-workspace-setup, 010-daemon-test-harness, 002-008 |
| 1xx | Backend (rtnetlink, DHCP) | 101-backend-trait, 102-query, 103-apply |
| 2xx | Reconciliation (merge, conflicts, diff) | 201-203 |
| 3xx | CLI and user features (apply, query, history, revert, journal) | 301-356 |
| 4xx | Daemon, factories, varlink, policy store, socket auth, SLAAC, DHCPv6 | 401-411 |
| 5xx | Packaging and documentation | 501-505 |
| 6xx | Cross-cutting integration tests | 600 |

Dependencies only point backward (lower numbers). No forward references.

## Where to put test scenarios

**Individual story specs** (0xx-5xx) describe both behavior and integration tests for their own feature. Stories that need daemon-mode testing depend on SPEC-010 (daemon test harness) and include shell test scripts using the helpers it provides. Test scripts are named `NNN-description.sh` where `NNN` is the story's spec number.

**Spec 600 (cross-cutting tests)** is reserved for scenarios that exercise interactions between 3+ feature areas simultaneously -- for example, DHCP + static policies coexisting, or a workflow that spans apply + history + revert in a single test. Single-feature tests belong in their own story, not in 600.

**Rule: each story owns its integration tests.** If a feature requires the daemon, network namespaces, or multiple components, its test scripts still belong to that story (using the SPEC-010 harness), not in spec 600. Only genuinely cross-cutting scenarios that span multiple feature areas belong in 600. For example, "external route change detection" is both described and tested in spec 353.

All integration tests follow a strict **no-skip policy**: if a prerequisite is missing (`unshare`, `dnsmasq`, binaries), the test must print `FAIL: ...` to stderr and `exit 1`. Never `exit 0` on failure.

## Crate mapping

| Crate | Specs | Purpose |
|-------|-------|---------|
| netfyr-state | 001-008 | Core types, StateSet, YAML, schema validation |
| netfyr-policy | 007-008 | Policy types, static/state factories |
| netfyr-backend | 101-103 | Backend trait, rtnetlink query/apply |
| netfyr-reconcile | 201-203 | Merge, conflict detection, diff generation |
| netfyr-journal | 351 | Journal infrastructure |
| netfyr-cli | 301, 302, 352, 354, 355, 356 | CLI subcommands (apply, query, history, revert, diagnose, show) |
| netfyr-daemon | 353, 401-411 | Daemon, DHCPv4/DHCPv6/SLAAC factories, policy store, varlink, socket auth |
| netfyr-varlink | 404 | Varlink protocol definitions |
| netfyr-test-utils | 600 | Network namespace and dnsmasq test helpers |
| xtask | 501 | Build-time tasks: man page generation |

## Read-only fields

Fields marked `x-netfyr-writable: false` in the JSON schema. These appear in query results but are excluded from diffs and cannot be set by policies.

Common (all entity types): `type`, `mac`, `carrier`, `driver`, `name`.
IPv4 sub-object read-only: `ipv4.dns_servers`.
IPv6 sub-object read-only: `ipv6.dns_servers`, `ipv6.dns_search`, `ipv6.nat64_prefix`.
Ethernet-specific: `ethernet` sub-object (contains `speed`).
WiFi-specific: `wifi` sub-object (contains `mode`, `ssid`, `frequency`).

## Common pitfalls

- Never use sysfs (`/sys/class/net/`) for namespace-aware queries -- use netlink
- Never skip integration tests with `exit 0` when prerequisites are missing
- External changes are recorded but never trigger re-reconciliation -- the operator decides via `netfyr apply` or `netfyr revert`
- Remove operations on physical interfaces only deconfigure them, never delete the interface
- Prefer standard library over external crates; minimize transitive dependencies
