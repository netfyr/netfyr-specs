# SPEC-411: DHCPv6 Factory

## What
Implement a DHCPv6 factory in the `netfyr-daemon` crate supporting both stateful (IA_NA) and stateless (Information-Request) modes. The factory runs a DHCPv6 client on the interface identified by the policy's selector, acquires addresses and/or configuration options (DNS servers, search domains), and produces an `State` containing the acquired configuration within the `ipv6` sub-object. On lease renewal, rebind, or information refresh, the factory notifies the daemon to trigger re-reconciliation.

The DHCPv6 factory only runs inside the daemon -- the CLI cannot run DHCPv6 directly.

## Why
DHCPv6 complements SLAAC for IPv6 network configuration. In many deployments, SLAAC provides addresses while DHCPv6 provides DNS servers and other options (stateless mode). In other deployments, DHCPv6 provides both addresses and options (stateful mode). Supporting both modes allows netfyr to handle all common IPv6 deployment patterns. By modeling DHCPv6 as a factory that produces state, DHCPv6-acquired configuration participates in the same reconciliation and conflict resolution as static, DHCPv4, and SLAAC configuration.

## User interaction
Users define a DHCPv6 policy in YAML:

```yaml
# Stateful mode (default) -- acquires addresses and options
kind: policy
name: eth0-dhcpv6
factory: dhcpv6
selector:
  name: eth0
```

```yaml
# Stateless mode -- acquires options only (DNS, search domains)
kind: policy
name: eth0-dhcpv6-info
factory: dhcpv6
mode: stateless
selector:
  name: eth0
```

The policy is submitted to the daemon via `netfyr apply`:

```bash
# Submit DHCPv6 policy (daemon must be running)
netfyr apply /etc/netfyr/policies/eth0-dhcpv6.yaml

# Verify acquired state
netfyr query --selector name=eth0
```

If the daemon is not running, `netfyr apply` fails with a clear error:
```
Error: policy "eth0-dhcpv6" uses factory "dhcpv6" which requires the netfyr daemon.
Start the daemon with: systemctl start netfyr
```

## Implementation details
- Crate: `netfyr-daemon`
- Files: `src/dhcpv6/mod.rs`, `src/dhcpv6/client.rs`, `src/dhcpv6/lease.rs`, `src/dhcpv6/duid.rs`
- Dependencies (external crates): `tokio` (async runtime)

### Key differences from DHCPv4

| Aspect | DHCPv4 (SPEC-401) | DHCPv6 |
|---|---|---|
| Transport | UDP, ports 67/68 | UDP, ports 546 (client) / 547 (server) |
| Addressing | Broadcast (255.255.255.255) | Multicast (ff02::1:2 All_DHCP_Relay_Agents_and_Servers) |
| Source address | 0.0.0.0 (before lease) | Link-local address (always available) |
| Socket type | Packet socket (AF_PACKET) before lease, UDP after | UDP socket only (link-local is always available) |
| Client ID | chaddr (MAC address) | DUID (DHCP Unique Identifier) |
| Transaction ID | 4 bytes (xid) | 3 bytes |
| Address assignment | Single IP + subnet mask | IA_NA (Identity Association for Non-temporary Addresses), may contain multiple addresses |
| Modes | Stateful only | Stateful (IA_NA) and stateless (Information-Request) |

The critical simplification over DHCPv4: **no packet socket is needed**. DHCPv6 uses the interface's link-local address as the source, which is always available once the interface is UP and DAD has completed. A standard UDP socket bound to the link-local address on port 546 works for all phases of the protocol.

### Prerequisite: link-local address

DHCPv6 requires a link-local address (fe80::/10) on the interface before it can start. The factory must:

1. Check for an existing link-local address on the interface via netlink query.
2. If none exists, the interface must be UP with `addr_gen_mode != 1` (not "none") so the kernel generates a link-local address. The factory's pending state (`enabled: true`) ensures the interface is brought UP.
3. Wait for DAD to complete on the link-local address (monitor `IFA_F_TENTATIVE` flag via netlink).
4. Once DAD completes, create the UDP socket bound to the link-local address on port 546.

If no link-local address appears within a timeout (e.g., 30 seconds), emit `FactoryEvent::Error`.

### DUID (DHCP Unique Identifier)

