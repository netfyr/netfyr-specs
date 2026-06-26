# SPEC-006: Entity Schema Validation

## What
Implement JSON Schema-based validation for entity types in `netfyr-state`. Schemas are embedded in the binary at compile time and define which fields are valid for each entity type, their types and constraints, whether they are required or optional, and whether they are writable (can be set in policies) or read-only (only returned by queries).

### Components

1. **`SchemaRegistry`** -- A registry that holds all entity type schemas and provides validation. Methods:
   - `new() -> SchemaRegistry` -- creates a registry pre-loaded with all embedded schemas
   - `validate(state: &State) -> Result<(), ValidationErrors>` -- validates an State against the schema for its entity_type. Returns all validation errors (not just the first).
   - `validate_writable(state: &State) -> Result<(), ValidationErrors>` -- like `validate()`, but also rejects any read-only fields that are present. Used when validating user-provided policy state (users should not set read-only fields).
   - `get_schema(entity_type: &str) -> Option<&EntitySchema>` -- get the parsed schema for an entity type
   - `entity_types() -> Vec<&str>` -- list all known entity types
   - `field_info(entity_type: &str, field: &str) -> Option<FieldSchemaInfo>` -- get metadata about a specific field (type, constraints, required, writable)

2. **`EntitySchema`** -- Parsed representation of a JSON Schema for one entity type. Contains the raw JSON Schema for validation and parsed field metadata for programmatic access.

3. **`FieldSchemaInfo`** -- Metadata about a single field:
   - `field_type: FieldType` -- the expected type (String, Integer, Bool, Array, Object, IpAddress, IpNetwork, MacAddress)
   - `required: bool`
   - `writable: bool` -- false means read-only
   - `keep_when_absent: bool` -- when true, the current kernel value is preserved if the field is absent from the desired state (e.g., `mtu`, `enabled`)
   - `constraints: Option<FieldConstraints>` -- min/max for integers, pattern for strings, item schema for arrays
   - `description: Option<String>`
   - `comparison_keys: Vec<String>` -- for list-of-maps fields, two items are considered equal if they agree on these keys regardless of other keys (empty means use PartialEq)

4. **`ValidationErrors`** -- A collection of `ValidationError` values, each containing:
   - `field: String` -- the field path (e.g., `"mtu"`, `"routes[0].gateway"`)
   - `message: String` -- human-readable error description
   - `kind: ValidationErrorKind` -- enum: `InvalidType`, `OutOfRange`, `UnknownField`, `MissingRequired`, `ReadOnlyField`, `InvalidFormat`, `ConstraintViolation`

### Entity schemas

Each device type has its own schema that inherits shared property fragments via the `x-netfyr-inherit` mechanism. Technology-specific fields live in sub-objects (e.g., `ethernet`, `wifi`).

**Schema files:**
- **`ethernet.json`** — `x-netfyr-inherit: ["ipv4", "ipv6", "link"]`, adds `ethernet` sub-object property
- **`wifi.json`** — `x-netfyr-inherit: ["ipv4", "ipv6", "link"]`, adds `wifi` sub-object property
- **`ipv4.json`** — IPv4 configuration sub-object: `addresses`, `routes`, `dns_servers`
- **`ipv6.json`** — IPv6 configuration sub-object: `addresses`, `routes`, `dns_servers`, `dns_search`, `nat64_prefix`, `link_local`, `dad_transmits`
- **`link.json`** — shared link-level properties: `type`, `name`, `mac`, `carrier`, `enabled`, `mtu`, `driver`

At startup, `SchemaRegistry::new()` resolves `x-netfyr-inherit` by merging fragment properties into each entity schema (collisions panic).

**Ethernet schema fields** (after inheritance resolution):

| Field | Type | Constraints | Required | Writable | Source | Description |
|---|---|---|---|---|---|---|
| `type` | string | — | no | **read-only** | link | Technology type (e.g., "ethernet") |
| `name` | string | — | no | **read-only** | link | Interface name |
| `mac` | string | MAC format | no | **read-only** | link | Hardware MAC address |
| `carrier` | boolean | — | no | **read-only** | link | Whether the link has carrier |
| `enabled` | boolean | — | no | yes (keep-when-absent) | link | Admin up/down |
| `mtu` | integer | min: 68, max: 65535 | no | yes (keep-when-absent) | link | MTU |
| `driver` | string | — | no | **read-only** | link | Kernel driver name |
| `ipv4` | object | see below | no | yes (keep-when-absent) | ipv4 | IPv4 configuration |
| `ipv6` | object | see below | no | yes (keep-when-absent) | ipv6 | IPv6 configuration |
| `ethernet` | object | optional | no | **read-only** | ethernet | Ethernet-specific properties |

