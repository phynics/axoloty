# Build and test tooling

`axoloty-tool` is Axoloty's typed command-line control plane. Its plans, process results,
and JSON manifests are defined in Swift and tested with
Swift Testing. The root Make targets forward to `axoloty-tool`; the Makefile
also retains focused recipes for specialized evidence workflows that do not
belong to the canonical verification plan.

## Repository authority

Run `axoloty-tool repository validate` (or `--format json`) to validate the
current `VERSION`, known release consumers, current-document links, AGENTS
jurisdiction, architecture invariant identifiers, the machine-readable
architecture-exception ledger, and target imports against
`docs/module-policy.yml`. The command is a required node of the
canonical verification graph and exits nonzero on any drift.

## Platform entry points

Linux product work is containerized:

```sh
make verify
make axoloty-tool AXOLOTY_TOOL_ARGS='wire verify'
```

The container image carries a stable `axoloty-tool` launcher at
`/opt/axoloty/bin/axoloty-tool`. Make targets invoke it inside the container
via `.devcontainer/run.sh`; the launcher uses `swift run --package-path Tools`
with the mounted SwiftPM cache and a dedicated `BUILD_DIR/tooling` scratch
directory. Product and test edits therefore do not invalidate the orchestration
tool build. No project binary is extracted to or baked into the image.

macOS uses its pinned native Swift toolchain:

```sh
swift run --package-path Tools axoloty-tool check
```