DHCPv6 uses a DUID to identify clients, replacing DHCPv4's chaddr. The factory uses DUID-LLT (Link-Layer + Time, type 1):

```rust
pub struct DuidLlt {
    pub hardware_type: u16,    // 1 = Ethernet
    pub time: u32,             // seconds since 2000-01-01 00:00:00 UTC
    pub link_layer_addr: [u8; 6], // MAC address
}
```

The DUID is generated on first use and persisted to `/var/lib/netfyr/duid` so it survives daemon restarts. All DHCPv6 transactions from this daemon use the same DUID regardless of interface.

### Stateful mode (IA_NA)

The stateful DHCPv6 exchange follows RFC 8415:

1. **Solicit** (multicast to ff02::1:2 from link-local):
   - Message type: 1 (Solicit)
   - Include: Client Identifier (DUID), IA_NA (IAID derived from interface index), Option Request (DNS Recursive Name Server opt 23, Domain Search List opt 24), Elapsed Time
   - Transaction ID: random 3 bytes

2. **Advertise** (from server):
   - Message type: 2 (Advertise)
   - Contains: Server Identifier (server DUID), IA_NA with offered addresses (IA Address sub-option with preferred/valid lifetimes), T1/T2 renewal times, DNS servers, search domains

3. **Request** (multicast to ff02::1:2):
   - Message type: 3 (Request)
   - Include: Client Identifier, Server Identifier (from Advertise), IA_NA (with requested addresses), Option Request

4. **Reply** (from server):
   - Message type: 7 (Reply)
   - Contains: confirmed IA_NA with addresses, T1/T2, DNS servers, search domains
   - Lease is now active. Start renewal timer.

5. **Renew** (unicast to server at T1):
   - Message type: 5 (Renew)
   - Sent to the server's address (from Server Identifier)

6. **Rebind** (multicast at T2):
   - Message type: 6 (Rebind)
   - Sent to ff02::1:2 if Renew fails

7. **Release** (on stop):
   - Message type: 8 (Release)
   - Sent to the server

### Stateless mode (Information-Request)

The stateless exchange is simpler (RFC 8415 Section 6.1):

1. **Information-Request** (multicast to ff02::1:2):
   - Message type: 11 (Information-Request)
   - Include: Client Identifier, Option Request (DNS opt 23, Domain Search List opt 24), Elapsed Time
   - No IA_NA option (not requesting addresses)

2. **Reply** (from server):
   - Message type: 7 (Reply)
   - Contains: DNS servers, search domains, and other requested options
   - No addresses

3. **Refresh**: send a new Information-Request periodically. The refresh interval is determined by the Information Refresh Time option (opt 32) in the Reply, or defaults to 1800 seconds (30 minutes) per RFC 8415.

### Factory interface

```rust
pub enum Dhcpv6Mode {
    Stateful,
    Stateless,
}

pub struct Dhcpv6Factory {
    interface: String,
    mode: Dhcpv6Mode,
    state_tx: mpsc::Sender<FactoryEvent>,
    lease: Option<Dhcpv6Lease>,
    duid: DuidLlt,
}

pub struct Dhcpv6Lease {
    pub addresses: Vec<Dhcpv6Address>,   // empty in stateless mode
    pub dns_servers: Vec<Ipv6Addr>,
    pub dns_search: Vec<String>,
    pub t1: u32,                         // renewal time (seconds), 0 in stateless
    pub t2: u32,                         // rebind time (seconds), 0 in stateless
    pub server_duid: Vec<u8>,
    pub server_addr: Ipv6Addr,
    pub info_refresh_time: Option<u32>,  // for stateless mode
    pub acquired_at: Instant,
}

pub struct Dhcpv6Address {
    pub address: Ipv6Addr,
    pub prefix_len: u8,                  // typically 128 for IA_NA
    pub preferred_lft: u32,
    pub valid_lft: u32,
}

impl Dhcpv6Factory {
    /// Start the DHCPv6 client on the given interface.
    /// Returns immediately; address/option acquisition runs asynchronously.
    pub async fn start(
        interface: &str,
        policy_name: &str,
        priority: u32,
        mode: Dhcpv6Mode,
        state_tx: mpsc::Sender<FactoryEvent>,
    ) -> Result<Self>;

    /// Stop the DHCPv6 client and release the lease (stateful mode only).
    pub async fn stop(&mut self) -> Result<()>;

    /// Get the current produced state.
    pub fn current_state(&self) -> Option<&State>;

    /// Get lease timing info for the show command.
    pub fn lease_timing(&self) -> Option<LeaseTimingInfo>;
}
```

