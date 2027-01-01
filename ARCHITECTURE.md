# Axoloty architecture

This document records the implemented architecture and its invariants. The
0.6 alignment ([epic #627](https://github.com/phynics/axoloty/issues/627)),
the 0.7 [runtime-registration](https://github.com/phynics/axoloty/issues/753)
and [transport-boundary](https://github.com/phynics/axoloty/issues/781)
epics, and the 0.8 firmware split
([epic #845](https://github.com/phynics/axoloty/issues/845)) are complete and
released. Their history is in [`docs/ROADMAP.md`](./docs/ROADMAP.md),
[`docs/releases/`](./docs/releases/), and git.

## Released baseline (1.11.0)

The released implementation consists of the root `Axoloty` host library, the
Foundation-free `AxolotyWire`, `AxolotyObjectModel`, `AxolotyProtocol`, and
`AxolotyStaticRuntime` products, the separate `AxolotyMQTT` transport adapter,
`AxolotyCoatyModels` convenience product, and optional `AxolotyIoRouting`,
`AxolotySensorThingsModel`, and `AxolotySensorThings` products. The root package
exposes the experimental `AxolotyZenoh` host adapter through the opt-in
`Zenoh` trait. The nested package provides the portable
`AxolotyZenohCore` for embedded builds.
See [ADR 0018](./docs/adr/0018-opt-in-root-zenoh-product.md).
The root package declares no
executable products: the `Tools` package owns the `axoloty-tool`/`ax`
orchestration harness, and the sibling `phynics/axoloty-debug` package owns the
`axoloty-inspect` inspector and `axoloty-mcp` server, so neither `swift-sdk`
nor a development-tool dependency graph reaches a runtime consumer. The inherited class-object,
controller, manager, and SensorThings runtime hierarchy has been removed
from active production targets.

The host runtime target, `Axoloty`, contains the ``AxolotyRuntime``
lifecycle and the ``AxolotyRuntimeTransport`` port; it imports no MQTT or
SwiftNIO code. `AxolotyMQTT` is the sole MQTT/SwiftNIO adapter: it depends on
`Axoloty`, implements `AxolotyRuntimeTransport`, and is the only Core 1.0
product a consumer must add to obtain a supported transport. `perform(_:)` takes
a `RuntimeTransportEffect` carrying a finished `RuntimeOutboundMessage` — route
synthesis (`CoatyRoute`) happens in the runtime, so an adapter needs no
Coaty-profile knowledge to address a publication. `ExternalIoRoute` is the
one typed external-IO route type; there is no MQTT-specific route type.
`AxolotyWire` supplies profile-neutral wire syntax, borrowed values, and
caller-owned parser workspaces; `AxolotyObjectModel` supplies bounded
semantic objects, schemas, predicates, and runtime-local registration;
`AxolotyProtocol` supplies the sealed Coaty/3 inventory, routing-key/frame
types, structured protocol errors, fixed-inline state, caller-owned action
sinks, route classification, the shared inbound/outbound processor, and
Coaty filter adaptation. Inspector and MCP consume the runtime through owned
event/request values and do not expose transport topics. Embedded firmware
composes ``AxolotyStaticRuntime`` and owns only transport, platform, and
main-loop concerns.

Runtime composition is split into a mutable ``RuntimeBuilder`` and immutable
``RuntimeDefinition``. The builder owns one value-semantic,
capacity-validating registration draft. ``finish()`` consumes the builder and
transfers that draft to the definition; the definition exposes no registration
or sealing API. First-party runtime modules are registered under stable
internal keys behind `package` access rather than a public SPI, and failed
multi-registration drafts discard handlers, streams, endpoints, module
entries, and correlation reservations together. Typed IO state is
concentrated behind the executor that owns it rather than spread across the
runtime surface, and SensorThings supports Thing-driven observation through
a bounded registry that performs exact Thing discovery and a
parent-filtered Sensor query.

[`docs/module-policy.yml`](./docs/module-policy.yml) declares a role, platform
class, and permitted/forbidden imports for each target it covers.
`axoloty-tool repository validate` checks each declared target's Swift sources
against it, so a new cross-target dependency in a covered target is a policy
change rather than a silent one.

This section describes the shipped package graph. Note unreleased differences
explicitly when a change alters that graph or removes a legacy path.

`AxolotyTooling` owns the release-evidence boundary: typed, exact-subject
envelopes rehash their declared artifacts, and a release is certified only by
an exact-SHA checkpoint that validates every required domain.

### Shared processor

[`Packages/AxolotyProtocol`](./Packages/AxolotyProtocol) owns the fixed-inline
processor, bounded action sink, handler entry, subscription registry, and
binding-supplied route classifier. `AxolotyWire` contains only syntax, codecs,
validation, values, errors, and parser workspaces; no router or endpoint state
lives there. Host and Embedded Swift builds compile the same Foundation-free
sources, and release validation compares compiler-input receipts from both.

`ProtocolProcessor` is the only processor and has two entry points, one for
each direction. It holds the association and object tables itself. The table
of outstanding requests is in the internal type `ProtocolRequestLedger`, which
the processor stores inline. On 2026-12-23 the maintainer relaxed
[#721](https://github.com/phynics/axoloty/issues/721), which kept all
transition state in the processor, for this table only. The rules for
matching, deadlines, cancellation, and slot reuse depend on each other, and
they were spread over the processor
([#1220](https://github.com/phynics/axoloty/issues/1220)). The processor still
decides the order: it checks a request first and changes the table only after
the sink has accepted every action.

The fixture-backed trace contract and the host/static replay adapters in
`Packages/AxolotyProtocolTraceTestSupport` are test-only. They translate fixtures into
real borrowed frames and typed local operations and drive the production
`ProtocolProcessor`, so they never form a second processor.

### Object model

`AxolotyObjectModel` owns bounded raw JSON, inline descriptors, semantic
envelopes, checked number views, presence, typed and manual schemas,
transactional edits, fixed runtime-local registration, and the bounded
Coaty-compatible predicate AST. Macro-generated schemas (`AxolotyObjectMacros`)
and manual conformances implement the same `ObjectSchema` contract; the macro
is not an Embedded runtime dependency. Unknown object types stay dynamic,
registration has no process-global side effects, and unknown fields and
number lexemes stay in the same bounded arena. `AxolotyProtocol` adapts Coaty
`objectFilter` values into the shared predicate implementation.
[`Spikes/BoundedObjectModelEvidence`](./Spikes/BoundedObjectModelEvidence)
maintains host and sanitizer evidence for the fixed-storage claims.

### Host and static runtimes

The `Axoloty` target has an explicit source list: runtime definition, host
runtime, the ``AxolotyRuntimeTransport`` port, and the error boundary. It
contains no MQTT or transport-client source. Its module-internal actor executor
owns bounded ingress, dispatch, lifecycle, reconnect, cancellation, and
diagnostics, and all thirteen protocol families enter the shared
``ProtocolProcessor``. ``AxolotyStaticRuntime`` is the fixed synchronous
profile for Embedded Swift. Inspector and MCP use the same runtime contracts.

The host runtime also offers scoped requests and typed contracts. A scope owns
its correlation, deadline, bounded buffer, and cleanup. A contract encodes and
decodes typed values for the wire profile of the transport. Both use the same
executor and processor. See
[Scoped requests and observations](docs/API.md#scoped-requests-and-observations)
and [Typed contracts](docs/API.md#typed-contracts).

The module policy in `docs/module-policy.yml`, enforced by the required
`repository-authority` check, keeps transport and networking imports out of the
portable and host runtime targets. `AxolotySensorThingsModel` supplies bounded
Foundation-free schemas, and `AxolotySensorThings` supplies one atomic
runtime-owned source and direct-observation module. Sources validate
Sensor-to-Thing parentage and deduplicate bounded Thing advertisements; direct
observation subscribes only to its configured Channel.

### Decision: transport-session mechanics stay in `ProtocolExecutor`

Issue [#664](https://github.com/phynics/axoloty/issues/664) investigated whether
the repeated transport mechanics in `ProtocolExecutor.start()` and
`reconnect()` should move into an internal transport-session module.

Decision: DENY

`ProtocolExecutor` remains the sole mutable lifecycle owner. Its state includes
the lifecycle transition and single-use guard, transport epoch, protocol
processor, ingress and outbound pumps, bounded offline work, handler
supervision, terminal-failure teardown, and diagnostics. Start, reconnect,
stop, close, and transport-failure paths make distinct lifecycle decisions
around those values; extracting the repeated calls would either create a
shallow helper or split ownership across actor boundaries.

The `AxolotyRuntimeTransport` protocol remains the useful failure-test seam.
Runtime tests inject failures at transport start, subscription installation,
and identity advertisement and verify terminal cleanup ordering. Epoch
supersession, cancellation, reconnect replay, and outbound shutdown draining
therefore remain explicit responsibilities of the actor rather than a hidden
session object.

## Runtime state and current frame bound

[ADR 0004](./docs/adr/0004-literal-inline-bounded-runtime-state.md) selects the
measured tiny/static/host capacity presets of 1/16/64 for runtime state. Those
measurements do not select object byte or field capacities: the object model
owns its own evidence, and the 2,048-byte/24-field convenience aliases are
fixed object storage bounds. Static runtime
specializations spell both dimensions (`StaticRuntime<capacity,
payloadCapacity>`); the payload dimension may be reduced below 2,048 bytes but
cannot exceed the 2,048-byte static storage bound. The portable codec and
processor accept a configured frame bound independently of the runtime.
JSON and CBOR validate borrowed input in place. JSON uses a bounded
container stack and the pinned `_JSONCore` tokenizer for numbers and
literals. The wire layer validates strings directly at any byte alignment.

[ADR 0017](./docs/adr/0017-configurable-payload-limits.md)
adds opt-in hosted admission without changing the common default. The runtime
checks the transport declaration before startup and accounts for retained
payloads in independent ingress and outbound pools. The
[ownership table](docs/performance-budgets.md#hosted-runtime-retention-1090)
describes their lifetime. A transport declares its limit in
`AxolotyRuntimeTransport.maximumPayloadBytes`. The experimental
`StaticFramedRuntime` sizes frames and local IO values independently, without
changing `StaticRuntime`. It is available only through
`@_spi(AxolotyExperimental)`
([ADR 0019](./docs/adr/0019-small-payload-limit-api.md)). See the [frame capacity table](docs/API.md#frame-capacity-by-version)
for exact limits.

Common and hosted runtimes coexist under Topology A. Each runtime selects one
immutable namespace and has its own transport lifecycle, discovery, presence,
and pending operations. Profile routes are namespace-scoped. Exact external IO
routes are not, so deployments that need isolation must assign distinct
external route names. The
[isolation qualification](docs/performance-budgets.md#common-and-hosted-namespace-isolation-qualification-1124)
holds the MQTT and Zenoh evidence. It does not certify new firmware layouts.

## Embedded consumer boundary

Firmware outside this repository consumes the portable packages through one
versioned contract, `docs/embedded-consumer-contract.json`, and the
`axoloty-tool embedded consumer prepare` command. The contract names the five
portable packages, their wire profiles and the optional `_JSONCore`
dependency, their required compiler flags, the macro plugin inputs, and the
pinned `swift-json` identity. A consumer selects a checkout with
`AXOLOTY_SOURCE_DIR` and owns its scratch space; Axoloty's root `.build`, a
parent-directory layout, and the `Tests/` tree are outside the boundary. A
required, hardware-free gate compiles the portable packages for riscv32
Embedded Swift, expands the production macro, and links an external consumer
fixture. Portable targets also enable Swift 6.4's `EmbeddedRestrictions`
warning group for early host-build feedback; the consumer gate remains the
authoritative portability check because it catches unavailable standard-library
APIs and cannot be replaced by host warnings.

Completed migration: concrete firmware composition, the ESP32-C6 toolchain, and
device qualification live in `phynics/axoloty-embedded` under epic #845.
Portable packages stay here and are never copied. This repository keeps only
the hardware-free Core Embedded Swift gate.

## Product and repository ownership

Axoloty is a bounded, Embedded-Swift-capable distributed object runtime with
Coaty wire semantics. `coaty/3` JSON is its compatibility profile, and
`axoloty/1` CBOR is its native profile. [ADR 0012](./docs/adr/0012-approved-product-and-ownership-contracts.md)
records the approved product and ownership contracts.

The Core 1.0 stability contract covers six products: `Axoloty` for the host
runtime, `AxolotyWire` for wire syntax and codecs, `AxolotyProtocol` for
protocol processing and bounded state, `AxolotyObjectModel` for bounded
semantic objects, `AxolotyStaticRuntime` for fixed synchronous composition,
and `AxolotyMQTT` for the host MQTT adapter. These products have separate
roles and share the same production protocol path where their runtime profiles
overlap. The versioning and deprecation policy in
[`docs/versioning.md`](./docs/versioning.md) applies to exactly these six
products.

The three repositories have distinct ownership. `phynics/axoloty` owns the
portable Core and host runtime, including MQTT and experimental host Zenoh.
`phynics/axoloty-embedded` owns firmware, platform and C-ABI integration, and
device qualification. `phynics/axoloty-debug` owns operator tooling, the
`serve` CLI, the object inspector, MCP, and process supervision.

Other products and tools remain experimental and outside the Core 1.0 API
stability promise. These include Zenoh, Coaty convenience models, IO routing,
SensorThings, macro-generated schema support (`AxolotyObjectMacros`), the
`Tools` harness, and the products in the sibling `axoloty-debug` package. The
`AxolotyMQTT` adapter is the stable default transport for Coaty compatibility;
a consumer that does not construct a transport links no MQTT or SwiftNIO code.

The application owns durable object data, persistence, conflict resolution,
and business authorization. `AxolotyObjectModel` represents bounded semantic
objects, and `AxolotyProtocol` interprets operations and owns bounded protocol
state. Neither provides a persistent or replicated object store or a globally
authoritative object view.

Transport adapters own carrier mechanics. They do not define protocol meaning
or automatically bridge wire profiles or transports. `coaty/3` and
`axoloty/1` are separate wire domains; Zenoh carries `axoloty/1` only, while
MQTT carries `coaty/3` in Core v1. Device peer-mode qualification is deferred
beyond embedded v1. The Core contract also excludes consensus or Raft,
automatic replay of accepted request commands, controller restoration, and BLE
Mesh or other BLE transports.

## Runtime profiles

The host and static runtime profiles execute one portable protocol path. They
may choose different capabilities, capacities, transports, ownership and
delivery representations, scheduling adapters, and diagnostics, but they may
not differ in protocol semantics for overlapping inputs. The test adapters
provide replay evidence for this shared path; the host actor runtime owns
transport scheduling and application delivery.

Inbound processing is:

```text
transport frame
  -> binding interpretation and topic validation
  -> routing-key derivation
  -> event decoding and semantic validation
  -> protocol-state transition
  -> normalized protocol actions
  -> runtime/application adapter
```

Outbound processing follows the same boundary in reverse, beginning with a typed local protocol operation and ending with a portable route/payload frame for a transport binding.

## Target dependency direction

The diagram below is the human-readable form. The enforced form is
[`docs/module-policy.yml`](./docs/module-policy.yml): a policy entry per covered
target giving its role, platform class, allowed imports, and forbidden
imports. `axoloty-tool repository validate` checks each declared target's Swift
sources against it, so a new dependency is a policy change rather than a silent
one. Where the two disagree, the policy is authoritative and this section is
the defect.

```text
AxolotyWire
    ^
AxolotyObjectModel
    ^
AxolotyProtocol
    ^
AxolotyStaticRuntime

Axoloty host runtime ----> AxolotyProtocol
AxolotyMQTT (adapter) ----> Axoloty, AxolotyProtocol, AxolotyWire
AxolotyZenoh (adapter) ---> Axoloty, AxolotyProtocol, AxolotyWire, AxolotyZenohCore
Embedded firmware -------> AxolotyStaticRuntime
Optional products -------> supported Axoloty runtime and object APIs
axoloty-debug (axoloty-inspect/axoloty-mcp) -> supported Axoloty runtime APIs
Tools (axoloty-tool/ax) --> no Axoloty library target
```

`AxolotyWire` owns wire syntax, codecs, validation, low-level object-envelope
decoding, borrowed and owned wire values, caller-owned parser workspaces, and
wire errors. It owns no semantic object schema, subscriber, endpoint,
association, correlation, handler, or processor state.

`AxolotyObjectModel` is the semantic layer above `AxolotyWire`.
It owns bounded typed/dynamic objects, presence, semantic envelopes, JSON
value/number views, predicates, and explicit sealed schema registries. It does
not own a transport, protocol processor, runtime
lifecycle, or global mutable registry. `AxolotyObjectMacros` is a build-time
schema-generation package and is not part of the portable runtime graph.

`AxolotyCoatyModels` is a separate first-party convenience product containing
the portable Coaty schema. It depends on `AxolotyObjectModel` and is compiled
from the same sources for host and Embedded Swift. IO contracts live in
`AxolotyProtocol` and SensorThings schemas in `AxolotySensorThingsModel`, not
in this convenience package.

`AxolotyProtocol` owns the closed built-in profile inventory, capabilities,
routing keys, portable frames, structured protocol errors, fixed-inline
request/association/subscriber state and subscription registry, protocol
capacities, route classifiers, handler entries, action sinks, and the shared
inbound/outbound processor. It
does not own a transport. It imports no MQTT/NIO, host object hierarchy,
logging, actor, or controller framework.

`AxolotyStaticRuntime` owns fixed composition, static delivery, bounded presets, and portable endpoint integration. It contains no protocol rule absent from `AxolotyProtocol`.

`AxolotyMQTT` owns the MQTT/SwiftNIO transport adapter: it implements `AxolotyRuntimeTransport` against `mqtt-nio` and is the only runtime target that imports MQTT or SwiftNIO code. The test-only `AxolotyTestBroker` imports NIO for its in-process broker and stays outside every shipped product's dependency closure. `AxolotyMQTT` depends on `Axoloty`, `AxolotyProtocol`, and `AxolotyWire`; nothing in those three imports it back, so a consumer that composes a runtime definition without constructing a transport never links MQTT/SwiftNIO. SwiftPM can still resolve and download those packages.

## Architectural invariants

- `INV-001` **shared production processor (non-waivable):** host and static profiles compile the same production wire and protocol sources; no release may contain two production protocol processors.
- `INV-002` **sealed Coaty profile:** `coaty/3` is sealed as Coaty Core Profile 3; new first-party protocol primitives use separately versioned Axoloty profiles.
- `INV-003` **finite state:** portable protocol state is finite and saturation fails atomically with structured context.
- `INV-004` **borrowed-value scope:** borrowed values do not cross asynchronous or isolation boundaries.
- `INV-005` **typed external routes:** external non-Coaty routes exist only as typed Coaty IO external routes.
- `INV-006` **no general raw MQTT runtime API:** general raw MQTT application APIs are outside the target runtime.

Temporary violations require a narrow, expiring entry in [`docs/architecture-exceptions.yml`](./docs/architecture-exceptions.yml). The shared-production-processor invariant cannot be waived.

The ledger is JSON-compatible YAML with `schemaVersion: 1` and an `exceptions`
array. Each entry contains `id`, `invariant`, exact repository-relative `paths`,
`reason`, `ownerIssue`, `owner`, non-empty `compensatingTests`,
`introducedDate`, structured `expiry` (`kind` of `date` or `release` plus a
`value`), and `removalCondition`. The `repository validate` command rejects
unknown or duplicate invariants, broad paths, missing ownership/evidence,
expired entries, and attempts to waive `INV-001`.

## Documentation authority

When sources disagree, resolve the defect using this order:

1. executable code, manifests, and tests describe actual current behavior;
2. accepted ADRs record hard-to-reverse decisions and rationale;
3. GitHub issues and projects hold active plans and unresolved decisions;
4. [`docs/ROADMAP.md`](./docs/ROADMAP.md) summarizes active strategy;
5. README, API, support, migration, and release documents state public contracts;
6. AGENTS files define contributor policy.

Git history is the archive. Historical release notes remain immutable, accepted ADRs are superseded rather than rewritten, and obsolete plan prose is deleted once its durable rationale is captured.