The `Tools` package publishes `ax` and `axoloty-tool`. The runtime/debug
products — `axoloty-debug`, `axoloty-inspect`, and `axoloty-mcp` — are
published by the sibling [`phynics/axoloty-debug`](https://github.com/phynics/axoloty-debug)
package. Linux images provide mounted-worktree launchers for the tooling and
service products under `/opt/axoloty/bin`.
Use `make serve-mqtt`, `make serve-mcp`, or `make serve-dev` for thin container
entry points. Orchestration policy remains in `AxolotyTooling`; service
supervision lives in `axoloty-debug`. The Linux `axoloty-debug` launcher builds
the `axoloty-mcp` product before starting `serve mcp` or `serve dev`, unless
`AXOLOTY_MCP_EXECUTABLE` supplies an executable path.

The macOS plan runs host build, lint, tooling tests, and offline wire fixtures.
The Linux plan adds the hardware-free Core Embedded Swift gate and the Core API
comparison. Neither plan needs an external MQTT broker or accesses hardware. The
Linux plan tests the MQTT adapter against an in-process broker.

## Command tiers

| Command | MQTT | Hardware | Purpose |
|---|:---:|:---:|---|
| `axoloty-tool check` | no | no | Deterministic platform plan |
| `axoloty-tool wire verify` | no | no | Direct fixture and snapshot verification |
| `axoloty-tool wire capture` | local | no | Live reference-agent capture (host-side orchestration) |
| `axoloty-tool embedded consumer prepare` | no | no | Prepare a supported external consumer from `AXOLOTY_SOURCE_DIR` |

The `ci` category includes the required tests for the bounded host SensorThings
source and direct-observation workflows.

Live CoatyJS capture retains focused Make
targets while their existing evidence contracts remain in place. Wire parsing
correctness belongs to the offline tier; fresh broker evidence belongs to the
live-wire capture workflow.

## Structured output

`axoloty-tool` writes its result JSON to standard output and child/bootstrap diagnostics
to standard error. Check output uses schema version 1 and records the platform,
stable node names, statuses, exit codes, and captured streams. Failed
prerequisites cause dependent nodes to be reported as skipped while independent
nodes continue, so a single invocation describes the complete planned pass.

## Container image and caches

The development image contains Swift, SwiftLint, Mosquitto, heaptrack, and the
repository's Node-based validation tools. Firmware and the ESP32-C6 toolchain
live in `phynics/axoloty-embedded`; the hardware-free Core Embedded Swift gate
uses only the Swift toolchain already in the image.

`SWIFT_VERSION` in `.devcontainer/Dockerfile` is an exact release, because the
tag `swift:6.4-jammy` moves to each new patch release. To use a newer Swift,
change that value and run `make verify`. CI then publishes an image for the new
build inputs.

SwiftPM downloads use `SPM_CACHE_DIR`. Mutable build artifacts default to a
per-worktree `BUILD_DIR` and are guarded by a process-aware `flock` unless isolated CI sets
`BUILD_LOCK=0`. CI always uses workspace-local mutable directories. Generated
evidence that must survive a run belongs under `.testing/`, never only in
volatile `/tmp`.

Each top-level Make invocation derives an `AXOLOTY_RUN_ID`; live wire evidence
defaults to `AXOLOTY_RUNS_DIR/<run>/wire`. Collision-prone external resources
such as `fixed-port-1883` and `wire-containers` use process-aware leases rooted
at the container-visible `AXOLOTY_RESOURCE_LEASE_ROOT` (by default,
`.swiftpm-cache/.axoloty-resource-leases`). This directory contains only named
resource locks and does not serialize SwiftPM operations.

Required CI checks restore separate SwiftPM download and compiler-metadata
caches. The dependency cache key includes the lockfile, development image
definition, and reviewed image lock, with no cross-content fallback. On a
`main` run, a post-plan resolution check allows that immutable dependency cache
to be saved even when a later required check fails; a failed resolution check
leaves it unsaved. Compiler metadata and incremental build state remain
success-only, and pull requests never write trusted caches. Development image
publishing uses a GHCR-backed
BuildKit cache; ordinary source checks pull the reviewed image by digest instead
of rebuilding it.

## Wire capture tool

The Node tool under `Tests/Support/WireCompatibility/tool` reads and writes
both JSON and CBOR capture payloads. It uses CBOR diagnostic notation
(RFC 8949 §8) for human-readable payloads and the deterministic encoding of
RFC 8949 §4.2.1 for CBOR output.

```sh
npm --prefix Tests/Support/WireCompatibility/tool test
npm --prefix Tests/Support/WireCompatibility/tool run build
```

The built `dist/index.js` exposes `decode` and `encode`:

```sh
node Tests/Support/WireCompatibility/tool/dist/index.js decode capture.jsonl --record 1
node Tests/Support/WireCompatibility/tool/dist/index.js encode --diagnostic '{1: 2, 3: 4}'
node Tests/Support/WireCompatibility/tool/dist/index.js encode --json '{"a": 1}' --base64
```

`decode` classifies each payload as JSON or CBOR and prints its diagnostic
notation (default) or a JSON projection (`--format json`). `encode` accepts
exactly one of `--json`, `--json-file`, or `--diagnostic` and prints
hexadecimal bytes by default or base64 with `--base64`. The command writes
only the payload to standard output.

## Fixture bundling vs fresh wire evidence

Release validation produces two distinct, deliberately separated evidence
types.

### Live wire gate

The CI `Live CoatyJS compatibility gate` ('wire capture', issue #457) enforces
live evidence for protocol-affecting changes. The gate always runs and is a required check on `main`:
when a change set touches protocol-affecting paths it
runs the containerized live capture and verifier and uploads the captures,
manifest, and verifier logs; otherwise it fast-paths to a pass. The
`live-wire-exemption` label records a dated, expiring reviewed exemption that
waives only the capture. The authoritative path list and exemption convention
live in `Tests/Support/wire/classify-wire-change.mjs` and
`docs/wire-compatibility.md`, respectively.

### Fresh wire evidence (live capture)

Fresh evidence of current wire behavior is produced only by the live
reference-agent capture path (`axoloty-tool wire capture`, `wire` category).
It runs pinned reference agents against a real MQTT broker and records raw
captures, a manifest carrying provenance, reference version, scenario, and
normalization profiles, plus Swift-side semantic verification. The fixture
bundle is never presented as this evidence.

## Release checkpoint

### Release checklist

Steps 1 to 6 prepare the release pull request. Steps 8 to 11 use the merged
commit. If you change anything after step 8, start again at step 5.

1. Set `VERSION` and update the version in the documents. The
   `repository-authority` node of `make verify` names each file that you missed.
2. Read `git log <last tag>..HEAD`. Give every change that a user can notice an
   entry in `CHANGELOG.md` and `docs/releases/<version>.md`, with migration steps
   where a program can break. Set the date and the compare links.
3. Check the documentation claims. Compare examples, limits, and support levels
   with the source, and the roadmap with the state of its issues.
4. Run `make api-baseline API_BASELINE_MODE=update` and
   `make axoloty-tool AXOLOTY_TOOL_ARGS="zenoh api-baseline update"`, and review the
   diff. Remove entries from `ACCEPTED` and `ACCEPTED_REMOVALS` in
   `compare-core-api-release.py` that the last release already contains.
5. Commit, then run `make verify`.
6. Run both allocation checks, which no CI job runs:
   `make benchmark-wire-allocation` and
   `make benchmark-static-io-ownership-allocation`.
7. Merge the pull request when the required checks pass.
8. Start these workflows manually on `main`: `Live Wire Compatibility` with
   `run-live` enabled, `Zenoh live integration (main)`, and `macOS smoke`. A push
   runs the live tests only when it changes certain paths. Record the macOS
   result; see the [manual macOS oracle](./testing.md#manual-macos-oracle).
9. Run `make checkpoint` on the clean commit. Set `AXOLOTY_CI_RUN_URL_WIRE` and
   `AXOLOTY_CI_RUN_URL_ZENOH_LIVE` to the runs of step 8.
10. Tag that commit `v<version>`, push the tag, and publish the GitHub release
    from the release notes.
11. Check the published package:
    `make test-axoloty-semver-consumer AXOLOTY_CONSUMER_LOCAL=0`.

### Checkpoint command

`make checkpoint` (or `axoloty-tool release checkpoint`) is the release
certification gate. It runs the `release` category, except the nodes of
attested categories (`wire` and `zenoh-live`) and the nodes that the host
platform does not support. It also generates a SwiftPM SBOM.
The tooling derives its `releaseGates` from the `tiers` array in the test-tier
manifest. The current gates are `ci`, `wire`, `wire-cbor`, `embedded`,
`zenoh-live`, and `zenoh-offline`; the `release` category is their union, plus
the Apple-host oracle and the release consumer check. The checkpoint manifest
records a disposition for each gate:

- **executed** — a covering node ran and passed inside the checkpoint;
- **failed** — a covering node ran and at least one failed;
- **attested** — a valid external evidence bundle was supplied for the gate;
- **covered-by-ci** — the tier is declared `"required": false`, no covering
  node ran, and no bundle was supplied. The checkpoint records
  `covered by CI, see <workflow>` (the tier's `workflow`) and, when
  `AXOLOTY_CI_RUN_URL_<GATE>` is set (gate upper-cased, `-` as `_`, for example
  `AXOLOTY_CI_RUN_URL_ZENOH_LIVE`), the CI run link. It never fails the
  checkpoint;
- **skipped** — no covering node ran and no attestation was supplied.

The command fails if any required gate is skipped or has invalid evidence, so a
release cannot be certified with missing mandatory-tier proof. The live `wire`
and `zenoh-live` tiers are attested but not required: CI owns them
(`wire-compatibility.yml`, `zenoh-live-main.yml`), and nothing in this repository
produces an evidence bundle for them, so the checkpoint reports them as
covered by CI instead. Any bundle that is supplied for any gate, including
these, is validated and fails the gate when invalid or when an explicit path
is missing.
Point the checkpoint at one evidence root with `AXOLOTY_EVIDENCE_DIR`; each
gate is loaded from `<root>/<gate>/evidence.json` and its declared artifacts
are rehashed. Every bundle must identify the repository, full commit SHA, Git
tree, semantic version, clean checkout, producer, and schema version. Imported
CI or device evidence must also carry external provenance. A legacy
`AXOLOTY_ATTESTATION_<GATE>_PATH` path is accepted only when it points to the
same typed bundle format; status-only JSON is rejected. Both
`AXOLOTY_EVIDENCE_DIR` and the per-gate paths are read inside the development
container, so give them relative to the checkout. The checkpoint manifest
records the validated bundle digest alongside executed and failed gates. Set
`AXOLOTY_EVIDENCE_PRODUCER_ID` to require a specific producer identity in every
supplied bundle; a mismatch fails the gate instead of attesting it. When the
variable is unset or empty, any validated producer is accepted.

Hardware remains forbidden in `make verify` and every ordinary tier; device
qualification runs in `phynics/axoloty-embedded`.

### G6 evidence producers

The architecture checker can require compiler-input receipts with
`AXOLOTY_G6_REQUIRE_SOURCE_RECEIPTS=1`, naming one SwiftPM receipt and one
ESP-IDF/CMake receipt through `AXOLOTY_G6_HOST_RECEIPT` and
`AXOLOTY_G6_EMBEDDED_RECEIPT`. `Tests/Support/evidence/emit-g6-source-receipt.mjs`
derives a receipt from an actual `compile_commands.json`; the validator then
compares canonical repository-relative path/hash sets for `AxolotyWire` and
`AxolotyProtocol`. Without receipts, the checker still validates
the package manifests, the consumer contract, copied portable sources, and
Embedded conditionals. That result is not release evidence.

The public-product gate derives its inventory from `swift package dump-package`
and builds every expected library and executable in both configurations before
running side-effect-free `--help` smoke commands. The wire matrix validator
requires exact set equality with `g6-scenario-matrix.json`, normalized capture
artifacts, broker/Axoloty/CoatyJS logs, and exact commit, executable,
CoatyJS-lockfile, broker, and matrix identities. No test node runs the
resource-evidence validator; run
`Tests/Support/evidence/validate-g6-resource-evidence.mjs` manually. Resource
evidence is bound to the exact bytes of `Tests/Support/evidence/g6-resource-policy.json`. The policy
requires two independent host runs, two physical ESP32-C6 power-cycle runs,
production Embedded Swift, the sustained workload limits, and each required
device metric. The validator rejects a C surrogate.

## Adding tooling

Add orchestration behavior to the `AxolotyTooling` target with injected process,
filesystem, environment, clock, or platform boundaries as applicable. Add
Swift Testing coverage and expose the behavior through `axoloty-tool`; add a short Make
alias only when Linux contributors need a documented container entry point.
Do not add a new Bash or Python front controller.

## Runtime and debug applications

The runtime/debug products are published by the sibling
[`phynics/axoloty-debug`](https://github.com/phynics/axoloty-debug) package:

- **`axoloty-debug`** — the `serve mqtt|mcp|dev` supervisor CLI.
- **`axoloty-inspect`** — the MQTT object inspector.
- **`axoloty-mcp`** — the MCP server.

Their build, behavior, and reference documentation live in that repository.
This repository's `Tools` harness does not build or link them; the container
`serve-*` targets invoke the `axoloty-debug` binary.
