# SPEC-411: DHCPv6 Client Protocol

## What
Implement a DHCPv6 client protocol module in the `netfyr-daemon` crate supporting both stateful (IA_NA) and stateless (Information-Request) modes. This is not a standalone factory -- it is an internal component used by the `ipv6auto` factory (SPEC-410) when Router Advertisements indicate that DHCPv6 should be used (via M/O flags). The integration between the ipv6auto factory and this DHCPv6 client is defined in SPEC-412.

The DHCPv6 client runs on a specified interface, acquires addresses and/or configuration options (DNS servers, search domains), and reports the results to its caller. The caller (the ipv6auto factory) is responsible for merging DHCPv6 results into its produced state and sending `FactoryEvent` notifications to the daemon.

## Why
DHCPv6 complements SLAAC for IPv6 network configuration. In many deployments, SLAAC provides addresses while DHCPv6 provides DNS servers and other options (stateless mode, triggered by the O flag in RAs). In other deployments, DHCPv6 provides both addresses and options (stateful mode, triggered by the M flag). The router decides which mode to use, not the user -- the `ipv6auto` factory reads M/O flags from RAs and starts this client accordingly.

Implementing DHCPv6 as a separate protocol module (rather than embedding it in the ipv6auto factory) keeps each spec focused and testable. The protocol implementation is substantial: message encoding/decoding, DUID management, state machines for both stateful and stateless modes, renewal/rebind timers. Separating it from RA processing makes both specs manageable.

## User interaction
Users do not interact with the DHCPv6 client directly. They configure an `ipv6auto` policy (SPEC-410), and the factory automatically starts DHCPv6 when the router's RA M/O flags indicate it (SPEC-412):

```yaml
kind: policy
name: eth0-ipv6
factory: ipv6auto
selector:
  name: eth0
```

The DHCPv6 client starts automatically when:
- **M flag is set in RA**: stateful DHCPv6 (acquires addresses + options)
- **O flag is set in RA** (M not set): stateless DHCPv6 (acquires options only)

## Implementation details
- Crate: `netfyr-daemon`
- Files: `src/ipv6auto/dhcpv6/mod.rs`, `src/ipv6auto/dhcpv6/client.rs`, `src/ipv6auto/dhcpv6/lease.rs`, `src/ipv6auto/dhcpv6/duid.rs`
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

### Client interface

The DHCPv6 client is not a factory -- it does not produce `State` or send `FactoryEvent` directly. Instead, it reports acquired data to its caller (the ipv6auto factory) via a results channel.

```rust
pub struct Dhcpv6Client {
    interface: String,
    stateful: bool,
    result_tx: mpsc::Sender<Dhcpv6Result>,
    lease: Option<Dhcpv6Lease>,
    duid: DuidLlt,
}

pub enum Dhcpv6Result {
    Acquired(Dhcpv6Lease),
    Renewed(Dhcpv6Lease),
    Expired,
    Error(String),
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

impl Dhcpv6Client {
    /// Start the DHCPv6 client on the given interface.
    /// The `stateful` parameter determines the mode:
    /// - true: stateful (IA_NA) — acquires addresses and options
    /// - false: stateless (Information-Request) — acquires options only
    /// The mode is determined by the ipv6auto factory based on RA M/O flags.
    /// Returns immediately; address/option acquisition runs asynchronously.
    /// Results are sent via result_tx.
    pub async fn start(
        interface: &str,
        stateful: bool,
        result_tx: mpsc::Sender<Dhcpv6Result>,
    ) -> Result<Self>;

    /// Stop the DHCPv6 client and release the lease (stateful mode only).
    pub async fn stop(&mut self) -> Result<()>;

    /// Get the current lease data.
    pub fn current_lease(&self) -> Option<&Dhcpv6Lease>;
}
```

### Lease data (not State)

The DHCPv6 client does not produce `State` objects. It produces `Dhcpv6Lease` data, which the ipv6auto factory (SPEC-412) merges into its own produced state alongside SLAAC data.

**Stateful lease** contains: addresses (from IA_NA), DNS servers, DNS search domains, T1/T2 renewal times.

**Stateless lease** contains: DNS servers, DNS search domains, information refresh time. No addresses.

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

### Interaction with ipv6auto factory

