# SPEC-401: DHCPv4 Factory

## What
Implement the DHCPv4 factory in the `netfyr-backend` crate. This factory runs a DHCPv4 client on the interface identified by the policy's selector, acquires a lease, and produces an `State` containing the lease-acquired configuration (addresses, routes, DNS servers). On lease renewal or change, the factory notifies the daemon to trigger re-reconciliation. The DHCPv4 factory only runs inside the daemon -- the CLI cannot run DHCP directly.

## Why
DHCP is the most common dynamic network configuration method. Many environments require a mix of static and dynamic configuration: for example, a server might have a statically configured management interface alongside a DHCP-configured production interface. The DHCPv4 factory allows netfyr to manage both through the same policy model. By modeling DHCP as a factory that produces state, DHCP-acquired configuration participates in the same reconciliation and conflict resolution as static configuration, enabling predictable field-level merging between static and dynamic sources.

## User interaction
Users define a DHCPv4 policy in YAML:

```yaml
kind: policy
name: eth0-dhcp
factory: dhcpv4
selector:
  name: eth0
```

This is the complete configuration -- zero additional options. The factory acquires a lease and produces state automatically. The policy is submitted to the daemon via `netfyr apply`:

```bash
# Submit DHCP policy (daemon must be running)
netfyr apply /etc/netfyr/policies/eth0-dhcp.yaml

# Verify acquired state
netfyr query ethernet --selector name=eth0
```

If the daemon is not running, `netfyr apply` fails with a clear error:
```
Error: policy "eth0-dhcp" uses factory "dhcpv4" which requires the netfyr daemon.
Start the daemon with: systemctl start netfyr
```

## Implementation details
- Crate: `netfyr-backend`
- Files: `src/dhcp/mod.rs`, `src/dhcp/client.rs`, `src/dhcp/lease.rs`
- Dependencies (external crates): `dhcproto` (DHCP message encoding/decoding), `socket2` (raw socket construction), `tokio` (async runtime)

### Dual-socket architecture

The DHCP client uses two socket types at different phases of the lease lifecycle, following the same design as production DHCP clients (n-dhcp4, dhclient, NetworkManager). This is a hard requirement, not an optimization.

**Why two sockets**: A DHCP client has no IP address when it starts. The Linux kernel's UDP stack will not deliver broadcast UDP packets to a socket bound to an interface that has no IP address assigned. This is standard kernel behavior. Using `AF_INET`/`SOCK_DGRAM` (a regular UDP socket) for the initial exchange will silently fail — the DISCOVER is sent but the OFFER never arrives at the application. The integration tests (which run in user namespaces with veth pairs) will hang indefinitely.

**Packet socket** (`AF_PACKET`/`SOCK_DGRAM`/`ETH_P_IP`) — used before the client has an IP:
- Use `SOCK_DGRAM` (not `SOCK_RAW`): the kernel strips/adds Ethernet headers automatically, so the application only constructs IP+UDP headers, not Ethernet frames. This is simpler and works with any link layer.
- Bind to the target interface via `struct sockaddr_ll` with `sll_protocol = ETH_P_IP` and `sll_ifindex`.
- **Sending**: construct a raw IP+UDP+DHCP payload. Build the IP header (src `0.0.0.0`, dst `255.255.255.255`, protocol UDP, DF flag) and UDP header (src port 68, dst port 67) manually. Compute IP header checksum and UDP checksum (including pseudo-header) per RFC 1071. Send via `sendmsg()` with destination set to broadcast MAC (`ff:ff:ff:ff:ff:ff`).
- **Receiving**: read IP+UDP+DHCP payload. Parse the IP header to find IHL, then extract the UDP header and DHCP message. Validate IP and UDP checksums. Filter in userspace: drop packets that are not UDP, are fragmented, have destination port != 68, have DHCP op != BOOTREPLY (2), or have an invalid magic cookie (`0x63825363`).

**UDP socket** (`AF_INET`/`SOCK_DGRAM`) — used after lease acquisition for renewals:
- Bind to the acquired client IP on port 68, connected to the server IP on port 67.
- Use `SO_BINDTODEVICE` to restrict to the interface.
- Used for T1 unicast renewals (simple `send()`) and T2 broadcast rebinding.

