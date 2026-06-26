# SPEC-102: rtnetlink Query for Network Interfaces

## What
Implement the `NetworkBackend::query` method for network interfaces (ethernet and WiFi) using the `rtnetlink` crate. This implementation queries the Linux kernel via netlink sockets to discover non-virtual interfaces and their current state, mapping kernel attributes to `State` fields. Technology detection determines whether each interface is ethernet or WiFi, populating the appropriate sub-object (`ethernet:` with speed, or `wifi:` with mode/ssid/frequency). Supports querying all interfaces or filtering by selector criteria (name, driver, MAC address, type, etc.). All returned field values are marked with provenance `KernelDefault` since they represent the running system state as reported by the kernel.

## Why
The backend abstraction requires at least one concrete implementation to be useful. Network interfaces are the most fundamental network entity type and the starting point for all networking configuration. The rtnetlink crate provides safe, async Rust bindings to the Linux netlink protocol, which is the standard kernel interface for network configuration on Linux. Querying the current system state is prerequisite to computing diffs and applying changes.

## User interaction
Users interact with this indirectly through CLI commands:
- `netfyr query` -- lists all network interfaces and their state
- `netfyr query --selector name=eth0` -- queries a specific interface
- `netfyr query --selector type=ethernet` -- queries only ethernet interfaces
- `netfyr apply` / `netfyr apply --dry-run` -- internally queries current state to compute diffs

The query result is a `StateSet` containing `State` entries that the CLI formats for display or the reconciliation engine uses for diff computation.

## Implementation details
- Crate: `netfyr-backend`
- Files: `src/netlink/mod.rs`, `src/netlink/interface.rs`, `src/netlink/query.rs`
- Dependencies (external crates): `rtnetlink` (async netlink interface), `netlink-packet-route` (netlink message types), `tokio` (async runtime), `futures` (stream processing)

### Module structure

**`src/netlink/mod.rs`**:
- Declares the `netlink` module with submodules `interface`, `query`.
- Exports `NetlinkBackend` struct.
- `NetlinkBackend` holds an `rtnetlink::Handle` (or creates one on demand from a new connection).
- Implements `NetworkBackend` for `NetlinkBackend`, supporting both `EntityType::Ethernet` and `EntityType::Wifi`.

**`src/netlink/query.rs`**:
- Contains shared query utilities used across entity types.
- `establish_connection() -> Result<(Connection, Handle, ...)>` -- creates a new netlink connection.
- `matches_selector(link_info: &LinkInfo, selector: &Selector) -> bool` -- checks if a discovered link matches the given selector criteria.
- Helper functions for extracting netlink message attributes.

**`src/netlink/interface.rs`**:
- `query_interfaces(handle: &Handle, selector: Option<&Selector>) -> Result<StateSet>` -- main query function.
- Flow:
  1. Use `handle.link().get().execute()` to list all links.
  2. Filter to non-virtual interfaces (check `ARPHRD_ETHER` link type, exclude virtual types like vlan/bridge/bond by checking `link_info` kind attribute).
  3. If selector is provided, further filter by matching criteria.
  4. For each matching link, run technology detection to determine if the interface is ethernet or WiFi. Set the `type` field accordingly.
  5. For each matching link, extract common attributes into `State` fields.
  6. Populate the technology-specific sub-object: `ethernet:` (with `speed`) for ethernet interfaces, `wifi:` (with `mode`, `ssid`, `frequency`) for WiFi interfaces. Interfaces that match neither get no sub-object.
  7. Use `handle.address().get().execute()` to dump all addresses, match by interface index. Separate into IPv4 (`AddressFamily::Inet`) and IPv6 (`AddressFamily::Inet6`), populating `ipv4.addresses` and `ipv6.addresses` respectively. For IPv6 addresses, include DAD state from address flags (`IFA_F_TENTATIVE`, `IFA_F_DADFAILED`, `IFA_F_DEPRECATED`) as `dad_state` in the address map. The addresses within each family are returned in the order reported by the kernel.
  8. Dump routes for both IPv4 (`AddressFamily::Inet`) and IPv6 (`AddressFamily::Inet6`), match by output interface index. Kernel-managed routes (protocol=kernel) are filtered out. The `protocol` field is stripped. IPv4 routes go to `ipv4.routes`, IPv6 routes go to `ipv6.routes`.
  9. Populate `ipv6.link_local` based on the interface's `addr_gen_mode` (from `IFLA_INET6_ADDR_GEN_MODE` netlink attribute or `/proc/sys/net/ipv6/conf/<iface>/addr_gen_mode`): 0 → `"eui64"`, 1 → `"none"`.
  10. Populate `ipv6.dad_transmits` from `/proc/sys/net/ipv6/conf/<iface>/dad_transmits`.
  11. Populate `ipv4.dns_servers` and `ipv6.dns_servers` from system resolver (split by address family).
  12. Build and return `StateSet`.

