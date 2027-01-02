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
| 2 | One wire profile: `axoloty/1` CBOR. `coaty/3`, the CoatyJS duty and the profile branches go. This row is a hypothesis that [a trial decides](#tradeoffs) | No CoatyJS peer exists outside tests. The parts in scope need a CBOR form in any case |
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

## Tradeoffs

The table gives the gain and the loss of each row of
[the direction](#the-direction-in-one-page), with a judgement. Eleven rows
hold. Row 2 carries most of the cost, and it is the only row that cannot be
taken back after a release. The owner chose on 1 January 2027 to treat it as a
hypothesis that a trial decides.

| Row | Gain | Loss | Judgement |
| --- | --- | --- | --- |
| 1. 2.0 may remove public API | The only way to remove a part of a frozen product. The seven names that 1.11.0 deprecates can go | 1.0.0 is from 1 November 2026, so the stability promise lasts months. Two lines to maintain while main stays 1.x | Keep. The cost grows with the life of the 2.0 branch |
| 2. One profile, `coaty/3` goes | 2,361 JSON-only lines and about 60 branches leave. One test matrix. 1,103 s less in a release run. 6,816 bytes less device text. Each new feature is built once | Coaty interoperability, the first goal of 1.x. The only independent check of the wire: CoatyJS is a second implementation, and `axoloty/1` has none. Payloads that a person can read on a broker. Typed objects, schema macros, Coaty models and IO routing do not run until a CBOR object model exists. Three consumers migrate | A trial decides |
| 3. Zenoh and MQTT carry `axoloty/1` | iOS and Linux arm64 stay reachable. Two adapters for one profile make the transport seam real | A combination that no test runs today. MQTT without JSON loses what made it useful to other tools | Keep while the platforms force it |
| 4. `axoloty/1` keeps its bytes | Device evidence, the golden corpus and firmware certificates stay valid. 1.x and 2.0 peers work together on Zenoh | The clean-up stops at the wire: two Advertise routes, two Update routes, several replies per request | Keep. A new profile repeats the cost of row 2 for a smaller gain |
| 5. Stable Zenoh gates 2.0 | 2.0 does not ship with its main path marked experimental | The date depends on outside evidence and on upstream Zenoh. Unrelated improvements wait behind the gate | Keep. Ship what is compatible with 1.x earlier |
| 6. One call surface, contracts become codecs | 1,304 lines and 56 public declarations less. One way to advertise instead of six | The compiler no longer pairs an operation with its parameter and result types. "No consumer uses a contract" is weak evidence: contracts shipped in 1.3.0 on 23 December 2026 | Keep the goal. The strong reason is that a contract cannot express Gnostic's envelopes. Keep a typed pairing as a thin layer on the codecs, and let Gnostic try it before the contracts go |
| 7. A `Codable` codec for CBOR | Replaces Gnostic's 267-line codec and its six direct uses of the CBOR writer | New public rules for UUID fields and dates. Host only, so a device defines the same payload again. The JSON envelope encoder of 1.11.0 becomes obsolete | Keep |
| 8. An Advertise stays until withdrawn | Applications stop repeating objects after a reconnect. One lifetime per object | The runtime keeps the bytes of every object against its budget. A stop sends one Deadvertise per object. Delivery counts change | Keep. The largest gain for an application at a small cost |
| 9. One mode, budgets always on | The "legacy" and hosted runtimes become one. The 64 MiB qualification settings go | The default budget must suit a small host. The hosted limits are fixed today at 320 payloads and 128 MiB per direction | Keep, with defaults from a measurement on a small host |
| 10. The host owns its clock | A raw request ends without `expire(nowMS:)`. Five public `nowMS` parameters go | The host and static trace parity drives time through those parameters and needs an injectable clock in their place | Keep. The deadline part is compatible with 1.x |
| 11. Typed IO finished, one admission rule | Two copies of one rule, which differ, become one | "Finished" is built without a consumer. Typed IO on `axoloty/1` needs the CBOR object model | Split. One rule is a defect fix. The rest waits for a firmware example |
| 12. A part without a consumer is parked | SensorThings and the predicates leave the frozen surface | Gnostic's Call and Query filters stay application code. A parked part that returns later is close to a rewrite | Keep. It can be taken back until 2.0 is tagged |

The product does not get much smaller. About 6,000 of 46,000 product lines
leave: the JSON-only source, the contracts and SensorThings. A CBOR object
model, a codec and an MQTT binding bring an estimated 3,000 to 4,000 back. The
gain is fewer branches and one test matrix.

Most of the new work is in the parts that are in scope without a consumer:
typed IO, IO routing, schema macros and Coaty models. All four need a CBOR
form. The rows that help an application most are 8, 10 and 7, and none of them
needs row 2.

### What the trial for row 2 must answer

1. What does the CBOR object model look like, and what does it cost on a
   device?
2. What checks the wire when CoatyJS is gone? Without an answer, the tests
   compare Axoloty with itself.
3. What breaks and what shrinks on a throw-away branch that removes JSON and
   sends `axoloty/1` over MQTT?
4. Does the Zenoh host library run on iOS and Linux arm64? If it does, MQTT
   can leave the direction and rows 2, 3 and 5 get simpler.
   [A first check](#zenoh-on-ios-and-linux-arm64-a-first-check) answers yes
   for Linux arm64 and for the iOS simulator. A real iPhone is not tested.

### Zenoh on iOS and Linux arm64: a first check

One study on a Mac with Apple silicon, at `a156df8e`, on 1 January 2027. It
changed no source of the adapter. None of its runs is an official tier run.

| Platform | Result | What support still needs |
| --- | --- | --- |
| Linux arm64 | The upstream `zenoh-c` and `zenohd` 1.10.2 archives work. All tests of the offline tier (127) and of the live tier (24 and 13) pass in a Linux arm64 VM | Two checksums in the provisioning, an arm64 development image, a CI job, and an ADR that replaces [ADR 0010](../adr/0010-zenoh-supported-host-matrix.md) |
| iOS simulator | `zenoh-c` 1.10.2 builds from source for the device and the simulator, without shared memory, which does not compile for iOS. An application with the `Zenoh` trait builds for both. In the simulator two runtimes exchange Channel messages through a router, as peers over TCP, and as peers found by multicast | A reproducible XCFramework with a checksum, a binary target for iOS, a CI job, and an ADR: [ADR 0006](../adr/0006-zenoh-host-dependency-packaging.md) rejected a binary target and a build from source |
| iPhone | Not tested | The local network permission and the multicast entitlement, which the simulator does not enforce. Sockets after suspension and lock. One message was lost in the simulator after 59 s in the background with a router restart, and the study does not say whether the runtime reported it |

The tier runner refuses to run outside the pinned container, so the study ran
the commands of each node directly. Peer discovery in the VM needed the
multicast flag on its network interface, which is a property of that VM.

For Linux arm64, platform reach no longer depends on MQTT. For iOS, that
conclusion waits for a test on a device, like the MQTT test of
[#1372](https://github.com/phynics/axoloty/issues/1372).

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
- **Zenoh on a real iPhone.**
  [A first check](#zenoh-on-ios-and-linux-arm64-a-first-check) built and ran
  the adapter in the iOS simulator. The local network permission, suspension
  and lock on a device are not tested. Until then MQTT stays for iOS.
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
4. Run [the trial for row 2](#what-the-trial-for-row-2-must-answer): design
   the CBOR object model, then remove the JSON profile on a throw-away branch
   and send `axoloty/1` over MQTT.
5. Design, each in its own session: the maintained object, the watch, the
   codecs that replace the contracts.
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
