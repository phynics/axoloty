# Directions for v2: an exploration

**Exploration of 1 January 2027. Not adopted.** This document changes no
decision. The [v2 specification](./axoloty-v2.md), the [roadmap](../ROADMAP.md)
and the accepted ADRs stay in force. Where the direction below contradicts
them, [the last section](#decisions-that-this-direction-would-replace) lists
the sentence. Nothing here approves a branch, a removal, an issue or a release.

The owner asked for directions under three headings: double down on
strengths, patch gaps, drop luggage. The answers came from a design review of
Core at `a156df8e`, a count of what the three consumers use, and two reports
on the cost of each direction.

## The direction in one page

| | Direction | Main reason |
| --- | --- | --- |
| 1 | 2.0 may remove public API | Luggage in a frozen product cannot go in 1.x |
| 2 | One wire profile: `axoloty/1` CBOR. `coaty/3`, the CoatyJS duty and the profile branches go | No CoatyJS peer exists outside tests. The parts in scope need a CBOR form in any case |
| 3 | Two carriers: Zenoh and MQTT. MQTT stays until Zenoh runs on iOS and Linux arm64 | The pinned Zenoh host library covers Linux x86_64 and macOS arm64 only ([ADR 0010](../adr/0010-zenoh-supported-host-matrix.md)) |
| 4 | `axoloty/1` keeps its bytes | 1.x and 2.0 peers still work together on Zenoh. The owner is open to a cleaned `axoloty/2` instead |
| 5 | A stable Zenoh host product gates 2.0 | Zenoh is then the main path ([#1278](https://github.com/phynics/axoloty/issues/1278)) |
| 6 | One call surface on encoded payloads. Typed contracts become codecs | No consumer uses a contract in production. There are six ways to advertise today |
| 7 | A host codec from `Codable` to CBOR and back | Gnostic converts JSON to CBOR with its own codec |
| 8 | An Advertise means "advertised until withdrawn" | Applications repeat their objects by hand after a reconnect |
| 9 | One runtime mode with byte budgets always on | A payload limit selects a different stream behaviour today |
| 10 | The host runtime owns its clock | A raw request ends only when the caller calls `expire(nowMS:)` |
| 11 | Typed IO is finished, with one admission rule in `AxolotyProtocol` | The two runtimes have two copies that differ |
| 12 | A part without a consumer is parked | SensorThings, filters and predicates have none |

In scope without a consumer today, by the owner's choice: typed IO, the IO
routing product, schema macros with the Coaty models, and the embedded use
case.

## Evidence

### Who uses what

Counts of call sites or type names in Swift sources: Gnostic at `e560b8c`,
`axoloty-embedded` at `a15dabe`, `axoloty-debug` at `ff65a5a`. The firmware
repository's host programs, among them the dashboard, are test programs.

| Part of Axoloty | Gnostic | Firmware repository | Debug tools |
| --- | --- | --- | --- |
| Event streams registered on the builder | 14 | test programs | 3 |
| Raw `publish`, `request`, `respond` | 7 sites | test programs | 1 |
| Scoped calls (`withRunning`, `first`, `collect`, `observe`) | 0 | test programs | 0 |
| Typed contracts | 0 | one conformance host | 0 |
| Leased `advertise`, `presenceExpiries()` | 2 | 0 | 0 |
| Ordered reader (experimental) | 0 | one dashboard | 0 |
| Typed IO on the static runtime | 0 | 0 | 0 |
| Static runtime or processor driven directly | 0 | 15 | 0 |
| CBOR engine driven directly | 6 | 3 | 0 |
| SensorThings, IO routing, schema macros | 0 | 0 | 0 |
| Carriers | MQTT and Zenoh | MQTT and Zenoh | MQTT |

The three consumers name 43 of the 85 public types of the `Axoloty` product in
their sources, 23 of 59 in `AxolotyWire`, 21 of 80 in `AxolotyProtocol` and 15
of 43 in `AxolotyObjectModel`. A type that is used only through inference is
not counted, so the unused share is an upper limit.

### Why Gnostic uses no typed contract

[Gnostic's study](https://github.com/phynics/Gnostic/issues/784#issuecomment-8181382487)
found that a scoped `collect` fits a Call and a tool page, and removed
bookkeeping: four correlation IDs became one. It migrated nothing. A contract
cannot express what Gnostic sends:

- the Call filter, for the caller and for the responder
- a Discover for three object types, and several Resolves for one request
- an object filter in a Query
- a lease on an advertised object
- `RuntimeValueCodec.json()` works on `coaty/3` only and refuses a `Date`

Events leave the executor as bytes in every design. Gnostic and the inspector
need raw access to some families in every design. The typed contracts take
1,304 lines of code and 56 public declarations, and they run on the scoped
calls.

### What depends on JSON

`coaty/3` is the only profile that MQTT carries, so all three consumers use
it. No CoatyJS peer was found outside tests.

| Capability | `axoloty/1` on the host | `axoloty/1` on the static runtime |
| --- | --- | --- |
| Advertise, Deadvertise, Discover, Resolve, Channel, Update, Complete | Yes | Yes |
| Query and Retrieve, Call and Return | Yes | Replayed in parity tests, outside the supported surface |
| Typed objects, schemas, macros | No | No |
| Predicates and filters | No | No |
| Typed IO endpoints | Yes, metadata is stored as JSON and encoded again | No, refused |
| IO routing, SensorThings | No, `start()` fails | Not applicable |
| `Codable` values | No | Not applicable |
| Presence leases | Yes | Yes |

So the parts that stay in scope do not work on the profile that Gnostic and
the Zenoh firmware use. They need a CBOR form whether JSON stays or goes.

### What the design review found

The review named 15 candidates. These carry the direction:

- An advertised object has a different lifetime for each call that published
  it. Only the identity, IO endpoints and leased objects come back after a
  reconnect.
- The outbound queue is one concept in ten stored properties, with two
  definitions of "room".
- Three deadline mechanisms and five time sources exist in the host runtime.
- A runtime with hosted limits and one without deliver differently.
- Typed IO admission is written once per runtime.
- Peer facts leave the executor on six paths that share no order.
- The import rule is stated once in `docs/module-policy.yml` and again in five
  shell checks.

The review also named what to leave alone: the codec for event frames, the
plan, preflight, emit and commit path of the processor, the transport seam,
the builder, the frame budget, the scoped calls, the Embedded Swift gate and
the shared traces.

## What the direction removes

| Removed | Size | Source |
| --- | --- | --- |
| JSON-only source in `AxolotyWire`, `AxolotyObjectModel`, `AxolotyProtocol` | 2,361 lines | Lines inside `#if canImport(_JSONCore)` |
| Branches on the wire profile | about 60 | 21 in `AxolotyWire`, 6 in `AxolotyProtocol`, 3 in the static runtime, about 29 in the host runtime |
| Live CoatyJS scripts and reference agents | 6,446 lines | `Tests/Support/WireCompatibility` |
| Time of the live CoatyJS nodes in a release run | 1,103 s | One recorded local run |
| Typed contracts as a second call surface | 1,304 lines, 56 public declarations | Eight files of the host runtime |
| Predicates and the filter adapter | about 1,300 lines | JSON only, one user |
| SensorThings with its model and tests | 3,678 lines | No consumer |
| The rule that a repeated peer Advertise is delivered again | one processor branch | `coaty/3` only |
| Device text in a build without the JSON code | 6,816 bytes | [#1368](https://github.com/phynics/axoloty/issues/1368), a codec-only build |

Smaller removals follow from the same choices: the second lifecycle enum,
public cases that the host never produces, `expire(nowMS:)` and the `nowMS`
arguments of the host interface, the "legacy" event sink, the 64 MiB
qualification settings, and the `swift-json` dependency.

With one profile, review candidate 4 needs no work. A codec for single values
of both profiles has no purpose when the branches go.

## What the direction costs

| Cost | Detail |
| --- | --- |
| A CBOR object model | About 2,600 lines of typed objects, schemas, dynamic objects and macro output are JSON-based. This is the largest new piece. Its device cost is unknown |
| MQTT carries `axoloty/1` | The adapter fixes `coaty/3` in six places and never parses a payload. `TopicBuilder` needs a third Discover binding. No test sends CBOR over MQTT today. Presence leases and an MQTT last will have never met |
| A `Codable` codec for CBOR | Rules for UUID fields and dates. It replaces `json()` and the JSON envelope codec of 1.11.0 |
| 1.x and 2.0 peers on one broker | They do not see each other, and neither gets an error. A 2.0 host cannot bridge, because it has no JSON |
| Debug tools | `axoloty-inspect` and `axoloty-mcp` link only MQTT and parse JSON on their live paths |
| Firmware | Two of four profiles use MQTT with JSON ([embedded #163](https://github.com/phynics/axoloty-embedded/issues/163)). A production MQTT image with CBOR has never been built |
| Gnostic | Its ADR 0022 keeps MQTT with the JSON profile. It infers the carrier from the profile, so MQTT with CBOR would look like Zenoh |
| Changed delivery | A maintained Advertise and one runtime mode change delivery counts and stream lifetime for existing callers |
| Tests | 108 Swift test files mention `coaty/3`. The `wire-cbor` parity compares host JSON with static CBOR and needs a new reference |
| Real-broker coverage | The CoatyJS scripts also run Axoloty against Mosquitto. That coverage needs another home |

## What stays open

- **The ordered watch.** The specification proposes one watch. The
  experimental reader is the only code that gives one order. Gnostic's
  prototype added 141 lines and removed none. The dashboard went from 91 to 53
  coordination lines and kept one timer. Two reruns are in progress
  ([#1384](https://github.com/phynics/axoloty/issues/1384),
  [embedded #202](https://github.com/phynics/axoloty-embedded/issues/202)).
- **Typed IO behaviour.** Without an association the static runtime clears the
  source's transport state and the host returns `.notAssociated`. The two
  encoders map errors differently. A shared test must show whether an
  application can see the difference before one behaviour is chosen.
- **The shape of the CBOR object model.** `BoundedCBORObject` reads CBOR today
  and cannot edit it. Nothing looks a schema up at run time, so the schema
  registry may not survive.
- **`axoloty/1` or `axoloty/2`.** Two Advertise routes, two Update routes and
  several replies per request came from Coaty and are part of the frozen
  bytes. Removing them is a new profile with new device evidence.
- **Zenoh on iOS and Linux arm64.** Nobody has checked whether the host
  library can be built and tested there. Until then MQTT stays.
- **Outside users.** The count covers four repositories. Users elsewhere are
  unknown.

## A possible order

This is a sketch, not a plan.

1. Release 1.11.0. It already deprecates `lifecycleState()`, two operation
   forms that the runtime refuses, and four cases that it never produces.
2. Clean up tooling and documents: one import checker, tier nodes named by
   what they prove, module ownership stated once. No freeze applies.
3. Do the internal work that is compatible with 1.x: one owner for the
   outbound queue, and request deadlines that the host drives.
4. Try the direction on a throw-away branch: remove the JSON profile, send
   `axoloty/1` over MQTT, and measure what breaks and what shrinks.
5. Design, each in its own session: the CBOR object model, the maintained
   object, the watch, the codecs that replace the contracts.
6. Promote Zenoh, then decide on 2.0.

## Decisions that this direction would replace

| Source | Sentence |
| --- | --- |
| [ADR 0002](../adr/0002-seal-coaty-core-profile-3.md) | "The `coaty/3` binding remains a sealed compatibility domain." |
| [ADR 0008](../adr/0008-axoloty-1-cbor-extension-profile.md) | "CoatyJS interoperability remains a `coaty/3` property." "MQTT bindings default to `coaty/3`." |
| [ADR 0009](../adr/0009-zenoh-carries-only-axoloty-1.md) | "MQTT carries `coaty/3` in v1." The static runtime "keeps the sealed `coaty/3` JSON codec as its generic default". |
| [ADR 0011](../adr/0011-codec-format-seam.md) | "`coaty/3` JSON output must stay byte-identical" |
| [ADR 0012](../adr/0012-approved-product-and-ownership-contracts.md) | "`coaty/3` JSON is the compatibility profile" |
| [ADR 0005](../adr/0005-portable-object-model-boundary.md) | Number lexemes stay available for lossless round trips, and Coaty filters are adapted. |
| [ADR 0017](../adr/0017-configurable-payload-limits.md) | "MQTT carries sealed `coaty/3`." |
| `AGENTS.md` | "`coaty/3` remains sealed". `AxolotyMQTT` "carries `coaty/3` only". The pinned CoatyJS reference agent "is the wire-shape authority". |
| [Versioning policy](../versioning.md) | A deprecated symbol stays for at least one minor release. "`coaty/3` is sealed". |
| [Roadmap](../ROADMAP.md) | "Keep `coaty/3` sealed and test it against pinned CoatyJS." "A Core major needs a demonstrated incompatibility." |
| [v2 specification](./axoloty-v2.md) | "Keep the two wire profiles and try compatible improvements in 1.x first." |
| [v2 plan](./v2-plan.md#version-and-scope-decisions) | Core 2.0 requires "a demonstrated break in a frozen product that a compatible change cannot solve". |

ADR 0009 and ADR 0012 limit their MQTT sentence to v1, so a 2.0 decision can
replace them without contradicting their wording. Accepted ADRs are
superseded, not rewritten.