### Field mapping (netlink attributes to State fields)

#### Common fields

| State field | Netlink source | Notes |
|---|---|---|
| `name` | `IFLA_IFNAME` from link message | String, always present |
| `type` | Technology detection (see below) | String: `"ethernet"`, `"wifi"`, or absent for unknown |
| `mtu` | `IFLA_MTU` from link message | u32 |
| `mac` | `IFLA_ADDRESS` from link message | 6-byte hardware address, formatted as `aa:bb:cc:dd:ee:ff` |
| `carrier` | `IFLA_CARRIER` from link message | bool (1 = up, 0 = down; absent defaults to false) |
| `enabled` | `IFF_UP` flag from link header | bool; true if the interface is administratively up |
| `driver` | `/sys/class/net/<name>/device/driver` symlink basename | String, e.g., `e1000`, `ixgbe`, `iwlwifi`; None for virtual interfaces |
| `ipv4.addresses` | From address dump (`RTM_GETADDR`), filtered by `ifa_index` and `AddressFamily::Inet` | List of CIDR strings, e.g., `["10.0.1.50/24"]`; order matches kernel addition order |
| `ipv4.routes` | From route dump (`RTM_GETROUTE`), filtered by `oif` and `AddressFamily::Inet` | List of route objects; kernel-managed routes (protocol=kernel) excluded; protocol field stripped |
| `ipv4.dns_servers` | From system resolver | List of IPv4 DNS server addresses |
| `ipv6.addresses` | From address dump (`RTM_GETADDR`), filtered by `ifa_index` and `AddressFamily::Inet6` | List of address maps with CIDR and `dad_state`; e.g., `[{"address": "2001:db8::1/64", "dad_state": "preferred"}, {"address": "fe80::1/64", "dad_state": "preferred"}]` |
| `ipv6.routes` | From route dump (`RTM_GETROUTE`), filtered by `oif` and `AddressFamily::Inet6` | List of route objects; kernel-managed routes excluded; protocol field stripped |
| `ipv6.dns_servers` | From system resolver | List of IPv6 DNS server addresses |
| `ipv6.link_local` | `IFLA_INET6_ADDR_GEN_MODE` or procfs | String: `"eui64"` (mode 0) or `"none"` (mode 1) |
| `ipv6.dad_transmits` | `/proc/sys/net/ipv6/conf/<iface>/dad_transmits` | Integer, number of DAD NS probes |

#### Ethernet sub-object fields

| State field | Source | Notes |
|---|---|---|
| `ethernet.speed` | Read from `/sys/class/net/<name>/speed` | u64 in Mbps; may be unavailable if link is down, set to None |

Only populated when technology detection identifies the interface as ethernet.

#### WiFi sub-object fields

| State field | Source | Notes |
|---|---|---|
| `wifi.mode` | nl80211 or `/sys/class/net/<name>/type` | String: `"station"`, `"ap"`, `"monitor"`, etc. |
| `wifi.ssid` | nl80211 or `/sys/class/net/<name>/wireless` | String; None if not associated |
| `wifi.frequency` | nl80211 | u32 in MHz; None if not associated |

Only populated when technology detection identifies the interface as WiFi.

### Technology detection

Technology detection determines whether a non-virtual interface is ethernet or WiFi:

1. **WiFi**: Check for the `/sys/class/net/<name>/phy80211` symlink. If present, the interface is WiFi.
2. **Ethernet**: `ARPHRD_ETHER` link type + no virtual `IFLA_INFO_KIND` + not WiFi (from step 1) → ethernet.
3. **Unknown/virtual**: Interfaces matching neither condition get no technology-specific sub-object populated.

The `type` field on the returned `State` is set to the detected technology (`"ethernet"` or `"wifi"`).

Note: The sysfs-based WiFi detection (`phy80211` symlink) is not namespace-aware, which is the same caveat that applies to `speed` and `driver` lookups.

### Selector matching

When a selector is provided, filter links based on:
- `name`: exact string match against `IFLA_IFNAME`
- `mac`: exact match against `IFLA_ADDRESS` (case-insensitive hex comparison)
- `driver`: exact match against driver name
- `pci-path`: match against `/sys/class/net/<name>/device` PCI path
- `labels`: not available from kernel; skip (labels come from policy metadata)

