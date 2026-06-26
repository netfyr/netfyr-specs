# SPEC-005: YAML Serialization

## What
Implement YAML serialization and deserialization for `State` and `StateSet` in the `netfyr-state` crate. Support policy input parsing (with explicit `selector:` sub-mapping), query output serialization (flat format), multi-document YAML files, and directory-based loading.

### Policy input YAML format

The YAML format for **policy input** separates selector and state into distinct sections. The `selector:` sub-mapping identifies which system entity the state targets, and everything else specifies the desired configuration.

1. **Policy format** -- A YAML document with `kind: policy` wrapping selector and state (handled by SPEC-007):
   ```yaml
   kind: policy
   name: eth0-static
   factory: static
   priority: 100
   selector:
     name: eth0
   state:
     mtu: 1500
     ipv4:
       addresses:
         - 10.0.1.50/24
     ipv6:
       addresses:
         - 2001:db8::50/64
   ```

2. **Bare state shorthand** -- A YAML document with no `kind:` field. The `selector:` is at the top level, and everything else is state:
   ```yaml
   selector:
     name: eth0
   mtu: 1500
   ipv4:
     addresses:
       - 10.0.1.50/24
   ipv6:
     addresses:
       - 2001:db8::50/64
   ```

3. **Explicit state format** -- A YAML document with `kind: state`. Contains the same structure as bare state but explicitly marked:
   ```yaml
   kind: state
   selector:
     name: eth0
   mtu: 9000
   ```

Both bare and explicit state formats deserialize to the same `State`. The `kind` field is not stored on `State` -- it is only used during parsing to determine format. The `type` field (technology type) is NOT specified in policy input -- it is determined by the backend during query based on technology detection and stored in `State.entity_type`.

### Query output YAML format

Query output (`netfyr query`) serializes `State` with `type` from `entity_type` plus selector fields and configuration fields in a flat structure:
```yaml
type: ethernet
name: eth0
mac: aa:bb:cc:dd:ee:ff
driver: e1000
mtu: 1500
ipv4:
  addresses:
    - 10.0.1.50/24
  routes:
    - destination: 0.0.0.0/0
      gateway: 10.0.1.1
      metric: 100
  dns_servers:
    - 10.0.1.2
ipv6:
  link_local: eui64
  dad_transmits: 1
  addresses:
    - fe80::aabb:ccff:fedd:eeff/64
  dns_servers: []
ethernet:
  speed: 1000
```

### Property classification

For **policy input parsing**: the `selector:` key is a sub-mapping parsed as a `Selector`. All remaining top-level keys (excluding `kind` and `selector`) are state fields parsed into `State.fields`. The old flat-format approach of splitting top-level keys via `SELECTOR_KEYS` and `META_KEYS` constants is replaced by the explicit `selector:` sub-mapping.

For **query output serialization**: `type` comes from `State.entity_type`, selector fields (name, driver, mac, pci_path) and configuration fields are flattened at the same level. The serializer needs to know which fields come from the selector vs the fields map.

### Multi-document YAML

A single `.yaml` or `.yml` file may contain multiple YAML documents separated by `---`. Each document is parsed independently, producing one `State` per document. This allows declaring multiple entities in a single file.

### Directory loading

A function `load_dir(path: &Path) -> Result<StateSet>` recursively loads all `.yaml` and `.yml` files from a directory, parses all documents from each file, and collects them into a `StateSet`.

### Serialization (query output)

`State` serializes to the flat query output format by default (no `kind:` field, no `selector:` sub-mapping). The serializer flattens the internal `State` structure into a flat YAML mapping with `type` (from `entity_type`), selector fields, and configuration fields at the same level. This format is used for `netfyr query` output, not for policy input.

### Field value YAML mapping

The `Value` enum maps to YAML as follows:
- `Value::String` -> YAML string
- `Value::U64` / `Value::I64` -> YAML integer
- `Value::Bool` -> YAML boolean
- `Value::IpAddr` -> YAML string (e.g., `"10.0.1.1"` or `"2001:db8::1"`)
- `Value::IpNetwork` -> YAML string (e.g., `"10.0.1.0/24"` or `"2001:db8::/32"`)
- `Value::List` -> YAML sequence
- `Value::Map` -> YAML mapping

Since YAML does not distinguish between IP addresses and strings, deserialization uses heuristics: a string value is first attempted as `IpNetwork` (IPv4 or IPv6 CIDR), then as `IpAddr` (IPv4 or IPv6), and falls back to `String`. Numeric values are parsed as `U64` if non-negative, `I64` if negative. Booleans map directly. When schema validation is available (SPEC-006), the schema provides type hints to disambiguate.