**Socket transition** (packet → UDP):
When the client receives a DHCPACK and the lease is accepted:
1. Create the UDP socket bound to the new client IP.
2. Drain remaining packets from the packet socket (packets may have been in-flight).
3. Close the packet socket.
4. Switch to UDP mode for all subsequent communication.

If the lease is lost (NAK, expiration, decline), tear down the UDP socket and create a fresh packet socket to restart discovery.

The `dhcproto` crate handles DHCP message encoding/decoding. The IP+UDP framing must be implemented directly (20-byte IP header + 8-byte UDP header + checksums).

### sysfs is not namespace-aware

Code that needs to discover interface properties (MAC address, interface existence) MUST use netlink (via the `rtnetlink` crate), never `/sys/class/net/`. The sysfs filesystem is not namespace-aware: inside a user namespace created with `unshare --user --net`, `/sys/class/net/` shows the host's interfaces, not the namespace's interfaces. This applies everywhere in `netfyr-backend`, not just the DHCP client.

Specifically:
- **MAC address**: query via `rtnetlink` `LinkGet` and extract `LinkAttribute::Address`.
- **Interface existence**: query via `rtnetlink` `LinkGet` filtered by name.
- **Never** read `/sys/class/net/<iface>/address` or check `Path::new("/sys/class/net/<iface>").exists()`.

### Factory interface

```rust
pub struct Dhcpv4Factory {
    interface: String,
    lease: Option<DhcpLease>,
    state_tx: mpsc::Sender<FactoryEvent>,
}

pub enum FactoryEvent {
    LeaseAcquired { policy_name: String, state: State },
    LeaseRenewed { policy_name: String, state: State },
    LeaseExpired { policy_name: String },
    Error { policy_name: String, error: String },
}

impl Dhcpv4Factory {
    /// Start the DHCP client on the given interface.
    /// Returns immediately; lease acquisition runs asynchronously.
    /// Sends FactoryEvent messages via state_tx when lease state changes.
    ///
    /// On start, the factory immediately produces a "pending state" with
    /// `enabled: true` for the interface. This ensures that:
    /// 1. The interface is brought UP so DHCP discovery packets can be sent.
    /// 2. Reconciliation does not tear down the interface while DHCP is pending.
    /// Once a lease is acquired, the produced state is updated to include
    /// addresses, routes, and DNS servers from the lease (operstate: up is retained).
    pub async fn start(
        interface: &str,
        policy_name: &str,
        priority: u32,
        state_tx: mpsc::Sender<FactoryEvent>,
    ) -> Result<Self>;

    /// Stop the DHCP client and release the lease.
    pub async fn stop(&mut self) -> Result<()>;

    /// Get the current produced state.
    /// - Before lease: returns the pending state (enabled: true only).
    /// - After lease: returns the full state (enabled: true + addresses + routes + dns).
    /// - After stop: returns None.
    pub fn current_state(&self) -> Option<&State>;

    /// Get cached lease timing info (lease total/remaining) for the show command.
    pub fn lease_timing(&self) -> Option<LeaseTimingInfo>;
}

pub struct LeaseTimingInfo {
    pub lease_time_secs: u64,
    pub remaining_secs: u64,
}
```

### Lease lifecycle

1. **Discover** (packet socket): Send DHCPDISCOVER broadcast. Source IP `0.0.0.0`, destination `255.255.255.255`.
2. **Offer** (packet socket): Receive DHCPOFFER from a server.
3. **Request** (packet socket): Send DHCPREQUEST for the offered address (broadcast).
4. **Acknowledge** (packet socket): Receive DHCPACK. Lease is now active. Transition: drain packet socket, create UDP socket bound to the acquired IP, close packet socket.
5. **Renew** (UDP socket, at T1, typically 50% of lease time): Send unicast DHCPREQUEST to the server.
6. **Rebind** (UDP socket, at T2, typically 87.5% of lease time): Send broadcast DHCPREQUEST.
7. **Expire**: If no response by lease end, lease expires. Send LeaseExpired event. Tear down UDP socket, create fresh packet socket, restart from step 1.
8. **Release**: On stop(), send DHCPRELEASE to the server via UDP socket.

### Pending state (before lease)