Multiple selector fields use AND logic (all specified criteria must match).

### Provenance

All fields returned from a kernel query are tagged with `Provenance::KernelDefault`. This distinguishes them from fields that were explicitly configured by a user policy (`Provenance::UserConfigured`) or detected from external tools (`Provenance::ExternalTool`).

### Error handling

- If the netlink connection fails, return `BackendError::QueryFailed`.
- If a specific interface requested by name does not exist, return `BackendError::NotFound`.
- If permission is denied (non-root querying restricted info), return `BackendError::PermissionDenied`.
- Individual attribute parse failures are logged as warnings; the field is omitted from the State rather than failing the entire query.

## Depends on
- SPEC-002 (State, field definitions, and provenance types in netfyr-state)
- SPEC-101 (NetworkBackend trait that this implements)

## Integration test infrastructure
Integration tests are shell scripts in `tests/`. Each script uses `unshare --user --net` to create an unprivileged network namespace, sets up veth pairs with known configuration via `ip` commands, runs `netfyr query` as a subprocess, and verifies the output. No root required.

Shell test script rules (from SPEC-001):
- **Naming**: `102-description.sh` — the Makefile discovers tests via `tests/[0-9]*.sh`.
- **No skip**: if a prerequisite is missing (binary, `unshare`, `dnsmasq`), the script must `echo "FAIL: ..." >&2; exit 1`. Never `exit 0` on failure. Never wrap `netns_setup` or `start_dnsmasq` with `|| exit 0`.
- **Binary path**: locate binaries via `SCRIPT_DIR/../target/debug/netfyr` (overridable with `NETFYR_BIN` env var). Check with `[[ ! -x "$NETFYR_BIN" ]]` and `exit 1` if missing.
- **Helpers**: source `tests/helpers.sh` which provides `netns_setup`, `create_veth`, `add_address`, `start_dnsmasq`, `cleanup`, and assertion functions.

## Verification
In addition to `cargo test` and `cargo clippy`, run `make integration-test SPEC=102` to execute this story's shell integration tests. All tests must pass. This is a required verification step — the story is not complete until shell tests pass.