### Address list ordering

When a YAML field contains a list of values (e.g., `addresses`), the order of elements in the YAML is preserved through parsing, serialization, reconciliation, and application to the kernel. This is significant for addresses: the kernel assigns addresses in the order they are added, and the first address becomes the primary (source) address for outgoing traffic. Users rely on this ordering to control which address is primary.

### FieldValue serialization

In YAML, fields are serialized as plain values (without provenance/metadata wrapping). Provenance is not included in the YAML output by default -- it is runtime metadata. When round-tripping through YAML, deserialized `FieldValue` instances get `Provenance::UserConfigured` with the policy_ref from the parent context (or an empty string if standalone).

### Metadata handling

`StateMetadata` is not serialized to YAML in the bare format. When deserializing, a fresh `StateMetadata` is generated via `StateMetadata::new()`. Metadata is only preserved in internal/API serialization formats (JSON), not in user-facing YAML.

## Why
YAML is the primary user-facing configuration format for netfyr. The separated selector/state format makes it explicit which fields identify the target device and which fields declare desired configuration -- this avoids ambiguity in the old flat format where selector and configuration fields were mixed at the same level. Query output uses a flat format for readability since it represents a single resolved entity where the distinction is less important. Multi-document support allows grouping related configurations in a single file (e.g., an interface and its DNS settings). Directory loading enables the `/etc/netfyr/policies/` pattern where each file describes one or more entities and `netfyr apply /etc/netfyr/policies/` loads everything.

## User interaction
Users write YAML files with `selector:` sub-mappings and run `netfyr apply <file-or-dir>`. The CLI and policy layer use `load_dir()` and `parse_yaml()` to convert files into `StateSet` values for reconciliation. Query output (`netfyr query`) uses the flat serialization format.

## Implementation details
- Crate: `netfyr-state`
- Files:
  - `src/serde.rs` -- custom serde implementations for YAML format handling, `Value` deserialization heuristics, selector sub-mapping parsing, query output serialization
  - `src/loader.rs` -- `parse_yaml(input: &str) -> Result<Vec<State>>` for multi-document parsing, `load_file(path: &Path) -> Result<Vec<State>>`, `load_dir(path: &Path) -> Result<StateSet>`
  - `src/lib.rs` -- update to re-export parsing/loading functions
- Dependencies (external crates):
  - `serde_yaml` -- YAML parsing and emission
  - `walkdir` -- recursive directory traversal for `load_dir`

### parse_yaml pseudocode
```
fn parse_yaml(input: &str) -> Result<Vec<State>> {
    let mut results = Vec::new();
    for document in serde_yaml::Deserializer::from_str(input) {
        let raw: serde_yaml::Value = Deserialize::deserialize(document)?;
        // Check if "kind" field exists and its value
        // If absent or "state": parse as State
        // If other kind: return error (or skip, depending on context)
        let entity = parse_raw_to_state(raw)?;
        results.push(entity);
    }
    Ok(results)
}

fn parse_raw_to_state(raw: serde_yaml::Value) -> Result<State> {
    let map = raw.as_mapping().ok_or("expected a YAML mapping")?;

    // Extract selector from the "selector:" sub-mapping
    let selector = if let Some(sel_value) = map.get("selector") {
        serde_yaml::from_value::<Selector>(sel_value.clone())?
    } else {
        Selector::default()
    };

    // entity_type is NOT extracted from policy input -- it is left empty/unset.
    // It will be determined later by the backend during query based on
    // technology detection when the selector matches an actual device.
    let entity_type = String::new();

    // Everything else (except "kind" and "selector") goes to fields
    let mut fields = IndexMap::new();
    for (key, value) in map {
        let key_str = key.as_str().unwrap();
        if key_str == "kind" || key_str == "selector" {
            continue;
        }
        fields.insert(key_str.to_string(), deserialize_value(value)?);
    }

    Ok(State {
        entity_type,
        selector,
        fields,
        metadata: StateMetadata::new(),
        policy_ref: None,
        priority: 100,
    })
}
```