When the factory starts but has not yet acquired a lease, it immediately produces a minimal state that ensures the interface is link-up:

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

This solves the chicken-and-egg problem: DHCP requires the interface to be UP to send discovery packets, but without a produced state the reconciliation engine would see no desired state for the interface and potentially tear it down.

### Produced State (after lease)

When a lease is acquired, the factory updates its produced state to include the full lease data. The `operstate: up` field is retained:

```rust
fn lease_to_state(lease: &DhcpLease, interface: &str, policy_name: &str, priority: u32) -> State {
    let mut fields = IndexMap::new();

    // Interface must stay up
    fields.insert(
        "enabled".to_string(),
        FieldValue { value: Value::Bool(true), provenance: Provenance::UserConfigured },
    );

    // IP address from the lease, with kernel lifetime information.
    // Addresses are stored as maps with `address`, `valid_lft`, and
    // `preferred_lft` keys. The lifetime fields match what the kernel
    // reports via IFA_CACHEINFO, enabling the diff engine to detect
    // lifetime changes during renewals.
    let mut addr_map = IndexMap::new();
    addr_map.insert("address".into(), Value::String(format!("{}/{}", lease.ip, lease.subnet_mask_to_prefix())));
    addr_map.insert("valid_lft".into(), Value::U64(lease.lease_time as u64));
    addr_map.insert("preferred_lft".into(), Value::U64(lease.lease_time as u64));
    fields.insert(
        "addresses".to_string(),
        FieldValue { value: Value::List(vec![Value::Map(addr_map)]), provenance: Provenance::UserConfigured },
    );

    // Default gateway (option 3)
    // The route map MUST include `metric` to match the format produced by the
    // query layer (build_route_value in ethernet.rs). Without it, the route
    // maps compare unequal, causing the diff engine to generate simultaneous
    // add+remove for the same destination.
    if let Some(gateway) = &lease.gateway {
        let mut route = IndexMap::new();
        route.insert("destination".into(), Value::String("0.0.0.0/0".into()));
        route.insert("gateway".into(), Value::String(gateway.to_string()));
        route.insert("metric".into(), Value::U64(100));
        fields.insert(
            "routes".to_string(),
            FieldValue { value: Value::List(vec![Value::Map(route)]), provenance: Provenance::UserConfigured },
        );
    }

    // DNS servers (option 6)
    if !lease.dns_servers.is_empty() {
        fields.insert(
            "dns_servers".to_string(),
            FieldValue {
                value: Value::List(lease.dns_servers.iter().map(|s| Value::String(s.to_string())).collect()),
                provenance: Provenance::UserConfigured,
            },
        );
    }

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

### DhcpLease type

```rust
pub struct DhcpLease {
    pub ip: Ipv4Addr,
    pub subnet_mask: Ipv4Addr,
    pub gateway: Option<Ipv4Addr>,
    pub dns_servers: Vec<Ipv4Addr>,
    pub lease_time: u32,         // seconds
    pub renewal_time: u32,       // T1, seconds
    pub rebind_time: u32,        // T2, seconds
    pub server_id: Ipv4Addr,
    pub acquired_at: Instant,
}

