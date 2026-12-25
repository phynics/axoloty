# Axoloty Zenoh façade conformance

`Sources/AxolotyZenohContract/Resources/axoloty-zenoh-facade-v2.json` is the
single shared fixture artifact for the `axoloty_zenoh_*` C ABI. The Swift test
target at `ContractSuite/` decodes these vectors; test bodies do not contain
carrier-specific branches. `CAxolotyZenoh` and `CAxolotyZenohTestSupport` are
the harness seam: the former provides the façade ABI and the latter supplies
an unrestricted test publisher for inbound overflow cases. A backend
conformance run selects implementations for these stable target/module names
without changing test assertions or fixtures.

## Versioning and consumption

The artifact uses SemVer in `contractVersion`. Patch releases correct fixture
metadata without changing expected behavior. Minor releases add optional
vectors or clarify requirements without weakening existing assertions. Major
releases may change ABI and requirements. Version 2 changes subscribe to return
an opaque handle and scopes unsubscribe, polling, queue depth, and overflow
counters to that handle. Version 2.1 adds the synchronous connected-router count
query and its router-presence vectors without changing prior requirements.
Version 2.2 makes admission route-authoritative: the façade admits every
inbound sample and treats the Zenoh `Encoding` label as an advisory diagnostic
that never gates delivery. It adds the foreign-label, unlabeled-sample, and
external-route vectors. The prior drop-on-non-CBOR-label test encoded a defect,
so this is a clarification, not a weakening of a conforming assertion.
Version 2.3 lets each implementation choose its receive-queue capacity, with a
minimum of four frames. The queue tests read the capacity from
`AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY`, so an implementation with four frames
still conforms.
Version 2.4 adds the checksum attachment and its vector. A publication carries it.
An inbound sample that does not match is dropped and reported as
`AXOLOTY_ZENOH_DAMAGED_FRAME`. A sample without an attachment is admitted as before.
The rule is in [`docs/protocol/axoloty-1.md`](../../docs/protocol/axoloty-1.md#checksum-on-zenoh).
Version 2.5 adds fields to `axoloty_zenoh_config_t`: gossip, further connect
endpoints and listen endpoints. It also adds router mode. Zero in a new field
means "off", so a caller that clears the structure needs no change. An
implementation that has no router mode, or that supports one connect endpoint and
no listen endpoint, returns `AXOLOTY_ZENOH_INVALID_ARGUMENT` for the others.
`axoloty_zenoh_link_status()` is for hosts, and a firmware implementation can
leave it out. Version 2.5 also sets when a full queue is reported, so an
implementation that reports it only when the queue is empty must change.
Version 2.6 adds `axoloty_zenoh_declare_liveliness()`,
`axoloty_zenoh_watch_liveliness()` and `axoloty_zenoh_poll_liveliness()`. They are for
hosts, and a firmware implementation can leave them out. The other hosts then use the
presence lease of the device.
Version 2.7 adds certificates for QUIC links: the `security` field of
`axoloty_zenoh_config_t` and `axoloty_zenoh_certificate_refusals()`. An
implementation without certificates returns `AXOLOTY_ZENOH_INVALID_ARGUMENT` when the
field is set, and can leave out the function.
A conformance report MUST identify both this contract version and the exact
Axoloty Git revision that supplied it.

`phynics/axoloty-embedded#8` consumes the artifact by pinning the Axoloty Git
revision and extracting only the contract directory, for example:

```sh
git archive <axoloty-commit> Packages/AxolotyZenoh/CONFORMANCE.md \
  Packages/AxolotyZenoh/ContractSuite \
  Packages/AxolotyZenoh/Sources/AxolotyZenohContract | tar -x
```

This pins the test bodies, fixture, and rules to immutable source without
making anything under `Tests/`, the root `.build`, or a parent-directory layout
available to firmware consumers. `ContractSuite/` is the SwiftPM test-target
path so the embedded conformance runner can compile the same source against its
local harness modules. The tradeoff is that the embedded conformance runner
must explicitly refresh its revision pin when the contract changes; it must not
copy and maintain a second contract. **`phynics/axoloty-embedded#8` must re-pin
the Axoloty revision that contains contract 2.7.0, with the advisory encoding
rule and the checksum; pico must implement the same rules and vectors, or record a divergence with
capture or test evidence.** The `axoloty-zenoh-facade-v2.json` filename remains
because the major ABI generation is still version 2; the additive minor version
is identified by `contractVersion`.

## Fixed subscriber and queue bounds

`AXOLOTY_ZENOH_MAX_SUBSCRIBERS` is eight per session. It is a power of two so
three low bits encode a subscriber slot in opaque generation-guarded handles.
Two slots accommodate the profile-interest expressions
`axoloty/1/<namespace>/*/*` and `axoloty/1/<namespace>/*/*/*`; six remain for exact
external routes. The host configuration therefore caps
`maximumExternalRoutes` at six instead of the former 64.

Each subscriber has its own queue of 1,024 frames in this implementation. A
device implementation can use fewer, but at least four. Each frame holds a fixed 256-byte key array and a
pointer to a heap buffer. The façade allocates that buffer at the actual payload
length, up to the session's `maximumPayloadBytes`. Queue capacity in
the host binding is per subscription, not shared across the session. The payload
bytes in all queues of one session are limited together, to 128 MiB
(`AXOLOTY_ZENOH_MAX_READY_SAMPLE_BYTES`).

The façade supports four sessions.

## Required behavior

Both implementations of the façade ABI must satisfy all assertions in the
shared contract suite. In particular:

- lifecycle operations open, report state, close, reject repeated close, and
  allow a closed slot to be reopened;
- publish and subscribe preserve key and payload bytes, including zero and
  non-UTF-8 payload bytes;
- different sessions can subscribe independently;
- one session can hold both profile-interest shapes and an exact external route
  at once, each with an independent queue and counters;
- unsubscribing one handle leaves the other subscriptions active;
- subscriber saturation and stale or foreign handles fail without partial
  mutation;
- queue saturation drops newest frames and reports the bounded drop count;
- a full queue is reported at the place of the gap: after the frames that were
  queued before the first drop, and before any later frame, also when the queue
  is never empty (since 2.5.0);
- over-limit inbound keys and payloads are discarded and reported, never
  truncated;
- a publication carries its checksum, and a sample that does not match its
  checksum is discarded and reported;
- an unreachable session returns the façade transport failure and releases
  its slot.
- a freshly opened peer session reports zero connected routers with `OK` when
  no router is present; a closed session returns `NOT_OPEN`; null or foreign
  handles and null output pointers return `INVALID_ARGUMENT`.

## zenoh-c test mapping

| Contract operation | Test assertion |
|---|---|
| Open/close | `openStateClose` |
| Publish | `copiesBorrowedPayload` |
| Subscribe | `subscribePollRoundTripAndUnsubscribe` |
| Unsubscribe | `subscribePollRoundTripAndUnsubscribe` |
| Round-trip | `subscribePollRoundTripAndUnsubscribe` |
| Binary payload | `subscribePollRoundTripAndUnsubscribe` and `copiesBorrowedPayload` |
| Multiple subscribers | `multipleSubscribersReceiveSameFrame` |
| Concurrent subscriptions and independent removal | `concurrentSubscriptionSlots` |
| Queue overflow | `fullQueueDropsNewest`, `fullQueueIsReportedAtTheGap` |
| Advisory encoding admission | `profileRouteForeignEncodingIsAdmitted`, `profileRouteUnlabeledSampleIsAdmitted`, `externalRouteForeignEncodingIsAdmitted` |
| Checksum | `publicationCarriesChecksum`, `damagedFramesAreDropped` |
| Key overflow | `oversizedFramesAreNotTruncated` |
| Payload overflow | `oversizedFramesAreNotTruncated` |
| Session failure | `unreachableClientCleansUp` |
| Reopen | `capacitySaturationAndRelease` |
| Connected-router presence | `connectedRouterCount`, `connectedRouterCountInvalidArguments` |

The suite documents no backend-specific tolerances. Divergence status:

> Existing vectors remain to be qualified by phynics/axoloty-embedded#8. Contract 2.2.0 requires its pico implementation to apply the same advisory encoding rule and provide the connected-router query and vectors; if it cannot, record the divergence with evidence (no pico-backend comparison was performed here).

## MQTT and Zenoh protocol trace parity (#811)

`AxolotyProtocolTraceTestSupport` owns one trace schema, fixture corpus,
canonical observations, and runtime replay adapter. The Zenoh tests reuse this
module for 34 protocol-eligible traces. They run each trace through `MQTTBinding`
with the root package's in-process broker and through `ZenohBinding` with an
injected session. They do not start `zenohd`. The MQTT leg carries the sealed
`coaty/3` JSON contract; the Zenoh leg carries the `axoloty/1` CBOR contract
(ADR 0009).

The adapter suppresses startup and state-seeding publications. It sends outbound
actions from scenario steps through each binding. The comparison ignores
carrier keys, timestamps, and transport identifiers. It compares actions,
families, normalized correlation labels, payloads, route classes, rejections,
and protocol state.

The parity run uses 34 of the 35 stored traces. It covers all 13 closed-profile
families (`ADV`, `DAD`, `CHN`, `ASC`, `IOV`, `DSC`, `RSV`, `QRY`, `RTV`, `UPD`,
`CPL`, `CLL`, `RTN`), plus malformed, duplicate, saturation, correlation,
deadline, and external-route cases. It omits one profile-defined fixture:

- `negative-payload-limit` measures the JSON fixture against Zenoh's fixed
  2,048-byte receive-buffer maximum, so the CBOR leg cannot reproduce its
  rejection; the frame is rejected before it reaches `AxolotyProtocol`.

The root trace suite continues to verify both cases against the shared protocol
implementation. They are outside cross-carrier protocol-observation parity
because each tests an encoding-specific boundary. The parity check does not
tolerate differences in protocol observations.

The route-classification contract required by #808/#811 is profile-bound: each
binding classifies its own profile route as Coaty and a foreign profile route as
External. The test asserts every row.

| Binding | Route bytes | Classification | Reason |
|---|---|---|---|
| MQTT (`coaty/3`) | `coaty/3/node/IOV/...` | Coaty | Active namespace, IOV family |
| MQTT | `coaty/3/node/ADV/...` | Unrelated | Non-IOV family |
| MQTT | `coaty/3/other/IOV/...` | Unrelated | Inactive namespace |
| MQTT | `axoloty/1/node/IOV/...` | External | Foreign profile |
| MQTT | `legacy/source/value` | External | External route |
| MQTT | `bad//route` | Unrelated | Malformed route |
| MQTT | `bad/+/route` | Unrelated | Malformed route |
| MQTT | `bad/*/route` | External | MQTT external-route classifier permits `*` |
| MQTT | One non-UTF-8 key byte (`FF`) | External | External classification |
| Zenoh (`axoloty/1`) | `axoloty/1/node/IOV/...` | Coaty | Active namespace, IOV family |
| Zenoh | `axoloty/1/node/ADV/...` | Unrelated | Non-IOV family |
| Zenoh | `axoloty/1/other/IOV/...` | Unrelated | Inactive namespace |
| Zenoh | `coaty/3/node/IOV/...` | External | Foreign profile |
| Zenoh | `legacy/source/value` | External | External route |
| Zenoh | `bad//route` | Unrelated | Malformed route |
| Zenoh | `bad/+/route` | Unrelated | Malformed route |
| Zenoh | `bad/*/route` | Unrelated | Zenoh rejects wildcard key expressions |
| Zenoh | One non-UTF-8 key byte (`FF`) | External | External classification; frame admission rejects it |

The `*` row is deliberate: MQTT's route classifier permits this byte in an
otherwise external topic, while Zenoh rejects wildcard key expressions and
external activation fails before subscription. The test asserts each side's
documented result and excludes only this row from classification equality.
This adapter-level divergence does not relax protocol trace equality. The
non-UTF-8 row compares classifier results only; a Zenoh inbound frame must
still be valid UTF-8 before it can become a runtime route. The profile-owned
rows are not a divergence: they follow directly from ADR 0009, which binds each
carrier to one profile.

### Lifecycle last will

| Behavior | MQTT | Zenoh | Result |
|---|---|---|---|
| Unclean-disconnect Deadvertise (runtime `RuntimeTransportLastWill`) | Installed as the broker will | Accepted and discarded (`_ = lastWill`) | Deliberate divergence |

`ZenohBinding.start(receive:lastWill:)` ignores the will because Zenoh has no
broker that could publish it. With presence, a Zenoh liveliness token shows instead
that a host is gone
([ADR 0024](../../docs/adr/0024-zenoh-liveliness.md)). Graceful shutdown still publishes Deadvertise on both
carriers. Only unclean-disconnect notification differs. The divergence is
outside protocol trace parity, because traces do not model broker-published
wills. See `docs/transports/zenoh.md`.
