# When a command loses its answer

[Core #1383](https://github.com/phynics/axoloty/issues/1383) tests the
[command cases](./v2-conformance.md#commands-and-compatibility) with a
hosted caller and two independent providers. The caller can select a
reply. It cannot tell from that reply how many providers acted.

## Ordered inputs

[CommandRecoveryTests](../../Tests/AxolotyTests/Runtime/CommandRecoveryTests.swift)
uses `collect(limit: 1, accepting:)` for a Call to `switch.set` and an
Update of a `com.example.Switch` object
on both `coaty/3` and `axoloty/1`. It uses the runtime's scoped request,
handler, ledger and reconnect paths. The test controls transport delivery.

1. Try a valid command while the caller is stopped. Start the caller and
   drain through a Channel message to detect any queued command.
2. In each admitted case wait for every command frame. A Call has one.
   The noncanonical Update has a core route and an object-type route with
   separate correlations. Deliver each copy to A and B. Wait for both
   responses before delivering the next copy.
3. Record the correlation on handler entry. Each successful edit appends
   the request bytes to that provider's log. Refusal leaves the log alone.
   Hold all replies until both providers have finished acting.
4. Drop all replies, cancel, or feed A's first reply then B's last reply
   to a caller accepting only B. In the acceptance race the task cancels
   itself as it chooses B. This fixes the order without sleeping.
5. Reconnect the caller once. Wait for a later Channel handoff on the same
   queue, compare all command frames and each provider's logs, and try the
   old replies against the new session.

## Observed effects

Each cell for a provider gives **handler entries / edits**. The counts
apply separately to each wire profile. A rejected reply and a rejected
command have different consequences.

| Trial | Call A | Call B | Update A | Update B | Caller observation |
| --- | --- | --- | --- | --- | --- |
| Local refusal | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | No admission |
| Drop every answer | 1 / 1 | 1 / 1 | 2 / 2 | 2 / 2 | Disconnected, execution unknown |
| Accept only B | 1 / 1 | 1 / 1 | 2 / 2 | 2 / 2 | One success from B |
| B refuses the edit | 1 / 1 | 1 / 0 | 2 / 2 | 2 / 0 | Remote error from B |
| B sends an invalid result object | 1 / 1 | 1 / 1 | 2 / 2 | 2 / 2 | B's reply fails decoding |
| Cancel before delivery of the reply | 1 / 1 | 1 / 1 | 2 / 2 | 2 / 2 | Cancelled |
| Cancel inside acceptance | 1 / 1 | 1 / 1 | 2 / 2 | 2 / 2 | B's selected result wins |

Reconnect added **zero invocations and zero edits** in these trials.
Never infer permission to retry an admitted command from a missing reply,
a decoder failure, a remote error or cancellation. A command's durable
identity and reconciliation belong to the application
([Gnostic #785](https://github.com/phynics/Gnostic/issues/785)).

[Gnostic’s 1.8.0 comparison](https://github.com/phynics/Gnostic/issues/784#issuecomment-8181382487)
used the raw form of the same collection. Both handlers ran for one Call
on each profile. Only the addressed reply reached the caller. A separate
MQTT outage added no invocations before a new explicit Call. These tests
use typed results to distinguish remote refusal from a malformed reply.
The caller checks the collection’s loss count separately from the replies
the transport intentionally withholds.

## Compare revisions

| Role | Core revision |
| --- | --- |
| Gnostic baseline | [1.8.0](https://github.com/phynics/axoloty/commit/5af91d0b15d71423c8db63ef00768813216399e1) |
| Previous release | [1.9.0](https://github.com/phynics/axoloty/commit/49509205bf88238ed378c6ee9632797751d50b72) |
| Candidate library | [2dc631d1](https://github.com/phynics/axoloty/commit/2dc631d18bae5c4fafbf42051071d93b7950faee) |

On 29 December 2026 all three revisions passed the same 14 Call cases,
14 Update cases and four exchange cases on Linux with Swift 6.4.4. The
nine accompanying tests also passed, including raw dispatch, typed
matching and profile versus external IO routing. No command frame or
application answer changed across these pins. These cases require no wire
migration. Keep handlers safe to repeat on the two original Update routes.

`CommandCapture.frames` holds fixed request and response routes, IDs and
payload bytes. Every revision must emit the exact request, consume that
capture as a provider, emit the exact answer and consume the captured
answer as a caller. This checks both directions by offline replay. A live
CoatyJS run checks the JSON profile separately.

In the rollback control the caller closes after the provider has acted on
a second request but before its answers arrive. Start a fresh caller with
the original source ID. It must reject the delayed responses, publish only
the barrier and leave both copies of a dual Update retired. This checks
Core session replacement. It cannot exercise a consumer's persisted queue,
firmware rollback or a broker redelivering a frame.

## What a caller may conclude

These rules come from the v2 specification of 27 December 2026.
[Goal 2 of v2](./axoloty-v2.md#2-one-small-core-20-api-with-explicit-command-outcomes)
makes them part of the Core 2.0 API.

Automatic interest recovery may repeat discovery and supported declarations.
It must never resubmit an admitted Call or Update. Keep one-way publication
policy separate. Start with [`collect`](../API.md#scoped-requests-and-observations)
for a bounded reply set. Keep its existing completion and drain semantics.

| What the caller sees | What it may conclude |
| --- | --- |
| Local refusal before admission | No submission by this attempt. The caller may retry a transient refusal inside its deadline. |
| Admitted, then no usable reply, cancellation or loss | Execution unknown. Reconcile using the application's durable operation ID. |
| Valid return or remote error | This responder reported this result. Other providers may have acted too. |
| Several replies, or a filtered first reply | Reply selection cannot restrict execution. Keep [both Update routes](../API.md#request-delivery-and-migration) and count actual effects. |

An application may retain private data, filters, schema versions and
unknown fields in an owned raw payload. A decoding failure must be
distinguishable from a remote error, a local refusal and a silent peer.

## Reproduce

Use a separate checkout per revision. Copy only the new Swift test file
to the same relative path on the release tags. From each root use the
[pinned Linux image](../testing.md) and run the focused checks.

```sh
heavy make test-one FILTER='commandRecovery|capturedUpdateCopies|mixedIoRoutes|objectRespondersLeaveOtherRequestsRaw|objectRespondersByType|objectResponderOrder|scopeDualUpdate|scopeFirst|contractWireBytes|objectRequestBytes'
```

Run `heavy make verify` and `heavy make test-tier TIER=wire` on the clean
candidate. Compare raw dispatch, typed matching and external-route isolation
separately. [The Discover comparison](https://github.com/phynics/axoloty/issues/1379#issuecomment-8167641051)
counts firmware answer changes apart from raw delivery. Stop adoption on
any new command delivery, missing effect, stale correlation or unexpected
wire difference and preserve the failing trace for review.