impl DhcpLease {
    pub fn subnet_mask_to_prefix(&self) -> u8;
    pub fn is_expired(&self) -> bool;
    pub fn time_until_renewal(&self) -> Duration;
    pub fn time_until_rebind(&self) -> Duration;
}
```

### Interaction with daemon

The daemon (SPEC-403) manages factory lifecycles:
1. When a DHCPv4 policy is submitted, the daemon starts a `Dhcpv4Factory` for that policy.
2. The factory sends `FactoryEvent` messages on a channel the daemon monitors.
3. On `LeaseAcquired` or `LeaseRenewed`, the daemon updates the policy's produced state and triggers re-reconciliation.
4. On `LeaseExpired`, the daemon removes the policy's produced state and triggers re-reconciliation.
5. When a policy is removed (due to replace-all), the daemon calls `factory.stop()` to release the lease.

### Error handling

- Interface not found: `FactoryEvent::Error` with "interface not found" message.
- No DHCP server responds (timeout): `FactoryEvent::Error` with "DHCP discovery timeout" message. Factory retries with exponential backoff.
- Lease acquisition failure: `FactoryEvent::Error`. Factory retries.
- Network errors during renewal: Fall back to rebind. If rebind fails, lease expires normally.

## Depends on
- SPEC-002 (State, FieldValue types)
- SPEC-007 (Policy types -- DHCPv4 factory type)
- SPEC-010 (daemon test harness)
- SPEC-101 (Backend trait)

## Integration test infrastructure
Integration tests are shell scripts in `tests/`. Each script uses `unshare --user --net` to create an unprivileged network namespace, sets up a veth pair, starts dnsmasq on one end, submits a DHCPv4 policy via `netfyr apply`, and verifies the lease with `ip addr show`. No root required.

### DHCP test topology

DHCP tests use a veth pair inside a single user namespace: `veth-dhcp0` (client side) ↔ `veth-dhcp1` (server side). dnsmasq runs on `veth-dhcp1` and the netfyr DHCP client runs on `veth-dhcp0`. Both processes share the same namespace.

This topology works correctly because:
1. The DHCP client uses a packet socket (`AF_PACKET`/`SOCK_DGRAM`) which receives IP packets on the bound interface regardless of whether the interface has an IP address.
2. dnsmasq uses `--bind-dynamic` (not `--bind-interfaces`) so it can receive broadcast DHCP packets.

This topology will NOT work with a regular UDP socket (`AF_INET`/`SOCK_DGRAM`) DHCP client, because the Linux kernel does not deliver broadcast UDP packets to a socket on an interface that has no IP address. If the DHCP client uses UDP sockets, the integration tests will hang waiting for a lease that never arrives.

### Reconciler must not remove unmanaged interfaces

When the daemon reconciles desired state against actual state, it MUST NOT generate `Remove` operations for interfaces that have no policy. Only interfaces that appear in the effective desired state (from policies or factory-produced states) should be diffed. Interfaces that exist in the system but are not mentioned in any policy must be left completely untouched. This is critical for DHCP tests where the server-side interface (`veth-dhcp1`) must remain UP — tearing it down kills the DHCP server.

Shell test script rules (from SPEC-001):
- **Naming**: `401-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure. Never wrap `netns_setup` or `start_dnsmasq` with `|| exit 0`.
- **Binary path**: locate binaries via `SCRIPT_DIR/../target/debug/netfyr` and `SCRIPT_DIR/../target/debug/netfyr-daemon` (overridable with `NETFYR_BIN` and `NETFYR_DAEMON_BIN` env vars). Check with `[[ ! -x "$NETFYR_BIN" ]]` and `exit 1` if missing.
- **Helpers**: source `tests/helpers.sh` which provides `netns_setup`, `create_veth`, `add_address`, `start_dnsmasq`, `cleanup`, and assertion functions.

### Test scenarios

#### 33. DHCP lease expiry and re-acquisition (`401-dhcpv4-lease-expiry.sh`)
Verifies that the daemon removes the DHCP-assigned address when the lease expires and re-acquires a lease when the DHCP server becomes available again:
1. Create veth pair `veth-dhcp0`/`veth-dhcp1`.
2. Configure `veth-dhcp1` with address `10.99.1.1/24`.
3. Start dnsmasq on `veth-dhcp1` serving `10.99.1.100-10.99.1.200` with a 120-second lease (the minimum dnsmasq allows).
4. Start the daemon with `NETFYR_JOURNAL_DIR` set to a temp directory.
5. Write a DHCP policy for `veth-dhcp0` and run `netfyr apply`.
6. Wait for the DHCP address to appear on `veth-dhcp0` (poll up to 10 s).
7. Kill the dnsmasq process so that T1 renewal and T2 rebind requests fail silently.
8. Wait for the address to disappear from `veth-dhcp0` (poll up to 150 s — the 120 s lease plus margin for event processing and reconciliation).
9. Verify `veth-dhcp0` has no IPv4 address in the `10.99.1.` range.
10. Restart dnsmasq on `veth-dhcp1` with the same DHCP range and lease time.
11. Wait for a DHCP address to reappear on `veth-dhcp0` (poll up to 30 s — the client restarts discovery from scratch after expiry, so initial backoff is short).
12. Verify `veth-dhcp0` has an address in the `10.99.1.` range.