### Value deserialization heuristic
When deserializing a YAML value into `Value` without schema context:
1. YAML boolean -> `Value::Bool`
2. YAML integer >= 0 -> `Value::U64`
3. YAML integer < 0 -> `Value::I64`
4. YAML string -> try parse as `IpNetwork` (IPv4 or IPv6 CIDR), then `IpAddr` (IPv4 or IPv6), then keep as `Value::String`
5. YAML sequence -> `Value::List` (recurse for each element; order is preserved)
6. YAML mapping -> `Value::Map` (recurse for each value)

### Serialization pseudocode (query output)
```
fn serialize_state(state: &State) -> serde_yaml::Value {
    let mut map = serde_yaml::Mapping::new();

    // Write type from entity_type (set by backend during query)
    if !state.entity_type.is_empty() {
        map.insert("type".into(), state.entity_type.clone().into());
    }

    // Write selector properties (flattened at top level for query output)
    if let Some(name) = &state.selector.name {
        map.insert("name".into(), name.clone().into());
    }
    if let Some(driver) = &state.selector.driver {
        map.insert("driver".into(), driver.clone().into());
    }
    // ... other selector fields (mac, pci_path)

    // Write configuration fields
    for (key, field_value) in &state.fields {
        map.insert(key.clone().into(), serialize_value(&field_value.value));
    }

    serde_yaml::Value::Mapping(map)
}
```

### load_dir behavior
- Recursively walk the directory
- Include only files with `.yaml` or `.yml` extensions
- Skip hidden files (starting with `.`)
- Parse each file, collecting all `State` values
- Insert each into a `StateSet` (key conflicts within a directory are errors)
- Return the final `StateSet`

## Depends on
- SPEC-002
- SPEC-003