The DHCPv6 client does not interact with the daemon directly. It is managed by the `Ipv6AutoFactory` (SPEC-410, SPEC-412):
1. The ipv6auto factory starts a `Dhcpv6Client` when RA M/O flags indicate DHCPv6 is needed.
2. The client sends `Dhcpv6Result` messages on a channel the ipv6auto factory monitors.
3. On `Acquired` or `Renewed`, the ipv6auto factory merges the DHCPv6 data into its produced state and sends a `FactoryEvent::LeaseRenewed` to the daemon.
4. On `Expired`, the ipv6auto factory removes DHCPv6 data from its produced state.
5. When the ipv6auto factory stops (or M/O flags change), it calls `client.stop()` which sends a Release (stateful mode) or just closes the socket (stateless mode).

### Error handling

Errors are reported as `Dhcpv6Result::Error(message)` to the ipv6auto factory, which may forward them as `FactoryEvent::Error`:

- Interface not found: `Error("dhcpv6: interface not found")`.
- No link-local address available (timeout): `Error("dhcpv6: no link-local address")`. Client retries.
- Link-local DAD failure: `Error(...)`. Client retries after delay.
- No DHCPv6 server responds (timeout): `Error("dhcpv6: solicit timeout")`. Client retries with exponential backoff (initial 1s, max 120s, per RFC 8415 Section 15).
- Lease acquisition failure (server NAK): `Error(...)`. Client restarts from Solicit.
- Renewal failure: fall back to Rebind. If Rebind fails, lease expires.
- Stateless Information-Request failure: retry with backoff.

## Depends on
- SPEC-002 (State, FieldValue types with IPv6 support)
- SPEC-006 (Entity schema with ipv6 sub-object)
- SPEC-010 (daemon test harness)
- SPEC-101 (Backend trait)
- SPEC-102 (rtnetlink query for link-local address detection and DAD monitoring)
- SPEC-103 (rtnetlink apply)

## Integration test infrastructure
Integration tests for the DHCPv6 client are shell scripts in `tests/`. Since the DHCPv6 client is not user-facing, tests exercise it through the `ipv6auto` factory. Each script uses `unshare --user --net` to create an unprivileged network namespace, sets up a veth pair, runs dnsmasq as both an RA sender (with M or O flags) and a DHCPv6 server, submits an `ipv6auto` policy via `netfyr apply`, and verifies the acquired configuration with `ip` and `netfyr query` commands. No root required.

### DHCPv6 test topology

Tests use a veth pair inside a single user namespace: `veth-v6-0` (client side) ↔ `veth-v6-1` (router/server side). dnsmasq runs on `veth-v6-1` as both RA sender and DHCPv6 server. The netfyr ipv6auto factory runs on `veth-v6-0` and starts the DHCPv6 client when it sees M/O flags in the RA.

dnsmasq DHCPv6 configuration example (stateful -- M flag set):
```
dnsmasq --interface=veth-v6-1 \
  --dhcp-range=::100,::200,constructor:veth-v6-1,64,86400 \
  --enable-ra \
  --ra-param=veth-v6-1,managed \
  --dhcp-option=option6:dns-server,[2001:db8::53] \
  --dhcp-option=option6:domain-search,example.com \
  --bind-dynamic \
  --no-daemon
```

dnsmasq DHCPv6 configuration example (stateless -- O flag set):
```
dnsmasq --interface=veth-v6-1 \
  --enable-ra \
  --ra-param=veth-v6-1,other \
  --dhcp-range=::,ra-stateless \
  --dhcp-option=option6:dns-server,[2001:db8::53] \
  --dhcp-option=option6:domain-search,example.com \
  --bind-dynamic \
  --no-daemon
```

Unlike DHCPv4, no packet socket is needed -- a standard UDP socket works because the client has a link-local address. The test topology is simpler than DHCPv4.

Shell test script rules (from SPEC-001):
- **Naming**: `411-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure.
- **Binary path**: locate binaries via `require_binaries` from SPEC-010 helpers.
- **Helpers**: source `tests/helpers.sh`.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=411` to execute this story's shell integration tests. All tests must pass.