## Acceptance criteria
```gherkin
Feature: Query network interfaces via rtnetlink
  Scenario: Query all interfaces on a system with two NICs
    Given a Linux system with ethernet interfaces "eth0" and "eth1"
    And both interfaces are of type ARPHRD_ETHER
    When query is called with no selector
    Then the result is Ok containing a StateSet with 2 entities
    And each entity has type "ethernet"
    And each entity has fields: name, mtu, mac

  Scenario: Query a specific interface by name
    Given a Linux system with ethernet interfaces "eth0" and "eth1"
    When query is called with selector name="eth0"
    Then the result is Ok containing a StateSet with 1 entity
    And the entity has selector name "eth0"
    And the entity has the correct mtu, mac, and carrier values for eth0

  Scenario: Query interface separates IPv4 and IPv6 addresses into sub-objects
    Given an ethernet interface "eth0" with addresses "10.0.1.50/24" and "fe80::1/64" and "2001:db8::1/64"
    When query is called for "eth0"
    Then the entity's "ipv4" sub-object contains addresses ["10.0.1.50/24"]
    And the entity's "ipv6" sub-object contains addresses with entries for "fe80::1/64" and "2001:db8::1/64"
    And each IPv6 address entry includes a "dad_state" field
    And all address fields have provenance KernelDefault

  Scenario: Query interface separates IPv4 and IPv6 routes into sub-objects
    Given an ethernet interface "eth0" with an IPv4 default route via "10.0.1.1" and an IPv6 default route via "fe80::gw"
    When query is called for "eth0"
    Then the entity's "ipv4.routes" contains the IPv4 default route
    And the entity's "ipv6.routes" contains the IPv6 default route
    And kernel-managed routes (protocol=kernel) are excluded from both
    And the protocol field is stripped from all returned routes

  Scenario: Query reports IPv6 DAD state on addresses
    Given an ethernet interface "eth0" with an IPv6 address "2001:db8::1/64" that has completed DAD
    When query is called for "eth0"
    Then the ipv6.addresses entry for "2001:db8::1/64" has dad_state "preferred"

  Scenario: Query reports IPv6 link_local method
    Given an ethernet interface "eth0" with addr_gen_mode 0 (EUI-64)
    When query is called for "eth0"
    Then the entity's "ipv6.link_local" field is "eui64"

  Scenario: Query reports IPv6 dad_transmits
    Given an ethernet interface "eth0" with /proc/sys/net/ipv6/conf/eth0/dad_transmits = 1
    When query is called for "eth0"
    Then the entity's "ipv6.dad_transmits" field is 1

  Scenario: All queried fields have KernelDefault provenance
    Given an ethernet interface "eth0" with mtu 1500
    When query is called for "eth0"
    Then every field in the returned State has provenance KernelDefault

  Scenario: Query by MAC address selector
    Given ethernet interfaces "eth0" (mac aa:bb:cc:dd:ee:01) and "eth1" (mac aa:bb:cc:dd:ee:02)
    When query is called with selector mac="aa:bb:cc:dd:ee:02"
    Then the result contains exactly one entity with name "eth1"

  Scenario: Query by driver selector
    Given ethernet interface "eth0" using driver "ixgbe" and "eth1" using driver "e1000"
    When query is called with selector driver="ixgbe"
    Then the result contains exactly one entity with name "eth0"

  Scenario: Query with multiple selector fields uses AND logic
    Given ethernet interfaces "eth0" (driver: ixgbe, mac: aa:bb:cc:dd:ee:01) and "eth1" (driver: ixgbe, mac: aa:bb:cc:dd:ee:02)
    When query is called with selector driver="ixgbe" AND mac="aa:bb:cc:dd:ee:01"
    Then the result contains exactly one entity with name "eth0"

  Scenario: Query excludes virtual aggregate interfaces
    Given interfaces "eth0" (ethernet), "wlan0" (wifi), "br0" (bridge), "bond0" (bond), "vlan100" (vlan)
    When query is called with no selector
    Then the result contains "eth0" and "wlan0"
    And bridge, bond, and vlan interfaces are excluded

  Scenario: Query for non-existent interface returns NotFound
    Given no interface named "eth99" exists on the system
    When query is called with selector name="eth99"
    Then the result is Err with BackendError::NotFound

  Scenario: Query handles interface with link down gracefully
    Given an ethernet interface "eth0" with carrier down and no link speed available
    When query is called for "eth0"
    Then the entity has carrier=false
    And the ethernet.speed field is None (omitted)
    And other fields (name, mtu, mac) are still present

  Scenario: query_all includes all interfaces
    Given a NetlinkBackend that supports entity types "ethernet" and "wifi"
    When query_all is called
    Then the result includes all non-virtual interfaces on the system
    And each has the same fields as an individual query would return

  Scenario: Ethernet interface has ethernet sub-object with speed
    Given an ethernet interface "eth0" with carrier up and link speed 1000 Mbps
    When query is called for "eth0"
    Then the entity has type "ethernet"
    And the entity has an "ethernet" sub-object
    And ethernet.speed is 1000

  Scenario: WiFi interface query with wifi sub-object
    Given a WiFi interface "wlan0" associated to SSID "MyNetwork" at 5180 MHz in station mode
    When query is called for "wlan0"
    Then the entity has type "wifi"
    And the entity has a "wifi" sub-object
    And wifi.mode is "station"
    And wifi.ssid is "MyNetwork"
    And wifi.frequency is 5180

  Scenario: Virtual interface with no technology sub-object
    Given a non-virtual interface "dummy0" that is neither ethernet nor WiFi
    When query is called for "dummy0"
    Then the entity has no "ethernet" sub-object
    And the entity has no "wifi" sub-object
    And the type field is absent

  Scenario: Query includes both ethernet and WiFi interfaces
    Given ethernet interface "eth0" and WiFi interface "wlan0"
    When query is called with no selector
    Then the result contains both "eth0" and "wlan0"
    And "eth0" has type "ethernet" with an ethernet sub-object
    And "wlan0" has type "wifi" with a wifi sub-object

Feature: Integration tests for network interface query (shell scripts)
  Scenario: Query veth interface in namespace shows ipv4/ipv6 sub-objects
    Given a shell script running inside `unshare --user --net`
    And a veth pair "veth-test0"/"veth-test1" with "veth-test0" at mtu 1400 and address "10.99.0.1/24"
    When `netfyr query --selector name=veth-test0` is run
    Then the output shows veth-test0 with mtu=1400
    And the output contains an "ipv4:" sub-object with address 10.99.0.1/24
    And the output contains an "ipv6:" sub-object with link-local address and dad_state

  Scenario: Query returns both ends of a veth pair
    Given a namespace with a veth pair "veth-a"/"veth-b"
    When `netfyr query` is run
    Then the output includes both veth-a and veth-b

  Scenario: Query by MAC address in namespace
    Given a namespace with a veth pair
    And the MAC address of "veth-test0" is captured via `ip link show`
    When `netfyr query --selector mac=$MAC` is run
    Then the output contains exactly veth-test0
```