## Acceptance criteria
```gherkin
Feature: YAML deserialization of states (policy input format)
  Scenario: Parse bare state with selector sub-mapping and ipv4/ipv6 sub-objects
    Given a YAML string:
      """
      selector:
        name: eth0
      mtu: 1500
      ipv4:
        addresses:
          - 10.0.1.50/24
      ipv6:
        addresses:
          - 2001:db8::50/64
      """
    When parse_yaml() is called
    Then it returns one State
    And entity_type is empty (not set in policy input -- determined later by backend)
    And selector.name is Some("eth0")
    And fields contains "mtu" with Value::U64(1500)
    And fields contains "ipv4" with Value::Map containing "addresses" as a List with one IPv4 IpNetwork value
    And fields contains "ipv6" with Value::Map containing "addresses" as a List with one IPv6 IpNetwork value

  Scenario: Parse bare state with driver selector
    Given a YAML string:
      """
      selector:
        driver: ixgbe
      mtu: 9000
      """
    When parse_yaml() is called
    Then it returns one State
    And entity_type is empty (not set in policy input)
    And selector.driver is Some("ixgbe")
    And selector.name is None
    And fields contains "mtu" with Value::U64(9000)

  Scenario: Parse explicit format with kind: state
    Given a YAML string:
      """
      kind: state
      selector:
        name: eth0
      mtu: 9000
      """
    When parse_yaml() is called
    Then it returns one State with mtu=9000
    And the result is identical to the bare format (kind is not stored)

  Scenario: Parse multi-document YAML
    Given a YAML string with two documents separated by "---":
      """
      selector:
        name: eth0
      mtu: 1500
      ---
      selector:
        name: eth1
      mtu: 9000
      """
    When parse_yaml() is called
    Then it returns two State values
    And the first has selector.name "eth0" and mtu 1500
    And the second has selector.name "eth1" and mtu 9000

  Scenario: Parse route objects within ipv4 sub-object
    Given a YAML string:
      """
      selector:
        name: eth0
      ipv4:
        routes:
          - destination: 0.0.0.0/0
            gateway: 10.0.1.1
            metric: 100
      """
    When parse_yaml() is called
    Then fields contains "ipv4" as a Value::Map
    And ipv4 contains "routes" as a Value::List
    And the first route element is a Value::Map with keys "destination", "gateway", "metric"

  Scenario: Selector properties are in the selector sub-mapping, not in fields
    Given a YAML string:
      """
      selector:
        name: eth0
        driver: e1000
      mtu: 1500
      """
    When parse_yaml() is called
    Then selector.name is Some("eth0")
    And selector.driver is Some("e1000")
    And fields does NOT contain "name", "driver", or "selector"
    And fields contains only "mtu"

  Scenario: String values that look like IPv4 addresses are parsed as IpAddr
    Given a YAML field value "10.0.1.1"
    When deserialized as a Value
    Then it becomes Value::IpAddr(IpAddr::V4(10.0.1.1))

  Scenario: String values that look like IPv6 addresses are parsed as IpAddr
    Given a YAML field value "2001:db8::1"
    When deserialized as a Value
    Then it becomes Value::IpAddr(IpAddr::V6(2001:db8::1))

  Scenario: String values that look like IPv4 CIDR are parsed as IpNetwork
    Given a YAML field value "10.0.1.0/24"
    When deserialized as a Value
    Then it becomes Value::IpNetwork(IpNetwork::V4(10.0.1.0/24))

  Scenario: String values that look like IPv6 CIDR are parsed as IpNetwork
    Given a YAML field value "2001:db8::/32"
    When deserialized as a Value
    Then it becomes Value::IpNetwork(IpNetwork::V6(2001:db8::/32))

  Scenario: Link-local IPv6 CIDR is parsed as IpNetwork
    Given a YAML field value "fe80::1/64"
    When deserialized as a Value
    Then it becomes Value::IpNetwork(IpNetwork::V6(fe80::1/64))

  Scenario: Plain strings remain as strings
    Given a YAML field value "802.3ad"
    When deserialized as a Value
    Then it becomes Value::String("802.3ad")

  Scenario: Boolean values are parsed correctly
    Given a YAML field value true
    When deserialized as a Value
    Then it becomes Value::Bool(true)

  Scenario: Negative integers are parsed as I64
    Given a YAML field value -1
    When deserialized as a Value
    Then it becomes Value::I64(-1)

Feature: YAML serialization of states (query output format)
  Scenario: Serialize State to flat query output format with ipv4/ipv6 sub-objects
    Given a State with entity_type "ethernet", selector name "eth0", field mtu=1500, and ipv4={addresses: ["10.0.1.50/24"]}
    When serialized to YAML (query output format)
    Then the output contains "type: ethernet" (from entity_type)
    And the output contains "name: eth0" at the top level (flattened from selector)
    And the output contains "mtu: 1500" at the top level
    And the output contains an "ipv4:" sub-object with "addresses:" list
    And the output does not contain "kind:"
    And the output does not contain "selector:" or "fields:" sub-mappings

  Scenario: Serialize State with explicit kind
    Given a State with entity_type "ethernet"
    When serialized with the explicit format option
    Then the output contains "kind: state" as the first field

  Scenario: Input and output formats differ (not a symmetric round-trip)
    Given a State with entity_type "ethernet", selector name "eth0", and various field types (string, integer, boolean, IP, list, map)
    When serialized to YAML (query output format) and then deserialized back (policy input format)
    Then the deserialized State has the same selector and field values
    But entity_type is empty in the deserialized result (since "type" from query output is not parsed as entity_type in policy input)
    And metadata is regenerated (not preserved through YAML round-trip)
    Note: input format uses selector: sub-mapping while output format uses flat structure, so round-trip is not symmetric

Feature: Directory loading
  Scenario: Load all YAML files from a directory
    Given a directory containing:
      - eth0.yaml with content:
        """
        selector:
          name: eth0
        mtu: 1500
        ipv4:
          addresses:
            - 10.0.1.50/24
        """
      - dns.yaml (one dns state with selector)
      - bond.yml (one bond state with selector)
    When load_dir() is called on the directory
    Then the resulting StateSet contains 3 entities

  Scenario: Load multi-document file from directory
    Given a directory containing:
      - interfaces.yaml with content:
        """
        selector:
          name: eth0
        mtu: 1500
        ---
        selector:
          name: eth1
        mtu: 9000
        """
    When load_dir() is called on the directory
    Then the resulting StateSet contains 2 entities

  Scenario: Skip hidden files in directory
    Given a directory containing:
      - eth0.yaml (one state with selector)
      - .backup.yaml (should be skipped)
    When load_dir() is called on the directory
    Then the resulting StateSet contains 1 entity
    And .backup.yaml is not loaded

  Scenario: Error on duplicate entity keys within a directory
    Given a directory containing:
      - file1.yaml (selector name "eth0" with mtu=1500)
      - file2.yaml (selector name "eth0" with mtu=9000)
    When load_dir() is called on the directory
    Then it returns an error indicating a duplicate key for eth0

  Scenario: Error on invalid YAML
    Given a directory containing a file with invalid YAML syntax
    When load_dir() is called on the directory
    Then it returns an error with the filename and parse error details

  Scenario: Empty directory returns empty StateSet
    Given an empty directory
    When load_dir() is called on the directory
    Then the resulting StateSet is empty and has len() 0
```
