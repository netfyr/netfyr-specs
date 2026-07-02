# SPEC-410: IPv6 Autoconfiguration Factory — SLAAC Core

## What
Implement the SLAAC core of the `ipv6auto` factory in the `netfyr-daemon` crate. This factory performs userspace Router Advertisement (RA) processing on the interface identified by the policy's selector. It listens for RAs, parses all options (prefix information, RDNSS, DNSSL, PREF64, route information), generates SLAAC addresses from advertised prefixes using EUI-64, and produces a `State` containing the acquired configuration. On RA updates (new prefixes, lifetime changes, prefix deprecation), the factory notifies the daemon to trigger re-reconciliation.

The factory also parses RA M/O flags and reports them to the daemon via `FactoryEvent`. When DHCPv6 support is added (SPEC-412), the daemon uses these flags to start/stop the DHCPv6 client (SPEC-411) within the ipv6auto factory. In this spec, the M/O flags are parsed and reported but DHCPv6 is not yet integrated.

Kernel RA processing is disabled (`accept_ra=0`, `autoconf=0`) on managed interfaces; netfyr handles all RA processing in userspace. This is necessary because the kernel does not expose all RA option data (RDNSS, DNSSL, PREF64) to userspace in a structured way.

The ipv6auto factory only runs inside the daemon -- the CLI cannot run ipv6auto directly.

## Why
IPv6 networks rely on Router Advertisements for automatic address configuration, DNS discovery, and routing information. In a real IPv6 deployment, the user does not choose between SLAAC and DHCPv6 -- the router decides via M/O flags in RAs. The `ipv6auto` factory models this correctly: a single factory handles all IPv6 autoconfiguration, starting with SLAAC (this spec) and conditionally adding DHCPv6 based on RA flags (SPEC-412).

While the kernel can handle basic SLAAC (prefix-based address generation), it does not expose the full set of RA options to userspace. Information like RDNSS (RFC 8106), DNSSL (RFC 8106), PREF64/NAT64 prefix (RFC 8781), and Route Information (RFC 4191) is critical for complete network configuration but is either not processed by the kernel or not accessible through standard interfaces.

By processing RAs in userspace, netfyr gains full visibility into all RA-carried configuration. This allows it to populate DNS servers, search domains, NAT64 prefixes, and additional routes -- information that would otherwise require separate tools or manual configuration. The factory model ensures autoconfiguration-acquired state participates in the same reconciliation and conflict resolution as static and DHCPv4 configuration.

## User interaction
Users define an ipv6auto policy in YAML:

```yaml
kind: policy
name: eth0-ipv6
factory: ipv6auto
selector:
  name: eth0
```

This is the complete configuration -- zero additional options. The factory acquires addresses and configuration from Router Advertisements automatically. If the router's RA sets M or O flags, the factory will also start DHCPv6 (once SPEC-412 is implemented). The policy is submitted to the daemon via `netfyr apply`:

```bash
# Submit ipv6auto policy (daemon must be running)
netfyr apply /etc/netfyr/policies/eth0-ipv6.yaml

# Verify acquired state
netfyr query --selector name=eth0
```

If the daemon is not running, `netfyr apply` fails with a clear error:
```
Error: policy "eth0-ipv6" uses factory "ipv6auto" which requires the netfyr daemon.
Start the daemon with: systemctl start netfyr
```

## Implementation details
- Crate: `netfyr-daemon`
- Files: `src/ipv6auto/mod.rs`, `src/ipv6auto/ra.rs`, `src/ipv6auto/address.rs`
- Dependencies (external crates): `socket2` (ICMPv6 raw socket construction), `tokio` (async runtime)

### Startup sequence

