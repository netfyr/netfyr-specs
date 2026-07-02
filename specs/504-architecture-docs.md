# SPEC-504: Architecture Documentation

## What

Add Mermaid-based architecture diagrams and workflow sequence diagrams
in `docs/architecture.md` and `docs/workflows.md`. These documents
describe the crate dependency graph, data model, layer structure,
two-mode architecture, and step-by-step sequence diagrams for the main
operations.

## Why

The crate structure and data flow across nine crates are not obvious
from reading code alone. Visual diagrams make onboarding faster and
serve as a reference when reasoning about change impact. Mermaid
renders natively on GitHub, so no external tooling is needed.

## Implementation details

- Files:
  - `docs/architecture.md`
  - `docs/workflows.md`
- Dependencies: none (Mermaid renders in GitHub markdown)

### docs/architecture.md

Contains four sections:

1. **Crate dependency graph** — A Mermaid `graph TD` diagram showing all
   nine library crates (`netfyr-state`, `netfyr-policy`,
   `netfyr-reconcile`, `netfyr-backend`, `netfyr-journal`,
   `netfyr-varlink`, `netfyr-cli`, `netfyr-daemon`,
   `netfyr-test-utils`) with solid arrows for runtime dependencies and
   dashed arrows for dev-dependencies.

2. **Layers** — Prose describing the four layers:
   - Layer 0 (Foundation): `netfyr-state`
   - Layer 1 (Domain logic): `netfyr-policy`, `netfyr-reconcile`
   - Layer 2 (I/O): `netfyr-backend`, `netfyr-journal`, `netfyr-varlink`
   - Layer 3 (Binaries): `netfyr-cli`, `netfyr-daemon`
   - Testing: `netfyr-test-utils`

3. **Two-mode architecture** — Two Mermaid `graph LR` diagrams
   illustrating standalone mode (CLI → netlink directly) and daemon mode
   (CLI → Varlink → daemon → netlink).

4. **Data model** — A Mermaid `classDiagram` showing `State`, `Selector`,
   `FieldValue`, `Value`, `Provenance`, `StateSet`, `Policy`, and
   `FactoryType` with their relationships.

5. **Key concepts** — A reference table mapping concepts to crates with
   one-line descriptions.

### docs/workflows.md

Contains Mermaid `sequenceDiagram` diagrams for five workflows:

1. **Apply (standalone mode)** — CLI loads policies, validates with
   schema, reconciles, queries netlink, diffs, applies, journals.

2. **Apply (daemon mode)** — CLI submits over Varlink, daemon persists
   policies, syncs factories, reconciles, applies, journals.

3. **Query** — Queries live kernel state, optionally filtered by
   selector, in both standalone and daemon mode.

4. **Revert** — Restores state to a journal snapshot by computing a
   diff between current kernel state and the target snapshot.

5. **Daemon startup** — Initializes logging, loads persisted policies,
   starts DHCP factories, runs initial reconciliation, notifies systemd,
   enters event loop with parallel Varlink, netlink monitor, and DHCP
   event handling.

6. **DHCPv4 lease lifecycle** — DHCP discovery/offer/request/ack flow,
   lease-to-state conversion, and renewal loop.

7. **ipv6auto lifecycle** — RA reception, prefix processing, EUI-64
   address generation, RDNSS/DNSSL/PREF64 extraction, lifetime
   management, M/O flag detection, conditional DHCPv6 start/stop,
   and state merging.

8. **DHCPv6 client lifecycle** — Stateful (Solicit/Advertise/Request/
   Reply/Renew/Rebind) and stateless (Information-Request/Reply) flows,
   link-local prerequisite, and DUID management. Shown as a sub-sequence
   within the ipv6auto lifecycle.

## Depends on

- SPEC-001 (workspace setup — defines the crate structure being documented)

## Acceptance criteria

```gherkin
Feature: Architecture documentation

  Scenario: Architecture document exists
    Given the project repository
    When I open docs/architecture.md
    Then it contains a Mermaid crate dependency graph
    And it describes the four-layer architecture
    And it shows standalone and daemon mode diagrams
    And it contains a Mermaid data model class diagram
    And it contains a key concepts reference table

  Scenario: Workflow document exists
    Given the project repository
    When I open docs/workflows.md
    Then it contains a sequence diagram for standalone apply
    And it contains a sequence diagram for daemon-mode apply
    And it contains a sequence diagram for query
    And it contains a sequence diagram for revert
    And it contains a sequence diagram for daemon startup
    And it contains a sequence diagram for DHCPv4 lease lifecycle
    And it contains a sequence diagram for ipv6auto lifecycle
    And it contains a sequence diagram for DHCPv6 client lifecycle

  Scenario: Diagrams reference all workspace crates
    Given docs/architecture.md
    When I read the crate dependency graph
    Then it includes nodes for all 9 library crates
    And netfyr-test-utils is shown as a dev-dependency
```