**Ethernet sub-object:**
| Field | Type | Writable | Description |
|---|---|---|---|
| `speed` | integer (min: 0) | **read-only** | Negotiated link speed in Mbps |

**IPv4 sub-object fields:**
| Field | Type | Constraints | Writable | Description |
|---|---|---|---|---|
| `addresses` | array | CIDR string or map with lifetimes; no duplicates; comparison-key: `address` | yes | IPv4 addresses |
| `routes` | array of objects | see route schema below | yes | IPv4 routes |
| `dns_servers` | array of strings | — | **read-only** | IPv4 DNS servers |

**IPv6 sub-object fields:**
| Field | Type | Constraints | Writable | Description |
|---|---|---|---|---|
| `addresses` | array | CIDR string or map with lifetimes and optional dad_state; no duplicates; comparison-key: `address` | yes | IPv6 addresses |
| `routes` | array of objects | see route schema below | yes | IPv6 routes |
| `dns_servers` | array of strings | — | **read-only** | IPv6 DNS servers (from RDNSS or DHCPv6) |
| `dns_search` | array of strings | — | **read-only** | DNS search domains (from DNSSL or DHCPv6) |
| `nat64_prefix` | string | CIDR format | **read-only** | NAT64 prefix (from PREF64 RA option) |
| `link_local` | string | enum: `"eui64"`, `"none"` | yes (keep-when-absent) | Link-local address generation method (default: `"eui64"`) |
| `dad_transmits` | integer | min: 0 | yes (keep-when-absent) | Number of DAD NS probes (0 = disable DAD; default: kernel default, typically 1) |

**WiFi schema fields** — same inherited fields as ethernet but with `wifi` sub-object instead of `ethernet`:

**WiFi sub-object:**
| Field | Type | Writable | Description |
|---|---|---|---|
| `mode` | string | **read-only** | Interface mode (sta, ap, monitor, mesh) |
| `ssid` | string | **read-only** | Connected SSID |
| `frequency` | integer | **read-only** | Operating frequency in MHz |

Address items (within both `ipv4.addresses` and `ipv6.addresses`) accept two formats:
1. **String format**: a CIDR string (e.g., `"10.0.1.50/24"` for IPv4, `"2001:db8::1/64"` for IPv6)
2. **Map format**: an object with a required `address` key (CIDR string) and optional `valid_lft` and `preferred_lft` keys (integer, seconds). IPv6 address maps may also include a read-only `dad_state` key (string: `"tentative"`, `"preferred"`, `"deprecated"`, `"dadfailed"`):
   ```json
   { "address": "10.0.1.50/24", "valid_lft": 3600, "preferred_lft": 1800 }
   { "address": "2001:db8::1/64", "valid_lft": 86400, "preferred_lft": 14400, "dad_state": "preferred" }
   ```

Route object schema:
| Field | Type | Constraints | Required |
|---|---|---|---|
| `destination` | string | CIDR format | yes |
| `gateway` | string | IP address format | no |
| `metric` | integer | min: 0 | no |
| `protocol` | string | — | no |
| `mtu` | integer | min: 0 | no |
| `table` | integer | min: 0, max: 4294967295 | no |
| `tos` | integer | min: 0, max: 255 | no |

### Schema embedding

Schemas are embedded in the binary using `include_str!()` on JSON files stored in the source tree. The `SchemaRegistry::new()` constructor loads all fragments, resolves `x-netfyr-inherit` directives, and compiles the resulting schemas.

```rust
const ETHERNET_SCHEMA: &str = include_str!("schemas/ethernet.json");
const WIFI_SCHEMA: &str = include_str!("schemas/wifi.json");
const IPV4_SCHEMA: &str = include_str!("schemas/ipv4.json");
const IPV6_SCHEMA: &str = include_str!("schemas/ipv6.json");
const LINK_SCHEMA: &str = include_str!("schemas/link.json");
```

## Why
Schema validation catches configuration errors before any system changes are made. Without validation, a typo like `mtt: 1500` (instead of `mtu`) would silently be ignored or cause confusing backend errors. The writable/read-only distinction prevents users from trying to set hardware properties (like MAC address or carrier status) in their policies -- these fields only appear in query output. Embedding schemas in the binary ensures they are always available without external file dependencies, and the JSON Schema standard allows potential future tooling integration (editor autocompletion, documentation generation).