1. Produce a pending state with `enabled: true` (same pattern as DHCPv4, SPEC-401). This ensures the interface is brought UP so that the kernel generates a link-local address and RA processing can begin.
2. Set `addr_gen_mode` via `/proc/sys/net/ipv6/conf/<iface>/addr_gen_mode` based on the interface policy's `ipv6.link_local` field (default: 0 = EUI-64). This must happen before the interface is brought UP, as the kernel generates the link-local address at UP time.
3. Wait for the kernel to generate a link-local address and for DAD to complete on it. Monitor via netlink address notifications: the address transitions from `IFA_F_TENTATIVE` to permanent (no `IFA_F_TENTATIVE` flag). If DAD fails (`IFA_F_DADFAILED`), emit `FactoryEvent::Error`.
4. Disable kernel RA processing: set `accept_ra=0` and `autoconf=0` via `/proc/sys/net/ipv6/conf/<iface>/accept_ra` and `/proc/sys/net/ipv6/conf/<iface>/autoconf`.
5. Open an ICMPv6 raw socket (`AF_INET6`, `SOCK_RAW`, `IPPROTO_ICMPV6`), bound to the interface via `SO_BINDTODEVICE`. Set an `ICMP6_FILTER` to accept only Router Advertisement messages (type 134).
6. Send a Router Solicitation (ICMPv6 type 133) to the all-routers multicast address `ff02::2` from the link-local address. This accelerates RA discovery instead of waiting for the next periodic RA.

### sysfs is not namespace-aware

The same caveat from SPEC-401 applies: code that discovers interface properties (MAC address, interface existence) MUST use netlink, never `/sys/class/net/`. However, `/proc/sys/net/ipv6/conf/<iface>/` settings are namespace-aware and safe to use within user namespaces.

### RA message parsing

Router Advertisements (ICMPv6 type 134) are parsed directly from the raw socket. The RA message format is defined in RFC 4861 Section 4.2. The factory must parse the following:

**RA header fields:**
- `Cur Hop Limit` (8 bits): recommended hop limit for outgoing packets
- `M flag` (Managed Address Configuration): hints that DHCPv6 stateful should be used for address assignment
- `O flag` (Other Configuration): hints that DHCPv6 stateless should be used for other configuration (DNS, etc.)
- `Router Lifetime` (16 bits): lifetime of the default route through this router, in seconds. 0 means the router is not a default router.
- Source address of the RA: the router's link-local address (used as gateway for default route)

**RA options to parse:**

| Option | Type | RFC | Purpose |
|---|---|---|---|
| Prefix Information | 3 | RFC 4861 | Prefix, preferred/valid lifetime, A/L flags for SLAAC |
| RDNSS | 25 | RFC 8106 | Recursive DNS server IPv6 addresses + lifetime |
| DNSSL | 31 | RFC 8106 | DNS search domain list + lifetime |
| Route Information | 24 | RFC 4191 | Additional routes with prefix, preference, lifetime |
| PREF64 | 38 | RFC 8781 | NAT64 prefix + lifetime |
| MTU | 5 | RFC 4861 | Suggested link MTU |
| Source Link-Layer Address | 1 | RFC 4861 | Router's MAC address (informational) |

The factory must handle multiple RAs from different routers on the same link. Each router is identified by its source link-local address.

### Address generation (EUI-64)

For each Prefix Information option with the Autonomous (A) flag set:
1. Extract the prefix (first `prefix_length` bits of the prefix field, typically /64).
2. Derive the interface identifier from the interface MAC address using Modified EUI-64:
   - Take the 48-bit MAC address (e.g., `aa:bb:cc:dd:ee:ff`)
   - Insert `ff:fe` in the middle: `aa:bb:cc:ff:fe:dd:ee:ff`
   - Flip the universal/local bit (bit 7 of the first byte): `a8:bb:cc:ff:fe:dd:ee:ff`
3. Combine: address = prefix (upper 64 bits) + interface identifier (lower 64 bits).
4. Add the address to the interface via netlink with `valid_lft` and `preferred_lft` from the Prefix Information option.
5. The kernel automatically runs DAD on the newly added address. Monitor the address flags via netlink for DAD completion or failure.

If DAD fails on a SLAAC-generated address (`IFA_F_DADFAILED`), the factory removes the address and emits a `FactoryEvent::Error` with a diagnostic message. It does not retry with a different address (that would require stable-privacy or random addressing, which is not yet supported).

### Factory interface