### Pending state (before lease)

Same pattern as DHCPv4 and SLAAC:

```rust
fn pending_state(interface: &str, policy_name: &str, priority: u32) -> State {
    let mut fields = IndexMap::new();
    fields.insert(
        "enabled".to_string(),
        FieldValue { value: Value::Bool(true), provenance: Provenance::UserConfigured },
    );
    State {
        entity_type: "ethernet".to_string(),
        selector: Selector::with_name(interface),
        fields,
        metadata: StateMetadata::new(),
        policy_ref: Some(policy_name.to_string()),
        priority,
    }
}
```

### Produced state (after lease)

**Stateful mode:**

```rust
fn lease_to_state(lease: &Dhcpv6Lease, interface: &str, policy_name: &str, priority: u32) -> State {
    let mut fields = IndexMap::new();
    fields.insert(
        "enabled".to_string(),
        FieldValue { value: Value::Bool(true), provenance: Provenance::UserConfigured },
    );

    let mut ipv6_map = IndexMap::new();

    // Addresses from IA_NA
    let addresses: Vec<Value> = lease.addresses.iter().map(|a| {
        let mut addr_map = IndexMap::new();
        addr_map.insert("address".into(), Value::String(format!("{}/{}", a.address, a.prefix_len)));
        addr_map.insert("valid_lft".into(), Value::U64(a.valid_lft as u64));
        addr_map.insert("preferred_lft".into(), Value::U64(a.preferred_lft as u64));
        Value::Map(addr_map)
    }).collect();
    if !addresses.is_empty() {
        ipv6_map.insert("addresses".into(), Value::List(addresses));
    }

    // DNS servers (option 23)
    if !lease.dns_servers.is_empty() {
        ipv6_map.insert(
            "dns_servers".into(),
            Value::List(lease.dns_servers.iter().map(|s| Value::String(s.to_string())).collect()),
        );
    }

    // DNS search domains (option 24)
    if !lease.dns_search.is_empty() {
        ipv6_map.insert(
            "dns_search".into(),
            Value::List(lease.dns_search.iter().map(|s| Value::String(s.clone())).collect()),
        );
    }

    fields.insert(
        "ipv6".to_string(),
        FieldValue { value: Value::Map(ipv6_map), provenance: Provenance::UserConfigured },
    );

    State {
        entity_type: "ethernet".to_string(),
        selector: Selector::with_name(interface),
        fields,
        metadata: StateMetadata::new(),
        policy_ref: Some(policy_name.to_string()),
        priority,
    }
}
```

**Stateless mode:** same structure but with no `addresses` in the `ipv6` sub-object.

### DHCPv6 message encoding

DHCPv6 messages are simpler than DHCPv4 -- no IP/UDP header construction needed (the OS handles that via the UDP socket). Message format (RFC 8415 Section 8):

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|    msg-type   |               transaction-id                  |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                                                               |
.                            options                            .
|                                                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