Note: this test takes approximately 2–3 minutes because the minimum dnsmasq lease time is 120 seconds. The polling helper `wait_for_no_address IFACE PREFIX TIMEOUT_SECONDS` (analogous to the existing `wait_for_address`) should be added to `helpers.sh` for this test.

#### 44. DHCP renewal does not flap routes (`401-dhcpv4-renewal-no-route-flap.sh`)
Verifies that DHCP lease renewal does not cause a spurious add+remove cycle on the default route:
1. Set up DHCP topology and acquire a lease.
2. Wait for a T1 renewal to occur.
3. Verify the default route remains present throughout (no flap).

#### 45. DHCP renewal produces no spurious diff (`401-dhcpv4-renewal-no-spurious-diff.sh`)
Verifies that a DHCP renewal with identical parameters does not generate a journal entry with a diff:
1. Set up DHCP topology and acquire a lease.
2. Wait for renewal.
3. Check that the renewal journal entry has an empty diff (or no new entry if nothing changed).

#### 46. DHCP vs static lifetime fields (`401-dhcpv4-vs-static-lifetime.sh`)
Verifies that address lifetime fields (valid_lft, preferred_lft) from DHCP leases are handled correctly alongside static policies.

#### 47. DHCP journal entries per interface (`401-dhcpv4-journal-per-interface.sh`)
Verifies that DHCP journal entries correctly attribute changes to the right interface when multiple DHCP policies exist.

#### 48. All interfaces get changes after DHCP apply (`401-dhcpv4-all-interfaces-get-changes.sh`)
Verifies that reconciliation applies changes to all managed interfaces, not just the one with a new DHCP lease.

#### 55. DHCP renewal no double-count (`401-dhcpv4-renewal-no-double-count.sh`)
Verifies that DHCP renewals with no effective change do not produce duplicate history entries.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=401` to execute this story's shell integration tests. All tests must pass. This is a required verification step — the story is not complete until shell tests pass.

## Acceptance criteria
```gherkin
Feature: DHCPv4 factory
  Scenario: Factory acquires a DHCP lease
    Given a Dhcpv4Factory started on interface "eth0"
    And a DHCP server is running on the network
    When the factory completes the DHCP handshake
    Then a LeaseAcquired event is sent
    And the produced State contains the leased IP address
    And the produced State contains the default gateway route

  Scenario: Lease produces correct State fields
    Given a DHCP lease with IP 10.0.1.50, mask 255.255.255.0, gateway 10.0.1.1, DNS 10.0.1.2
    When lease_to_state is called
    Then the State has addresses=[{address: "10.0.1.50/24", valid_lft: 3600, preferred_lft: 3600}]
    And the State has routes with destination="0.0.0.0/0" gateway="10.0.1.1" metric=100
    And the State has dns_servers=["10.0.1.2"]

  Scenario: Factory sends LeaseRenewed on renewal
    Given a factory with an active lease
    When the lease renewal timer fires and renewal succeeds
    Then a LeaseRenewed event is sent with the updated state

  Scenario: Factory sends LeaseExpired when lease expires
    Given a factory with an active lease
    When the lease expires without successful renewal or rebind
    Then a LeaseExpired event is sent

  Scenario: Factory releases lease on stop
    Given a factory with an active lease
    When stop() is called
    Then a DHCPRELEASE is sent to the server
    And the factory stops cleanly

  Scenario: Factory retries on discovery timeout
    Given a factory started on an interface with no DHCP server
    When the discovery timeout elapses
    Then the factory retries with exponential backoff
    And a FactoryEvent::Error is sent

  Scenario: current_state returns pending state before lease
    Given a newly started factory on interface "eth0"
    When current_state() is called before any lease is acquired
    Then it returns Some(State) with enabled=true and no addresses/routes
    And the state's selector matches interface "eth0"

  Scenario: current_state returns full state after lease
    Given a factory that has acquired a lease with IP 10.0.1.50/24
    When current_state() is called
    Then it returns Some(State) with enabled=true, addresses, routes, and dns

  Scenario: Pending state ensures interface is UP for DHCP discovery
    Given an interface "eth0" that is currently link-down
    When a Dhcpv4Factory is started on "eth0"
    Then the factory's pending state contains enabled=true
    And after reconciliation applies this state, "eth0" is brought up
    And the factory can send DHCP discovery packets

  Scenario: DhcpLease expiry detection
    Given a DhcpLease with lease_time=3600 acquired 3601 seconds ago
    When is_expired() is called
    Then it returns true

  Scenario: Subnet mask to prefix conversion
    Given a DhcpLease with subnet_mask=255.255.255.0
    When subnet_mask_to_prefix() is called
    Then it returns 24

