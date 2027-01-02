# Agent instructions for Axoloty

This is the repository-wide contributor constitution and the sole `AGENTS.md`.
Keep policy here; add a nested guide only for a durable constraint that cannot
be stated clearly at this level.

## Related repositories

[`phynics/axoloty-embedded`](https://github.com/phynics/axoloty-embedded) owns
concrete firmware products: applications, board and SDK integration, embedded
transport backends, profiles, and device qualification. This repository owns
the portable protocol and runtime implementation and proves it stays
Embedded-Swift compatible. The completed
[epic #845](https://github.com/phynics/axoloty/issues/845) records the split.

[`phynics/axoloty-debug`](https://github.com/phynics/axoloty-debug) owns the
runtime/debug tooling and products: the `serve mqtt|mcp|dev` command surface
and its supervisors, the `axoloty-inspect` object inspector, the `axoloty-mcp`
MCP server, and `MCPPathPolicy`. It depends on the published `Axoloty` library
and reads no build or repository policy. This repository's `Tools` package must
not link it: `Tools` stays a library-free harness, and the container `serve-*`
targets invoke the `axoloty-debug` CLI instead. Each repository compiles its
own `AxolotyProcessLauncher` C target; there is no shared launcher package. The
development container mounts the sibling at `/axoloty-debug` and this checkout
at `/axoloty` for that purpose.

Ordinary Axoloty library, protocol, and tooling work needs no checkout of the
embedded repository. Only the container `serve mqtt|mcp|dev` targets need the
`axoloty-debug` checkout.

## Documentation authority

1. Executable code, manifests, and tests describe current behavior.
2. Accepted ADRs record hard-to-reverse decisions and rationale.
3. GitHub issues and projects hold plans and unresolved decisions.
4. `docs/ROADMAP.md` summarizes active strategy.
5. README, API, support, migration, and release documents state public contracts.
6. This file defines contributor policy.

Treat disagreement as a defect. `ARCHITECTURE.md` separates implemented state from accepted migration work. Do not use it as a planning scratchpad. Historical release notes are immutable. Supersede an accepted ADR instead of rewriting it. Delete obsolete planning prose after durable rationale is recorded.

Record a temporary architecture violation as a narrow, expiring entry in `docs/architecture-exceptions.yml`. An exception cannot redefine an invariant.

## Supported workflow

Use repository entry points:

1. `make test-one FILTER='SuiteOrTest'` — focused feedback while iterating.
2. `make verify` — run the ordinary pre-PR plan once for a code change. Commit first: the `embedded-core-consumer` node rejects a dirty checkout. The full local `make test-tier TIER=ci` selects the same plan; do not run both for the same revision.
3. `make test-tier TIER=<tier> [NODE=<node>]` — select a particular tier or node. The tiers are `ci`, `wire`, `wire-cbor`, `embedded`, `zenoh-offline`, `zenoh-live`, and `release`. [`docs/testing.md`](docs/testing.md#the-test-categories) lists what each one needs.
4. `make explain TIER=ci` — print the plan without running its nodes. The Make wrapper can still build the pinned image and bootstrap tooling. For read-only audits, inspect `Tests/Support/test-tiers.json` directly when the container is not already available.

`make verify` covers neither live CoatyJS interoperability nor Zenoh. For a protocol-facing change, also run `TIER=wire`. For a change to `AxolotyZenoh` or its C façade, also run `TIER=zenoh-offline`; `TIER=zenoh-live` starts a pinned `zenohd` router. `make verify` fails if a frozen Core product loses or changes a public symbol of the last release. After you add public API to such a product, run `make api-baseline API_BASELINE_MODE=update`; no tier checks that the inventory file is current.

For prose-only changes, check links and the affected claims. Run the relevant documentation check if the change affects a published example or generated docs; leave the full required plan to CI.

Use `make verify-ci` only to reproduce the required CI plan. Use `make checkpoint` for release validation. Ordinary verification never probes hardware.

The supported external-consumer boundary is `docs/embedded-consumer-contract.json`, reached through `axoloty-tool embedded consumer prepare`. A consumer selects a checkout with `AXOLOTY_SOURCE_DIR` and owns its own scratch space. Never expose Axoloty's root `.build`, a parent-directory layout, or anything under `Tests/` to a firmware consumer, and never copy portable source out of this repository.

Linux product builds and the Core Embedded Swift gate use the pinned container through root Make targets. Do not run native Swift product builds on Linux. A cold mounted-worktree build on a four-core Linux host can spend about 15 minutes compiling tooling before the requested node starts; compiler and heartbeat output are progress even when no test name changes, so let the repository timeout own the deadline and do not cancel an advancing build. Firmware cross-builds, flashing, and device qualification run in `phynics/axoloty-embedded`, not here.

## Parallel agent verification and resource budgets

- Give each agent one issue and one worktree. Do not have agents share a writable checkout or build scratch.
- Before changing canonical dependencies or scheduling, inspect the graph with `make explain TIER=ci`. Use the verification workflow above; do not repeat the full local plan for the same revision.
- The canonical scheduler runs only nodes explicitly marked parallel-safe after all dependencies pass. New nodes default to serial until their filesystem outputs, process-global state, fixtures, ports, external services, databases, hardware, and container use have been audited. A `parallel` isolation label describes a command's internal behavior; it does not grant graph-level concurrency.
- The scheduler limits fan-out from available CPUs and memory. `AXOLOTY_CHECK_CONCURRENCY=1` forces serial execution for debugging and regression comparisons; higher values are capped by the detected resource budget. Respect exclusive resource leases and node lanes.
- Never let concurrent compiler processes write to the same mutable SwiftPM scratch directory. Use an exclusive scratch resource or serialize the nodes. Shared package downloads and content-addressed caches may be shared only where SwiftPM supports it. Keep the pinned development container canonical for Linux product builds and Embedded Swift checks.
- Use serial mode to investigate nondeterministic failures. Do not treat missing new test-name output as a hung compiler while compiler progress or heartbeat evidence continues; let the repository timeout own the deadline.
- Ordinary verification must not probe, reserve, flash, or request privileged access to hardware.

The Makefile and shell launchers are thin bootstrap and compatibility layers. Put orchestration policy, validation, and lifecycle behavior in `AxolotyTooling`. Runtime/debug service supervision belongs in the `phynics/axoloty-debug` repository. `Package.resolved` is authoritative. Use the repository resolution target for an authorized dependency update.

## GitHub-centered work

- Fetch and compare `origin/main` before branching.
- Search issue titles and bodies before filing. Preserve historical T-IDs.
- Record authorized, durable project decisions and changes to scope or acceptance criteria in the owning issue. Read-only reviews do not require posting, branching, or filing an issue.
- Implement each authorized issue in its own worktree and branch. Keep each PR to one coherent change and begin code bug fixes with a local reproduction.
- Open PRs against `main`. Use `Closes #<issue-number>` only when the change fulfills the issue's acceptance criteria. Use `Refs #<issue-number>` for partial or related work. If no issue applies, omit the reference rather than filing one just for the PR.
- Ask before creating an issue that the user did not request.

Before each commit or push, verify the worktree and branch. Preserve unrelated changes and stage only intended paths. Use Conventional Commits with the configured identity and no bot co-author trailer.

## Architectural invariants

- Host and static runtime profiles share the production wire and protocol path.
- `coaty/3` remains sealed: no new fields or event families. Evidence-backed CoatyJS parity fixes within that profile are allowed. Document consumer-visible changes and follow the versioning policy.
- Portable state is finite. Saturation and stale-token rejection are structured and atomic.
- Preserve the 1.x default frame capacity and firmware storage contracts.
  Require the binding and deployment evidence in ADR 0017 before claiming
  hosted capacity or isolation. Common and hosted runtimes use distinct
  namespaces; exact external IO routes are not namespace-scoped.
- Borrowed values stay inside synchronous calls. Materialize owned values before an asynchronous or isolation boundary.
- Static runtime and transport adapters contain no protocol rule absent from `AxolotyProtocol`.
- The runtime does not expose a general raw-MQTT application API.
- Ordinary verification never probes, reserves, flashes, or requests hardware privileges.

See `ARCHITECTURE.md`, `CONTEXT.md`, `docs/adr/`, `docs/ROADMAP.md`, `docs/protocol/coaty-core-3.md`, and `docs/protocol/axoloty-1.md` for the enforced design and vocabulary.

## Module ownership

`docs/module-policy.yml` is the enforced list of roles, platform classes, and allowed imports. Add or change its entry in the same PR as a target or a cross-target dependency.

- `AxolotyWire` owns profile-neutral wire syntax, route envelopes, codecs, validation, low-level object-envelope decoding, wire values, parser workspaces, and wire errors. It owns no protocol state, runtime, transport, Foundation, ErrorKit, logging, MQTT, or NIO policy.
- `AxolotyObjectModel` owns bounded semantic objects, schemas, presence, number and JSON views, predicates, and caller-owned schema registration. Preserve unknown fields and numeric lexemes. Use literal-inline storage and atomic mutations. Registration is fixed-inline, explicit, runtime-local, and caller-sealed; identical repeats are idempotent, while conflicts and saturation fail atomically. Do not add reflection, global registration, growable collection storage, or escaping captured closures.
- `AxolotyObjectMacros` contains only SwiftSyntax macro implementation and diagnostics. Pin its SwiftSyntax toolchain version. Generated schemas must match manual `ObjectSchema` behavior and must not hide runtime registration or unbounded storage. Diagnose invalid schemas during expansion. Never check in generated Swift as a substitute for the source contract.
- `AxolotyCoatyModels` contains complete first-party portable schemas. Do not publish marker types for models without a bounded representation. Preserve Coaty wire names and defaults, validate semantics, and fail atomically on overflow.
- `AxolotyProtocol` owns the sealed profile inventory, routing keys, frame boundaries, typed protocol errors, bounded state, action sinks, filter adapter, and shared processor. It performs no allocation, asynchronous work, transport, lifecycle, actor, or logging work. Callers supply time and bounded sinks. Subscriptions use generation-protected slot tokens; handlers use noncapturing numeric-context entries. Reject saturation and stale tokens without partial mutation.
- `AxolotyStaticRuntime` owns fixed synchronous composition around one shared processor, one subscription registry, one caller-drained owning action sink, and one slot-indexed endpoint registry. It may keep one pending latest value, but no transport policy, actor, task, logging, controller, or second family switch. `StaticRuntime` uses one payload bound for frames and local IO values; the experimental `StaticFramedRuntime`, available only through `@_spi(AxolotyExperimental)`, sizes them independently over the same core ([ADR 0019](docs/adr/0019-small-payload-limit-api.md)). The `StaticRuntimeTiny`, `StaticRuntimeESP32C6`, and `StaticRuntimeHostTest` aliases use 1, 16, and 64 slots. They describe storage capacity, not scheduling.
- `Source/Runtime` owns host lifecycle, scheduling, transport ownership, bounded ingress, supervised handlers, and diagnostics. `RuntimeBuilder` is mutable only before `finish()`; `RuntimeDefinition` is immutable; `AxolotyRuntime` is single-use and actor-isolated. Check frame bounds and reserve any applicable byte budget before copying. Own the data before enqueueing it or crossing an asynchronous boundary. Fail rather than silently dropping a full protocol ingress queue, and keep handler values owned and sendable. Do not expose raw routes or wildcard subscriptions, add a second processor, or create an unbounded task per message.
- `AxolotyMQTT` is the only shipped target that imports MQTT or NIO. It implements the runtime transport port, carries `coaty/3` only, and owns no protocol rule.
- `AxolotyZenoh` is the experimental host adapter, enabled by the root `Zenoh` package trait ([ADR 0018](docs/adr/0018-opt-in-root-zenoh-product.md)). It carries `axoloty/1` only ([ADR 0009](docs/adr/0009-zenoh-carries-only-axoloty-1.md)). `AxolotyZenohCore` is its portable, Embedded-Swift-compatible core. Keep native `zenoh-c` calls and the process-global session registry behind the `CAxolotyZenoh` façade. A default root build must succeed without the `zenoh-c` SDK.
- `AxolotyIoRouting` owns optional automatic IO association over the runtime's `package`-scoped extension surface. It must not import a transport, NIO, or `AxolotySensorThings`.
- `AxolotySensorThingsModel` owns portable SensorThings schemas and needs no runtime. `AxolotySensorThings` owns typed source and direct-observation workflows. Use one bounded runtime-owned coordinator and the existing Coaty operation families. Do not create a transport, processor, detached task hierarchy, raw MQTT route, or retired controller API.
- `Embedded` platform and transport integration, identity persistence, clocks, Wi-Fi, hardware IO, storage, and firmware composition now live in `phynics/axoloty-embedded` under [epic #845](https://github.com/phynics/axoloty/issues/845). Firmware deploys the static runtime and must not reimplement protocol semantics. This repository keeps only the hardware-free Core Embedded Swift gate. Never commit Wi-Fi or broker credentials. Keep device paths, credentials, reachability, and live timing in operator configuration.
- `Tools` contains the first-party build and test orchestration (`axoloty-tool`, `AxolotyTooling`) and the resource-lease probe. It is a library-free harness: it owns no long-running broker service, MCP, transport, or product supervision, and it must never link the Axoloty library or a package that does. Runtime/debug products and their supervision — the `axoloty-debug` serve CLI, the `axoloty-inspect` inspector, and the `axoloty-mcp` server — live in the sibling `phynics/axoloty-debug` package, reached only through its CLI. They use supported runtime interfaces with no privileged protocol backdoor. If such a product needs arbitrary MQTT packets, give it its own transport client. Keep machine-readable stdout free of dynamic diagnostics.
- `Tests` and `Tests/Support/test-tiers.json` own verification policy and evidence. Use Swift Testing, explicit concurrency or deadlines for broker tests, and root Make targets. Keep offline fixtures distinct from fresh live-wire evidence. Replay identical overlapping traces through host and static profiles and compare state, actions, and structured rejections.
- `AxolotyTestBroker` (in-process MQTT broker) is a host-only test-support product. `AxolotyTransportContractTestSupport` (shared adapter assertions) `AxolotyProtocolTraceTestSupport` (trace corpus and replay) and `AxolotyStackTestSupport` (large stacks for macOS test fixtures) are internal test-support targets. No shipped target or firmware consumer manifest may depend on them.

Portable packages compile the same production sources for host and Embedded Swift. Conditional compilation may adapt unavailable mechanics but must not change semantics. Keep portable packages free of Foundation, MQTT and NIO, ErrorKit, logging, actors, controllers, lifecycle frameworks, transports, process-global state, and runtime tasks unless the ownership list above explicitly allows them.

## Source conventions

- Add `// Copyright (c) <year> <contributor>. Licensed under the MIT License.` to new comment-capable source files, using the first publication year.
- Follow the repository SwiftLint configuration.
- Add DocC to public types, properties, methods, initializers, and protocols. Document parameters, returns, and errors when present.
- Write Swift tests with Swift Testing, never XCTest.

Host package APIs wrap foreign errors as `AxolotyError` at the public boundary. Portable protocol layers use focused typed errors and do not depend on ErrorKit. Log the full error chain only where a failure is handled, dropped, converted, or terminates an operation.

Prefer typed throws (`throws(SomeError)`) for new declarations and internal code when the error set is known. Use untyped `throws` where a caller-supplied closure can throw any error or a protocol requires it. Preserve existing frozen public signatures unless the API change is explicitly reviewed under `docs/versioning.md`; touching a function is not a reason to narrow its signature. Firmware in `phynics/axoloty-embedded` enforces typed throws mechanically.

Applications choose `swift-log` bootstrap and filtering. Use `Logging.Logger` only in targets that declare `swift-log`. Keep message text stable and dynamic values in metadata. Reuse or mint a local correlation or attempt identifier for multi-hop work without changing the wire contract. Use `RuntimeDiagnostics` for bounded host counters and streams.

## Wire compatibility

For `coaty/3`, the pinned CoatyJS reference agent under `Tests/Support/WireCompatibility/ReferenceAgents/` is the wire-shape authority. For `axoloty/1`, the authority is `docs/protocol/axoloty-1.md` and the golden corpus under `Tests/AxolotyTests/WireCompatibility/Golden`; keep host/static trace parity (`TIER=wire-cbor`).

- Evaluate captured discrepancies against the pinned CoatyJS reference, the sealed profile and the documented Axoloty contract. Fix verified parity defects with regression evidence. Assess changes to delivery counts, side effects, or request lifetimes under `docs/versioning.md` and document migration when needed.
- Tolerate a legitimate peer shape when divergence is unavoidable. Decode optional fields defensively and accept bare payloads emitted by external producers.
- Add a regression test and update `docs/wire-compatibility.md` for every wire-format or field-presence change. Record only deliberate, unavoidable divergence with capture evidence and a linked decision.