## User interaction
Users benefit from validation implicitly -- when they run `netfyr apply` or `netfyr apply --dry-run`, their YAML is validated against the schema before any system changes. Validation errors are reported with clear messages:
```
Error: validation failed for ethernet eth0:
  - field "mtt": unknown field (did you mean "mtu"?)
  - field "mtu": value 99999 exceeds maximum 65535
  - field "mac": read-only field cannot be set in a policy
```

## Implementation details
- Crate: `netfyr-state`
- Files:
  - `src/schema.rs` -- `SchemaRegistry`, `EntitySchema`, `FieldSchemaInfo`, `ValidationErrors`, `ValidationError`, `ValidationErrorKind`, `FieldType`, `FieldConstraints`
  - `src/schemas/ethernet.json` -- Ethernet entity schema (inherits ipv4, ipv6, and link; adds ethernet sub-object)
  - `src/schemas/wifi.json` -- WiFi entity schema (inherits ipv4, ipv6, and link; adds wifi sub-object)
  - `src/schemas/ipv4.json` -- IPv4 configuration sub-object (addresses, routes, dns_servers)
  - `src/schemas/ipv6.json` -- IPv6 configuration sub-object (addresses, routes, dns_servers, dns_search, nat64_prefix, link_local, dad_transmits)
  - `src/schemas/link.json` -- shared link-level properties (type, name, mac, carrier, enabled, mtu, driver)
  - `src/lib.rs` -- update to re-export schema types
- Dependencies (external crates):
  - `jsonschema` -- JSON Schema validation library
  - `serde_json` -- needed for JSON Schema handling (already a dependency from SPEC-002)

### JSON Schema file format

Each schema file is a standard JSON Schema (draft 2020-12) with custom extension properties:

- **`x-netfyr-writable`** (boolean, default `false`): whether a field can be set in policies (`true`) or is read-only (`false`). Read-only fields only appear in query output.
- **`x-netfyr-keep-when-absent`** (boolean, default `false`): when `true`, the current kernel value is preserved if the field is absent from the desired state. Used for fields like `mtu` and `enabled` that have a kernel default and should not be reset when a policy omits them.
- **`x-netfyr-comparison-keys`** (array of strings): for list-of-maps fields, two items are considered equal if they agree on these keys. Used by `addresses` (comparison key: `"address"`) so that two address entries with the same CIDR but different lifetimes are treated as the same address.
- **`x-netfyr-inherit`** (array of strings): declares which fragment schemas to merge into this entity schema. Each entry names a fragment file (e.g., `"ip"` → `ip.json`). Fragment properties are merged into the entity's `properties` map; collisions panic at startup.

The `additionalProperties: false` setting on entity schemas ensures unknown fields are rejected.

Example entity schema (ethernet.json):
```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "ethernet",
  "description": "Ethernet interface entity",
  "type": "object",
  "additionalProperties": false,
  "x-netfyr-inherit": ["ipv4", "ipv6", "link"],
  "properties": {
    "ethernet": {
      "type": "object",
      "additionalProperties": false,
      "description": "Ethernet-specific properties",
      "x-netfyr-writable": false,
      "properties": {
        "speed": {
          "type": "integer",
          "minimum": 0,
          "description": "Negotiated link speed in Mbps",
          "x-netfyr-writable": false
        }
      }
    }
  }
}
```

Example entity schema (wifi.json):
```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "wifi",
  "description": "WiFi interface entity",
  "type": "object",
  "additionalProperties": false,
  "x-netfyr-inherit": ["ipv4", "ipv6", "link"],
  "properties": {
    "wifi": {
      "type": "object",
      "additionalProperties": false,
      "description": "WiFi-specific properties",
      "x-netfyr-writable": false,
      "properties": {
        "mode": {
          "type": "string",
          "description": "Interface mode (sta, ap, monitor, mesh)",
          "x-netfyr-writable": false
        },
        "ssid": {
          "type": "string",
          "description": "Connected SSID",
          "x-netfyr-writable": false
        },
        "frequency": {
          "type": "integer",
          "description": "Operating frequency in MHz",
          "x-netfyr-writable": false
        }
      }
    }
  }
}
```