```rust
pub struct Ipv6AutoFactory {
    interface: String,
    state_tx: mpsc::Sender<FactoryEvent>,
    prefixes: HashMap<Ipv6Network, PrefixState>,
    rdnss: Vec<RdnssEntry>,
    dnssl: Vec<DnsslEntry>,
    pref64: Option<Pref64Entry>,
    routers: HashMap<Ipv6Addr, RouterState>,
    last_mo_flags: (bool, bool),
}

struct PrefixState {
    prefix: Ipv6Network,
    generated_address: Ipv6Addr,
    preferred_lft: u32,
    valid_lft: u32,
    received_at: Instant,
    dad_complete: bool,
}

struct RdnssEntry {
    addresses: Vec<Ipv6Addr>,
    lifetime: u32,
    received_at: Instant,
}

struct DnsslEntry {
    domains: Vec<String>,
    lifetime: u32,
    received_at: Instant,
}

struct Pref64Entry {
    prefix: Ipv6Network,
    lifetime: u32,
    received_at: Instant,
}

struct RouterState {
    link_local: Ipv6Addr,
    lifetime: u16,
    received_at: Instant,
}

impl Ipv6AutoFactory {
    /// Start the ipv6auto factory on the given interface.
    /// Returns immediately; RA processing runs asynchronously.
    /// Sends FactoryEvent messages via state_tx when state changes.
    pub async fn start(
        interface: &str,
        policy_name: &str,
        priority: u32,
        state_tx: mpsc::Sender<FactoryEvent>,
    ) -> Result<Self>;

    /// Stop the factory. Stops any running DHCPv6 client (SPEC-412)
    /// and ceases RA processing.
    pub async fn stop(&mut self) -> Result<()>;

    /// Get the current produced state.
    pub fn current_state(&self) -> Option<&State>;
}
```

### Pending state (before RA)

Same pattern as DHCPv4:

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

### Produced state (after RA)

When an RA is received and addresses are generated, the factory produces a state containing all acquired configuration within the `ipv6` sub-object:

```rust
fn ra_to_state(factory: &Ipv6AutoFactory, interface: &str, policy_name: &str, priority: u32) -> State {
    let mut fields = IndexMap::new();

    // Interface must stay up
    fields.insert(
        "enabled".to_string(),
        FieldValue { value: Value::Bool(true), provenance: Provenance::UserConfigured },
    );

    let mut ipv6_map = IndexMap::new();

    // SLAAC-generated addresses with lifetimes
    let addresses: Vec<Value> = factory.prefixes.values()
        .filter(|p| p.dad_complete)
        .map(|p| {
            let mut addr_map = IndexMap::new();
            addr_map.insert("address".into(), Value::String(format!("{}/{}", p.generated_address, p.prefix.prefix())));
            addr_map.insert("valid_lft".into(), Value::U64(p.remaining_valid_lft() as u64));
            addr_map.insert("preferred_lft".into(), Value::U64(p.remaining_preferred_lft() as u64));
            Value::Map(addr_map)
        })
        .collect();
    if !addresses.is_empty() {
        ipv6_map.insert("addresses".into(), Value::List(addresses));
    }

    // Default route via router link-local (if router lifetime > 0)
    let routes: Vec<Value> = factory.routers.values()
        .filter(|r| r.lifetime > 0 && !r.is_expired())
        .map(|r| {
            let mut route = IndexMap::new();
            route.insert("destination".into(), Value::String("::/0".into()));
            route.insert("gateway".into(), Value::String(r.link_local.to_string()));
            route.insert("metric".into(), Value::U64(100));
            Value::Map(route)
        })
        .collect();
    // Additional routes from Route Information options
    // (appended to routes list with appropriate metrics)
    if !routes.is_empty() {
        ipv6_map.insert("routes".into(), Value::List(routes));
    }

    // DNS servers from RDNSS
    let dns: Vec<Value> = factory.rdnss.iter()
        .filter(|r| !r.is_expired())
        .flat_map(|r| r.addresses.iter())
        .map(|addr| Value::String(addr.to_string()))
        .collect();
    if !dns.is_empty() {
        ipv6_map.insert("dns_servers".into(), Value::List(dns));
    }

    // DNS search domains from DNSSL
    let search: Vec<Value> = factory.dnssl.iter()
        .filter(|d| !d.is_expired())
        .flat_map(|d| d.domains.iter())
        .map(|domain| Value::String(domain.clone()))
        .collect();
    if !search.is_empty() {
        ipv6_map.insert("dns_search".into(), Value::List(search));
    }

    // NAT64 prefix from PREF64
    if let Some(pref64) = &factory.pref64 {
        if !pref64.is_expired() {
            ipv6_map.insert("nat64_prefix".into(), Value::String(pref64.prefix.to_string()));
        }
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

### Lifetime management

The factory tracks multiple independent lifetimes:

1. **Prefix lifetimes** (from Prefix Information option):
   - `preferred_lft`: when expired, the address is deprecated (still usable for existing connections but not for new ones). The factory updates the address on the interface with `preferred_lft=0`.
   - `valid_lft`: when expired, the address is removed from the interface and from the produced state.

2. **Router lifetime** (from RA header):
   - When expired, the default route via that router is removed from the produced state.
   - If all routers expire, no default route is present.

3. **RDNSS lifetime** (from RDNSS option):
   - When expired, the DNS servers from that RDNSS option are removed from the produced state.

4. **DNSSL lifetime** (from DNSSL option):
   - When expired, the search domains from that DNSSL option are removed from the produced state.

5. **PREF64 lifetime** (from PREF64 option):
   - When expired, the NAT64 prefix is removed from the produced state.

When any lifetime expires or a new RA is received, the factory rebuilds its produced state and sends a `FactoryEvent::LeaseRenewed` (reusing the DHCPv4 event type) to trigger re-reconciliation.

### RA updates

When a new RA is received from a known router:
- Prefix lifetimes are refreshed (updated to the new values from the RA).
- RDNSS/DNSSL/PREF64 lifetimes are refreshed.
- Router lifetime is refreshed.
- If a prefix's valid lifetime is set to 0, the address is removed immediately.
- If a new prefix appears (not previously seen), a new SLAAC address is generated.
- The produced state is rebuilt and a `FactoryEvent::LeaseRenewed` is sent.

### M/O flags

The M (Managed) and O (Other) flags in the RA header indicate which DHCPv6 mode the router expects clients to use:
- **M flag** (Managed Address Configuration): the router expects hosts to use DHCPv6 stateful (IA_NA) for address assignment. Per RFC 4861, M implies O.
- **O flag** (Other Configuration): the router expects hosts to use DHCPv6 stateless for other configuration (DNS, NTP, etc.).

When the factory detects a change in M/O flags (compared to the last RA from the same router), it sends a `FactoryEvent::Ipv6AutoFlags { m: bool, o: bool }` event to the daemon. The daemon uses these flags to start or stop the DHCPv6 client within the ipv6auto factory (SPEC-412). In this spec (SPEC-410), the factory parses and reports the flags but DHCPv6 is not yet integrated -- the daemon logs the event.

The `last_mo_flags` field in `Ipv6AutoFactory` tracks the most recent M/O flag values to avoid sending duplicate events. On the first RA, the event is always sent.

### Factory events

Uses the same `FactoryEvent` enum as DHCPv4 (SPEC-401), plus a new variant:
- `LeaseAcquired`: sent when the first SLAAC address is generated and DAD completes
- `LeaseRenewed`: sent when the produced state changes (new RA, lifetime update, prefix change)
- `LeaseExpired`: sent when all prefixes and routers have expired (no more SLAAC configuration available)
- `Ipv6AutoFlags { m: bool, o: bool }`: sent when M/O flags change in an RA (SPEC-412 uses this to start/stop DHCPv6)
- `Error`: sent on DAD failure, socket errors, or other problems

### Interaction with daemon

The daemon manages the ipv6auto factory lifecycle identically to DHCPv4:
1. When an ipv6auto policy is submitted, the daemon starts an `Ipv6AutoFactory` for that policy.
2. The factory sends `FactoryEvent` messages on a channel the daemon monitors.
3. On `LeaseAcquired` or `LeaseRenewed`, the daemon updates the policy's produced state and triggers re-reconciliation.
4. On `LeaseExpired`, the daemon removes the policy's produced state and triggers re-reconciliation.
5. On `Ipv6AutoFlags`, the daemon logs the event (DHCPv6 integration is added in SPEC-412).
6. When a policy is removed, the daemon calls `factory.stop()`.

### Error handling

- Interface not found: `FactoryEvent::Error` with "interface not found" message.
- Link-local DAD failure: `FactoryEvent::Error` with "link-local DAD failed" message. Factory retries after a delay.
- SLAAC address DAD failure: `FactoryEvent::Error` with "ipv6auto: SLAAC address DAD failed for <address>" message. The specific prefix is marked as failed; other prefixes continue working.
- No RA received (timeout): `FactoryEvent::Error` with "no Router Advertisement received" message. Factory continues listening (routers may appear later). Sends periodic Router Solicitations with exponential backoff (initial 4s, max 3600s, per RFC 4861 Section 6.3.7).
- Socket errors: `FactoryEvent::Error`. Factory retries with backoff.

## Depends on
- SPEC-002 (State, FieldValue types with IPv6 support)
- SPEC-006 (Entity schema with ipv6 sub-object)
- SPEC-007 (Policy types -- ipv6auto factory type)
- SPEC-010 (daemon test harness)
- SPEC-101 (Backend trait)
- SPEC-102 (rtnetlink query for address flag monitoring)
- SPEC-103 (rtnetlink apply for address management and procfs configuration)

## Integration test infrastructure
Integration tests are shell scripts in `tests/`. Each script uses `unshare --user --net` to create an unprivileged network namespace, sets up a veth pair, runs a minimal RA sender on one end (using `radvd` or a custom script sending raw ICMPv6), submits an ipv6auto policy via `netfyr apply`, and verifies the acquired addresses and routes with `ip` commands. No root required.

### ipv6auto test topology

Tests use a veth pair inside a single user namespace: `veth-v6-0` (client side) ↔ `veth-v6-1` (router side). A Router Advertisement sender runs on `veth-v6-1` and the netfyr ipv6auto factory runs on `veth-v6-0`.

The RA sender can be:
- `radvd` configured with the appropriate prefix and options
- `dnsmasq` with `--enable-ra` (also useful for SPEC-412 DHCPv6 integration tests)
- A minimal script using `ndisc6` tools (`rdisc6`) or a raw ICMPv6 sender

Shell test script rules (from SPEC-001):
- **Naming**: `410-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `radvd`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure.
- **Binary path**: locate binaries via `require_binaries` from SPEC-010 helpers.
- **Helpers**: source `tests/helpers.sh`.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=410` to execute this story's shell integration tests. All tests must pass.

## Acceptance criteria
```gherkin
Feature: ipv6auto factory — SLAAC core
  Scenario: Factory acquires SLAAC address from Router Advertisement
    Given an Ipv6AutoFactory started on interface "eth0"
    And a router is sending RAs with prefix 2001:db8::/64 (A flag set, valid_lft=86400, preferred_lft=14400)
    When the factory receives the RA and generates an EUI-64 address
    And DAD completes successfully
    Then a LeaseAcquired event is sent
    And the produced State contains an ipv6.addresses entry with the generated address and lifetimes
    And the produced State contains an ipv6.routes entry with default route via the router's link-local

  Scenario: Produced state contains correct ipv6 sub-object fields
    Given an RA with prefix 2001:db8::/64, RDNSS [2001:db8::53], DNSSL ["example.com"], PREF64 64:ff9b::/96
    When the factory processes the RA
    Then the ipv6 sub-object has addresses with the SLAAC-generated address
    And the ipv6 sub-object has dns_servers=["2001:db8::53"]
    And the ipv6 sub-object has dns_search=["example.com"]
    And the ipv6 sub-object has nat64_prefix="64:ff9b::/96"

  Scenario: EUI-64 address generation from MAC
    Given an interface with MAC address aa:bb:cc:dd:ee:ff
    And an RA prefix 2001:db8::/64
    When the factory generates the SLAAC address
    Then the address is 2001:db8::a8bb:ccff:fedd:eeff/64
    Note: bit 7 of first byte is flipped (aa -> a8), ff:fe inserted in middle

  Scenario: Factory sends LeaseRenewed on RA update
    Given a factory with an active SLAAC address
    When a new RA is received with refreshed lifetimes
    Then a LeaseRenewed event is sent with the updated state
    And the address lifetimes reflect the new values

  Scenario: Prefix deprecation on preferred lifetime expiry
    Given a factory with a SLAAC address whose preferred_lft has expired
    When the factory updates the produced state
    Then the address is still present but with preferred_lft=0
    And a LeaseRenewed event is sent

  Scenario: Address removal on valid lifetime expiry
    Given a factory with a SLAAC address whose valid_lft has expired
    When the factory updates the produced state
    Then the address is removed from ipv6.addresses
    And a LeaseRenewed event is sent

  Scenario: Router lifetime expiry removes default route
    Given a factory with a default route via router fe80::1
    When the router's lifetime expires without a new RA
    Then the default route via fe80::1 is removed from ipv6.routes
    And a LeaseRenewed event is sent

  Scenario: RDNSS lifetime expiry removes DNS servers
    Given a factory with RDNSS DNS servers [2001:db8::53]
    When the RDNSS lifetime expires
    Then 2001:db8::53 is removed from ipv6.dns_servers
    And a LeaseRenewed event is sent

  Scenario: All prefixes expired sends LeaseExpired
    Given a factory where all prefix valid lifetimes and router lifetimes have expired
    When the factory detects this
    Then a LeaseExpired event is sent

  Scenario: Factory retries Router Solicitation on timeout
    Given a factory started on an interface with no router present
    When no RA is received within the initial timeout
    Then the factory sends another Router Solicitation with exponential backoff
    And a FactoryEvent::Error is sent

  Scenario: DAD failure on SLAAC address
    Given a factory that generated address 2001:db8::a8bb:ccff:fedd:eeff/64
    When DAD fails (IFA_F_DADFAILED flag set on the address)
    Then a FactoryEvent::Error is sent with "ipv6auto: SLAAC address DAD failed"
    And the address is not included in the produced state
    And other prefixes continue working

  Scenario: current_state returns pending state before RA
    Given a newly started factory on interface "eth0"
    When current_state() is called before any RA is received
    Then it returns Some(State) with enabled=true and no ipv6 sub-object

  Scenario: current_state returns full state after RA
    Given a factory that has processed an RA with prefix 2001:db8::/64
    When current_state() is called
    Then it returns Some(State) with enabled=true and ipv6 sub-object containing addresses, routes

  Scenario: Pending state ensures interface is UP for RA reception
    Given an interface "eth0" that is currently link-down
    When an Ipv6AutoFactory is started on "eth0"
    Then the factory's pending state contains enabled=true
    And after reconciliation applies this state, "eth0" is brought up
    And the kernel generates a link-local address

  Scenario: Multiple prefixes from same router
    Given a router sending RAs with prefixes 2001:db8:1::/64 and 2001:db8:2::/64
    When the factory processes the RA
    Then two SLAAC addresses are generated (one per prefix)
    And both appear in ipv6.addresses

  Scenario: Multiple routers on same link
    Given two routers sending RAs with different prefixes
    When the factory processes both RAs
    Then addresses from both routers are in ipv6.addresses
    And default routes via both routers are in ipv6.routes

  Scenario: M/O flags are reported to daemon via FactoryEvent
    Given a router sending RAs with M=1 and O=1
    When the factory processes the RA
    Then a FactoryEvent::Ipv6AutoFlags { m: true, o: true } event is sent
    And the factory continues SLAAC processing normally

  Scenario: M/O flag change triggers new event
    Given a factory that received an RA with M=0, O=0
    When a new RA arrives from the same router with M=0, O=1
    Then a FactoryEvent::Ipv6AutoFlags { m: false, o: true } event is sent

  Scenario: M/O flags unchanged does not send duplicate event
    Given a factory that received an RA with M=0, O=1
    When a new RA arrives from the same router with M=0, O=1
    Then no Ipv6AutoFlags event is sent (only LeaseRenewed if lifetimes changed)

  Scenario: Prefix removal via valid_lft=0
    Given a factory with an active SLAAC address for prefix 2001:db8::/64
    When an RA is received with valid_lft=0 for that prefix
    Then the SLAAC address is removed immediately
    And a LeaseRenewed event is sent

Feature: Integration tests for ipv6auto factory (shell scripts)
  Scenario: Acquire SLAAC address in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-v6-0"/"veth-v6-1"
    And "veth-v6-1" has an IPv6 address and is link up
    And an RA sender is running on "veth-v6-1" advertising prefix 2001:db8::/64 with RDNSS
    And the daemon is started inside the namespace
    And a YAML policy with factory=ipv6auto for "veth-v6-0" is applied via `netfyr apply`
    When the script waits up to 15 seconds
    Then `ip -6 addr show veth-v6-0` includes a 2001:db8::/64 address
    And `netfyr query --selector name=veth-v6-0` shows ipv6.dns_servers from the RA

  Scenario: ipv6auto does not tear down unmanaged interfaces
    Given a namespace with veth pairs for ipv6auto and an unmanaged interface
    And only an ipv6auto policy for "veth-v6-0" is applied
    Then unmanaged interfaces remain untouched
```