Each option is TLV-encoded:
```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|          option-code          |           option-len          |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                          option-data                          |
.                              ...                              .
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

Key option codes:
| Option | Code | Purpose |
|---|---|---|
| Client Identifier | 1 | Client DUID |
| Server Identifier | 2 | Server DUID |
| IA_NA | 3 | Identity Association for Non-temporary Addresses |
| IA Address | 5 | Address within IA_NA (sub-option) |
| Option Request | 6 | List of requested option codes |
| Elapsed Time | 8 | Time since client began transaction |
| DNS Recursive Name Server | 23 | DNS server IPv6 addresses |
| Domain Search List | 24 | DNS search domains |
| Information Refresh Time | 32 | Refresh interval for stateless mode |

DHCPv6 message encoding/decoding is implemented directly (no external crate) since the format is straightforward TLV.

### Interaction with daemon

The daemon manages the DHCPv6 factory lifecycle identically to DHCPv4 and SLAAC:
1. When a DHCPv6 policy is submitted, the daemon starts a `Dhcpv6Factory` for that policy.
2. The factory sends `FactoryEvent` messages on a channel the daemon monitors.
3. On `LeaseAcquired` or `LeaseRenewed`, the daemon updates the policy's produced state and triggers re-reconciliation.
4. On `LeaseExpired`, the daemon removes the policy's produced state and triggers re-reconciliation.
5. When a policy is removed, the daemon calls `factory.stop()` which sends a Release (stateful mode) or just closes the socket (stateless mode).

### Error handling

- Interface not found: `FactoryEvent::Error` with "interface not found" message.
- No link-local address available (timeout): `FactoryEvent::Error` with "no link-local address" message. Factory retries.
- Link-local DAD failure: `FactoryEvent::Error`. Factory retries after delay.
- No DHCPv6 server responds (timeout): `FactoryEvent::Error` with "DHCPv6 solicit timeout" message. Factory retries with exponential backoff (initial 1s, max 120s, per RFC 8415 Section 15).
- Lease acquisition failure (server NAK): `FactoryEvent::Error`. Factory restarts from Solicit.
- Renewal failure: fall back to Rebind. If Rebind fails, lease expires.
- Stateless Information-Request failure: retry with backoff.

## Depends on
- SPEC-002 (State, FieldValue types with IPv6 support)
- SPEC-006 (Entity schema with ipv6 sub-object)
- SPEC-007 (Policy types -- DHCPv6 factory type, mode field)
- SPEC-010 (daemon test harness)
- SPEC-101 (Backend trait)
- SPEC-102 (rtnetlink query for link-local address detection and DAD monitoring)
- SPEC-103 (rtnetlink apply)

## Integration test infrastructure
Integration tests are shell scripts in `tests/`. Each script uses `unshare --user --net` to create an unprivileged network namespace, sets up a veth pair, runs a DHCPv6 server on one end (`dnsmasq` supports DHCPv6), submits a DHCPv6 policy via `netfyr apply`, and verifies the acquired configuration with `ip` and `netfyr query` commands. No root required.

### DHCPv6 test topology

DHCPv6 tests use a veth pair inside a single user namespace: `veth-dhcp6-0` (client side) ↔ `veth-dhcp6-1` (server side). dnsmasq runs as a DHCPv6 server on `veth-dhcp6-1` and the netfyr DHCPv6 client runs on `veth-dhcp6-0`.

dnsmasq DHCPv6 configuration example:
```
dnsmasq --interface=veth-dhcp6-1 \
  --dhcp-range=::100,::200,constructor:veth-dhcp6-1,64,86400 \
  --enable-ra \
  --dhcp-option=option6:dns-server,[2001:db8::53] \
  --dhcp-option=option6:domain-search,example.com \
  --bind-dynamic \
  --no-daemon
```

Unlike DHCPv4, no packet socket is needed -- a standard UDP socket works because the client has a link-local address. The test topology is simpler than DHCPv4.

Shell test script rules (from SPEC-001):
- **Naming**: `411-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure.
- **Binary path**: locate binaries via `SCRIPT_DIR/../target/debug/netfyr` and `SCRIPT_DIR/../target/debug/netfyr-daemon` (overridable with `NETFYR_BIN` and `NETFYR_DAEMON_BIN` env vars).
- **Helpers**: source `tests/helpers.sh`.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=411` to execute this story's shell integration tests. All tests must pass.

## Acceptance criteria
```gherkin
Feature: DHCPv6 factory -- stateful mode
  Scenario: Factory acquires DHCPv6 stateful lease
    Given a Dhcpv6Factory started in stateful mode on interface "eth0"
    And a DHCPv6 server is running on the network
    When the factory completes the Solicit/Advertise/Request/Reply exchange
    Then a LeaseAcquired event is sent
    And the produced State contains ipv6.addresses with the leased address and lifetimes
    And the produced State contains ipv6.dns_servers
    And the produced State contains ipv6.dns_search

  Scenario: Stateful lease produces correct ipv6 sub-object
    Given a DHCPv6 lease with address 2001:db8::100/128, preferred_lft=14400, valid_lft=86400, DNS 2001:db8::53, search "example.com"
    When lease_to_state is called
    Then the State has enabled=true at the top level
    And ipv6.addresses=[{"address": "2001:db8::100/128", "valid_lft": 86400, "preferred_lft": 14400}]
    And ipv6.dns_servers=["2001:db8::53"]
    And ipv6.dns_search=["example.com"]

  Scenario: Factory sends LeaseRenewed on renewal
    Given a factory with an active stateful lease
    When the T1 renewal timer fires and renewal succeeds
    Then a LeaseRenewed event is sent with the updated state

  Scenario: Factory sends LeaseExpired when lease expires
    Given a factory with an active stateful lease
    When the lease expires without successful renewal or rebind
    Then a LeaseExpired event is sent

  Scenario: Factory releases lease on stop
    Given a factory in stateful mode with an active lease
    When stop() is called
    Then a DHCPv6 Release message is sent to the server
    And the factory stops cleanly

  Scenario: Factory retries on solicit timeout
    Given a factory started in stateful mode with no DHCPv6 server
    When the solicit timeout elapses
    Then the factory retries with exponential backoff
    And a FactoryEvent::Error is sent