### Validation flow
1. Determine the entity type: if `entity_state.entity_type` is set, use it. Otherwise, infer it from the presence of technology sub-objects in the fields (if `ethernet` key exists, validate as ethernet; if `wifi` key exists, validate as wifi; if neither, validate against common fields only).
2. Look up schema for the determined entity type
3. If no schema exists, return error `UnknownEntityType`
4. Convert `State.fields` to a JSON value
5. Run JSON Schema validation via `jsonschema` crate
6. Collect all validation errors
7. If `validate_writable()`, additionally check each field against `x-netfyr-writable` metadata
8. Run netfyr-specific validation rules beyond what JSON Schema covers:
   - **Duplicate address check**: if `addresses` contains duplicate entries, report a `ConstraintViolation` for each duplicate. For string-format entries, the CIDR string is compared directly. For map-format entries, the `address` key is used for comparison (so two maps with the same `address` but different lifetimes are considered duplicates).

### Converting Value to JSON for validation
The `Value` enum must implement `Into<serde_json::Value>` for schema validation:
- `Value::String(s)` -> `json!(s)`
- `Value::U64(n)` -> `json!(n)`
- `Value::I64(n)` -> `json!(n)`
- `Value::Bool(b)` -> `json!(b)`
- `Value::IpAddr(ip)` -> `json!(ip.to_string())`
- `Value::IpNetwork(net)` -> `json!(net.to_string())`
- `Value::List(v)` -> JSON array
- `Value::Map(m)` -> JSON object

### Schema-to-code divergence protection

The schema is the single source of truth for field names and their writable/read-only classification. To prevent silent drift between the schema and the backend query/apply code, the `SchemaRegistry` tests include pinned-set assertions for each entity type:

**Ethernet pinned sets:**

1. **Field set assertion**: a test enumerates all field names in the ethernet schema and asserts they match a pinned list: `["carrier", "driver", "enabled", "ethernet", "ipv4", "ipv6", "mac", "mtu", "name", "type"]`. If a field is added or removed from the JSON schema without updating the backend, this test fails.

2. **Writable field assertion**: a test filters fields by `x-netfyr-writable: true` and asserts the set matches a pinned list: `["enabled", "ipv4", "ipv6", "mtu"]`.

3. **Read-only field assertion**: a test filters fields by `x-netfyr-writable: false` and asserts the set matches a pinned list: `["carrier", "driver", "ethernet", "mac", "name", "type"]`.

**WiFi pinned sets:**

1. **Field set assertion**: `["carrier", "driver", "enabled", "ipv4", "ipv6", "mac", "mtu", "name", "type", "wifi"]`.

2. **Writable field assertion**: `["enabled", "ipv4", "ipv6", "mtu"]`.

3. **Read-only field assertion**: `["carrier", "driver", "mac", "name", "type", "wifi"]`.

Each assertion message instructs the developer to update the test AND the corresponding backend code when the schema changes. This prevents a common class of bug where a schema change compiles cleanly but breaks at runtime because the query or apply layer doesn't know about the new field.

## Depends on
- SPEC-002
- SPEC-005