Feature: Integration tests for DHCPv4 factory (shell scripts)
  Scenario: Acquire DHCP lease in namespace
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-dhcp0"/"veth-dhcp1"
    And "veth-dhcp1" has address "10.99.0.1/24" and is link up
    And dnsmasq is running on "veth-dhcp1" serving range 10.99.0.100-10.99.0.200
    And the daemon is started inside the namespace
    And a YAML policy with factory=dhcpv4 for "veth-dhcp0" is applied via `netfyr apply`
    When the script waits up to 10 seconds
    Then `ip addr show veth-dhcp0` includes an address in the range 10.99.0.0/24

  Scenario: DHCP does not tear down unmanaged interfaces
    Given a namespace with veth pairs "veth-dhcp0"/"veth-dhcp1" and "veth-other0"/"veth-other1"
    And "veth-other0" is link up with mtu 1400
    And dnsmasq is running on "veth-dhcp1"
    And only a DHCPv4 policy for "veth-dhcp0" is applied (no policy for veth-other0)
    Then `ip link show veth-other0` still shows UP and mtu 1400

  Scenario: DHCP lease survives daemon restart
    Given a namespace with an active DHCP lease on "veth-dhcp0"
    When the daemon is restarted
    Then the persisted policy is reloaded
    And "veth-dhcp0" re-acquires a lease

Feature: End-to-end DHCP lease expiry and re-acquisition
  Scenario: Address is removed when DHCP lease expires and restored when server returns
    Given a namespace with veth pair "veth-dhcp0"/"veth-dhcp1"
    And dnsmasq serving 10.99.1.100-10.99.1.200 with a 120-second lease on veth-dhcp1
    And the daemon is running with a DHCP policy for veth-dhcp0
    And veth-dhcp0 has acquired an address in the 10.99.1.0/24 range
    When dnsmasq is killed
    And the 120-second lease expires without renewal or rebind
    Then veth-dhcp0 has no address in the 10.99.1.0/24 range
    When dnsmasq is restarted with the same configuration
    Then veth-dhcp0 acquires a new address in the 10.99.1.0/24 range within 30 seconds

Feature: End-to-end DHCP renewal stability
  Scenario: DHCP renewal does not flap default route
    Given a namespace with an active DHCP lease
    When the lease is renewed with the same parameters
    Then the default route remains present throughout (no add+remove cycle)

  Scenario: DHCP renewal with identical parameters produces no spurious diff
    Given a namespace with an active DHCP lease
    When the lease is renewed with identical IP, gateway, and DNS
    Then no new journal entry with a non-empty diff is created

Feature: End-to-end DHCP vs static lifetime fields
  Scenario: DHCP lifetime fields are handled correctly alongside static policies
    Given a namespace with a DHCP lease and a static policy on different interfaces
    When address lifetime fields (valid_lft, preferred_lft) are present from the DHCP lease
    Then the lifetime fields do not interfere with static policy addresses

Feature: End-to-end DHCP journal entries per interface
  Scenario: DHCP journal entries attribute changes to the correct interface
    Given a namespace with multiple DHCP policies on different interfaces
    When each interface acquires a DHCP lease
    Then journal entries correctly attribute changes to the right interface

Feature: End-to-end all interfaces get changes after DHCP apply
  Scenario: Reconciliation applies changes to all managed interfaces after DHCP lease
    Given a namespace with multiple managed interfaces
    When one interface acquires a new DHCP lease
    Then reconciliation applies changes to all managed interfaces, not just the DHCP one

Feature: End-to-end DHCP renewal no double-count
  Scenario: DHCP renewals with no effective change do not produce duplicate history entries
    Given a namespace with an active DHCP lease
    When the lease is renewed with no effective change
    Then no duplicate history entries are produced
```