Feature: DHCPv6 factory -- stateless mode
  Scenario: Factory acquires DHCPv6 stateless options
    Given a Dhcpv6Factory started in stateless mode on interface "eth0"
    And a DHCPv6 server is running on the network
    When the factory sends an Information-Request and receives a Reply
    Then a LeaseAcquired event is sent
    And the produced State contains ipv6.dns_servers
    And the produced State contains ipv6.dns_search
    And the produced State does NOT contain ipv6.addresses

  Scenario: Stateless mode refreshes periodically
    Given a factory in stateless mode with acquired options
    When the information refresh time elapses
    Then the factory sends a new Information-Request
    And the produced state is updated with the refreshed options

  Scenario: Stateless factory stops cleanly without Release
    Given a factory in stateless mode
    When stop() is called
    Then no Release message is sent (stateless has no lease to release)
    And the factory stops cleanly

Feature: DHCPv6 factory -- common behavior
  Scenario: Factory waits for link-local DAD before starting
    Given an interface "eth0" that is link-down with no link-local address
    When a Dhcpv6Factory is started
    Then the factory produces a pending state with enabled=true
    And waits for the kernel to generate a link-local address
    And waits for DAD to complete on the link-local address
    Then the DHCPv6 exchange begins

  Scenario: No link-local address timeout
    Given an interface "eth0" with addr_gen_mode=1 (link-local generation disabled)
    When a Dhcpv6Factory is started and waits for a link-local address
    Then after the timeout, a FactoryEvent::Error is sent with "no link-local address"

  Scenario: current_state returns pending state before lease
    Given a newly started factory on interface "eth0"
    When current_state() is called before any lease is acquired
    Then it returns Some(State) with enabled=true and no ipv6 sub-object

  Scenario: DUID is persisted across daemon restarts
    Given a daemon that has generated a DUID
    When the daemon is restarted
    Then the same DUID is loaded from /var/lib/netfyr/duid
    And DHCPv6 transactions use the same DUID

  Scenario: Multiple addresses in IA_NA
    Given a DHCPv6 server that assigns two addresses in a single IA_NA
    When the factory processes the Reply
    Then ipv6.addresses contains both addresses with their respective lifetimes

Feature: Integration tests for DHCPv6 factory (shell scripts)
  Scenario: Acquire DHCPv6 stateful lease in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-dhcp6-0"/"veth-dhcp6-1"
    And "veth-dhcp6-1" has an IPv6 address and is link up
    And dnsmasq is running as a DHCPv6 server on "veth-dhcp6-1"
    And the daemon is started inside the namespace
    And a YAML policy with factory=dhcpv6 for "veth-dhcp6-0" is applied
    When the script waits up to 15 seconds
    Then `ip -6 addr show veth-dhcp6-0` includes a DHCPv6-assigned address
    And `netfyr query --selector name=veth-dhcp6-0` shows ipv6.dns_servers

  Scenario: Acquire DHCPv6 stateless options in namespace
    Given a namespace with a DHCPv6 server providing DNS options
    And a YAML policy with factory=dhcpv6, mode=stateless for "veth-dhcp6-0"
    When the script waits up to 15 seconds
    Then `netfyr query --selector name=veth-dhcp6-0` shows ipv6.dns_servers
    And no DHCPv6-assigned address is present (only link-local and possibly SLAAC)

  Scenario: DHCPv6 does not tear down unmanaged interfaces
    Given a namespace with veth pairs for DHCPv6 and an unmanaged interface
    And only a DHCPv6 policy for "veth-dhcp6-0" is applied
    Then unmanaged interfaces remain untouched
```