## Acceptance criteria
```gherkin
Feature: Schema registry initialization
  Scenario: Registry loads with both ethernet and wifi schemas
    Given a new SchemaRegistry is created
    When entity_types() is called
    Then it includes "ethernet" and "wifi"
    And get_schema("ethernet") returns Some
    And get_schema("wifi") returns Some

  Scenario: Unknown entity type returns None
    Given a new SchemaRegistry
    When get_schema("nonexistent") is called
    Then it returns None

Feature: Ethernet schema validation
  Scenario: Valid ethernet state passes validation
    Given a State with entity_type "ethernet" and fields:
      | field | value                                  |
      | mtu   | 1500                                   |
      | ipv4  | {"addresses": ["10.0.1.50/24"]}        |
      | ipv6  | {"addresses": ["2001:db8::50/64"]}     |
    When validate() is called
    Then it returns Ok

  Scenario: Valid ethernet state with ethernet sub-object passes validation
    Given a State with entity_type "ethernet" and fields:
      | field    | value          |
      | mtu      | 1500           |
      | ethernet | {"speed": 1000} |
    When validate() is called
    Then it returns Ok

  Scenario: MTU below minimum is rejected
    Given a State with entity_type "ethernet" and field mtu=10
    When validate() is called
    Then it returns ValidationErrors
    And the errors include an OutOfRange error for field "mtu"
    And the message mentions the minimum is 68

  Scenario: MTU above maximum is rejected
    Given a State with entity_type "ethernet" and field mtu=99999
    When validate() is called
    Then it returns ValidationErrors
    And the errors include an OutOfRange error for field "mtu"
    And the message mentions the maximum is 65535

  Scenario: Unknown field is rejected
    Given a State with entity_type "ethernet" and field "mtt"=1500
    When validate() is called
    Then it returns ValidationErrors
    And the errors include an UnknownField error for field "mtt"

  Scenario: Read-only field in writable validation
    Given a State with entity_type "ethernet" and fields mtu=1500 and mac="aa:bb:cc:dd:ee:ff"
    When validate_writable() is called
    Then it returns ValidationErrors
    And the errors include a ReadOnlyField error for field "mac"

  Scenario: Read-only field in regular validation passes
    Given a State with entity_type "ethernet" and fields mtu=1500 and mac="aa:bb:cc:dd:ee:ff"
    When validate() (not validate_writable) is called
    Then it returns Ok (read-only fields are valid in query results)

  Scenario: Technology sub-object in writable validation is rejected
    Given a State with entity_type "ethernet" and fields mtu=1500 and ethernet={"speed": 1000}
    When validate_writable() is called
    Then it returns ValidationErrors
    And the errors include a ReadOnlyField error for field "ethernet"

  Scenario: Technology sub-object in regular validation passes
    Given a State with entity_type "ethernet" and fields mtu=1500 and ethernet={"speed": 1000}
    When validate() (not validate_writable) is called
    Then it returns Ok (technology sub-objects are read-only but valid in query results)

  Scenario: Route object validation within ipv4 sub-object
    Given a State with entity_type "ethernet" and fields:
      | field | value |
      | ipv4  | {"routes": [{"destination": "0.0.0.0/0", "gateway": "10.0.1.1", "metric": 100}]} |
    When validate() is called
    Then it returns Ok

  Scenario: Route without required destination is rejected
    Given a State with entity_type "ethernet" and fields:
      | field | value |
      | ipv4  | {"routes": [{"gateway": "10.0.1.1"}]} |
    When validate() is called
    Then it returns ValidationErrors
    And the errors include a MissingRequired error for "ipv4.routes[0].destination"

  Scenario: Multiple validation errors are collected
    Given a State with entity_type "ethernet" and fields mtu=99999 and an unknown field "foo"="bar"
    When validate() is called
    Then it returns ValidationErrors with at least 2 errors
    And one error is for field "mtu" and another for field "foo"

  Scenario: Duplicate IPv4 addresses are rejected
    Given a State with entity_type "ethernet" and fields:
      | field | value                                                |
      | ipv4  | {"addresses": ["10.0.1.50/24", "10.0.1.50/24"]}     |
    When validate() is called
    Then it returns ValidationErrors
    And the errors include a ConstraintViolation error for field "ipv4.addresses"
    And the message mentions duplicate address "10.0.1.50/24"

  Scenario: IPv6 addresses are accepted in ipv6 sub-object
    Given a State with entity_type "ethernet" and fields:
      | field | value                              |
      | ipv6  | {"addresses": ["2001:db8::1/64"]}  |
    When validate() is called
    Then it returns Ok

  Scenario: Map-format addresses with lifetimes are accepted
    Given a State with entity_type "ethernet" and fields:
      | field | value                                                                            |
      | ipv4  | {"addresses": [{"address": "10.0.1.50/24", "valid_lft": 3600, "preferred_lft": 1800}]} |
    When validate() is called
    Then it returns Ok

  Scenario: IPv6 map-format addresses with DAD state are accepted
    Given a State with entity_type "ethernet" and fields:
      | field | value                                                                                                           |
      | ipv6  | {"addresses": [{"address": "2001:db8::1/64", "valid_lft": 86400, "preferred_lft": 14400, "dad_state": "preferred"}]} |
    When validate() is called
    Then it returns Ok

  Scenario: IPv6 link_local and dad_transmits fields are accepted
    Given a State with entity_type "ethernet" and fields:
      | field | value                                          |
      | ipv6  | {"link_local": "eui64", "dad_transmits": 1}    |
    When validate() is called
    Then it returns Ok

  Scenario: Invalid ipv6 link_local value is rejected
    Given a State with entity_type "ethernet" and fields:
      | field | value                          |
      | ipv6  | {"link_local": "random"}       |
    When validate() is called
    Then it returns ValidationErrors
    And the errors include a ConstraintViolation for field "ipv6.link_local"

  Scenario: Route with extended attributes is accepted
    Given a State with entity_type "ethernet" and fields:
      | field | value                                                                                                        |
      | ipv4  | {"routes": [{"destination": "10.0.0.0/8", "gateway": "10.0.1.1", "metric": 100, "mtu": 1400, "table": 100, "tos": 16}]} |
    When validate() is called
    Then it returns Ok

Feature: WiFi schema validation
  Scenario: Valid wifi state passes validation
    Given a State with entity_type "wifi" and fields:
      | field | value                                |
      | mtu   | 1500                                 |
      | ipv4  | {"addresses": ["10.0.1.50/24"]}      |
    When validate() is called
    Then it returns Ok

  Scenario: Valid wifi state with wifi sub-object passes validation
    Given a State with entity_type "wifi" and fields:
      | field | value                                          |
      | mtu   | 1500                                           |
      | wifi  | {"ssid": "home", "mode": "sta", "frequency": 5180} |
    When validate() is called
    Then it returns Ok

  Scenario: WiFi sub-object in writable validation is rejected
    Given a State with entity_type "wifi" and fields mtu=1500 and wifi={"ssid": "home"}
    When validate_writable() is called
    Then it returns ValidationErrors
    And the errors include a ReadOnlyField error for field "wifi"

  Scenario: WiFi sub-object in regular validation passes
    Given a State with entity_type "wifi" and fields mtu=1500 and wifi={"ssid": "home"}
    When validate() (not validate_writable) is called
    Then it returns Ok (technology sub-objects are read-only but valid in query results)

Feature: Field info queries
  Scenario: Query ethernet field metadata
    Given a new SchemaRegistry
    When field_info("ethernet", "mtu") is called
    Then it returns Some with field_type integer, writable true, required false
    And constraints include min=68 and max=65535

  Scenario: Query ethernet read-only field metadata
    Given a new SchemaRegistry
    When field_info("ethernet", "carrier") is called
    Then it returns Some with field_type boolean, writable false

  Scenario: Query ethernet technology sub-object metadata
    Given a new SchemaRegistry
    When field_info("ethernet", "ethernet") is called
    Then it returns Some with field_type object, writable false

  Scenario: Query wifi field metadata
    Given a new SchemaRegistry
    When field_info("wifi", "mtu") is called
    Then it returns Some with field_type integer, writable true, required false
    And constraints include min=68 and max=65535

  Scenario: Query wifi technology sub-object metadata
    Given a new SchemaRegistry
    When field_info("wifi", "wifi") is called
    Then it returns Some with field_type object, writable false

  Scenario: Query unknown field returns None
    Given a new SchemaRegistry
    When field_info("ethernet", "nonexistent") is called
    Then it returns None

Feature: Schema-to-code divergence protection
  Scenario: Ethernet schema fields match pinned set
    Given a new SchemaRegistry
    When all field names from the ethernet schema are collected and sorted
    Then they match ["carrier", "driver", "enabled", "ethernet", "ipv4", "ipv6", "mac", "mtu", "name", "type"]
    And adding or removing a field from the JSON schema without updating the test causes a failure

  Scenario: Ethernet writable fields match pinned set
    Given a new SchemaRegistry
    When ethernet fields with x-netfyr-writable=true are collected and sorted
    Then they match ["enabled", "ipv4", "ipv6", "mtu"]

  Scenario: Ethernet read-only fields match pinned set
    Given a new SchemaRegistry
    When ethernet fields with x-netfyr-writable=false are collected and sorted
    Then they match ["carrier", "driver", "ethernet", "mac", "name", "type"]

  Scenario: WiFi schema fields match pinned set
    Given a new SchemaRegistry
    When all field names from the wifi schema are collected and sorted
    Then they match ["carrier", "driver", "enabled", "ipv4", "ipv6", "mac", "mtu", "name", "type", "wifi"]
    And adding or removing a field from the JSON schema without updating the test causes a failure

  Scenario: WiFi writable fields match pinned set
    Given a new SchemaRegistry
    When wifi fields with x-netfyr-writable=true are collected and sorted
    Then they match ["enabled", "ipv4", "ipv6", "mtu"]

  Scenario: WiFi read-only fields match pinned set
    Given a new SchemaRegistry
    When wifi fields with x-netfyr-writable=false are collected and sorted
    Then they match ["carrier", "driver", "mac", "name", "type", "wifi"]

Feature: Unknown entity type handling
  Scenario: Validate state with unknown entity type
    Given a State with entity_type "nonexistent"
    When validate() is called
    Then it returns a ValidationErrors containing an error about unknown entity type
```