## Acceptance criteria
```gherkin
Feature: DHCPv6 client -- stateful mode
  Scenario: Client acquires DHCPv6 stateful lease
    Given a Dhcpv6Client started in stateful mode on interface "eth0"
    And a DHCPv6 server is running on the network
    When the client completes the Solicit/Advertise/Request/Reply exchange
    Then a Dhcpv6Result::Acquired is sent with lease data
    And the lease contains addresses with lifetimes
    And the lease contains dns_servers
    And the lease contains dns_search

  Scenario: Stateful lease contains correct data
    Given a DHCPv6 lease with address 2001:db8::100/128, preferred_lft=14400, valid_lft=86400, DNS 2001:db8::53, search "example.com"
    When the lease is inspected
    Then addresses=[{address: 2001:db8::100, prefix_len: 128, valid_lft: 86400, preferred_lft: 14400}]
    And dns_servers=[2001:db8::53]
    And dns_search=["example.com"]

  Scenario: Client sends Renewed on renewal
    Given a client with an active stateful lease
    When the T1 renewal timer fires and renewal succeeds
    Then a Dhcpv6Result::Renewed is sent with the updated lease

  Scenario: Client sends Expired when lease expires
    Given a client with an active stateful lease
    When the lease expires without successful renewal or rebind
    Then a Dhcpv6Result::Expired is sent

  Scenario: Client releases lease on stop
    Given a client in stateful mode with an active lease
    When stop() is called
    Then a DHCPv6 Release message is sent to the server
    And the client stops cleanly

  Scenario: Client retries on solicit timeout
    Given a client started in stateful mode with no DHCPv6 server
    When the solicit timeout elapses
    Then the client retries with exponential backoff
    And a Dhcpv6Result::Error is sent

Feature: DHCPv6 client -- stateless mode
  Scenario: Client acquires DHCPv6 stateless options
    Given a Dhcpv6Client started in stateless mode on interface "eth0"
    And a DHCPv6 server is running on the network
    When the client sends an Information-Request and receives a Reply
    Then a Dhcpv6Result::Acquired is sent
    And the lease contains dns_servers
    And the lease contains dns_search
    And the lease does NOT contain addresses

  Scenario: Stateless mode refreshes periodically
    Given a client in stateless mode with acquired options
    When the information refresh time elapses
    Then the client sends a new Information-Request
    And a Dhcpv6Result::Renewed is sent with the refreshed options

  Scenario: Stateless client stops cleanly without Release
    Given a client in stateless mode
    When stop() is called
    Then no Release message is sent (stateless has no lease to release)
    And the client stops cleanly

Feature: DHCPv6 client -- common behavior
  Scenario: Client waits for link-local DAD before starting
    Given an interface "eth0" that has a link-local address with IFA_F_TENTATIVE set
    When a Dhcpv6Client is started
    Then the client waits for DAD to complete on the link-local address
    Then the DHCPv6 exchange begins

  Scenario: No link-local address timeout
    Given an interface "eth0" with no link-local address
    When a Dhcpv6Client is started and waits for a link-local address
    Then after the timeout, a Dhcpv6Result::Error is sent with "dhcpv6: no link-local address"

  Scenario: DUID is persisted across daemon restarts
    Given a daemon that has generated a DUID
    When the daemon is restarted
    Then the same DUID is loaded from /var/lib/netfyr/duid
    And DHCPv6 transactions use the same DUID

  Scenario: Multiple addresses in IA_NA
    Given a DHCPv6 server that assigns two addresses in a single IA_NA
    When the client processes the Reply
    Then the lease contains both addresses with their respective lifetimes

Feature: Integration tests for DHCPv6 client (via ipv6auto factory)
  Scenario: DHCPv6 stateful via ipv6auto in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-v6-0"/"veth-v6-1"
    And "veth-v6-1" has an IPv6 address and is link up
    And dnsmasq is running on "veth-v6-1" as RA sender (M flag set) and DHCPv6 server
    And the daemon is started inside the namespace
    And a YAML policy with factory=ipv6auto for "veth-v6-0" is applied
    When the script waits up to 15 seconds
    Then `ip -6 addr show veth-v6-0` includes a DHCPv6-assigned address
    And `netfyr query --selector name=veth-v6-0` shows ipv6.dns_servers

  Scenario: DHCPv6 stateless via ipv6auto in namespace
    Given a namespace with dnsmasq providing RAs (O flag set) and DHCPv6 stateless options
    And a YAML policy with factory=ipv6auto for "veth-v6-0" is applied
    When the script waits up to 15 seconds
    Then `netfyr query --selector name=veth-v6-0` shows ipv6.dns_servers
    And no DHCPv6-assigned address is present (only link-local and SLAAC addresses)

  Scenario: ipv6auto does not tear down unmanaged interfaces
    Given a namespace with veth pairs for ipv6auto and an unmanaged interface
    And only an ipv6auto policy for "veth-v6-0" is applied
    Then unmanaged interfaces remain untouched
```
