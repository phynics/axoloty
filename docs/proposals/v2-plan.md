# Axoloty v2 delivery plan

**Adopted on 27 December 2026.** Give a host and a device the same
Discover and count their answers. In parallel, test the approved tracking
read and measure what Gnostic can remove on its existing pin. These three
experiments can proceed on today's wire profiles. Releases, new public
symbols and device qualification each require a separate decision.

**This plan covers the trials on 1.x, steps A to F.** On 1 January 2027 the
owner decided that v2 is a breaking Core 2.0. The [v2 goals](./axoloty-v2.md)
state what Core 2.0 is for. No plan for Core 2.0 itself exists yet. The
results of these steps are its evidence.

The rules that the steps test are in the [conformance cases](./v2-conformance.md),
the [tracking trial](./tracking-trial.md), the [reader trial](./scoped-reader-trial.md)
and the [command trial](./command-recovery-trial.md). The
[1.x assessment](./v1-assessment.md) identifies the baseline. The
[roadmap](../ROADMAP.md) and the closed
[epic #1381](https://github.com/phynics/axoloty/issues/1381) link each step to
its owning issues. [Epic #1423](https://github.com/phynics/axoloty/issues/1423)
tracks v2 now.

## Decisions already in force

- [Core #1371](https://github.com/phynics/axoloty/issues/1371#issuecomment-8115689280)
  keeps `isTracked` for 1.9.0. Prototype the current-table read separately.
  Public API and a displacement notification remain undecided. Keep the
  [Gnostic fallback](https://github.com/phynics/Gnostic/issues/917#issuecomment-8115272050).
- [Embedded #162](https://github.com/phynics/axoloty-embedded/issues/162)
  puts the Core 1.8.0 release lock and reliability before larger payloads.
  Use the existing 512-byte CBOR sensor. Preserve the
  [release-image checks](https://github.com/phynics/axoloty-embedded/issues/167).
- [Core #1044](https://github.com/phynics/axoloty/issues/1044) defers a
  separate observation product pending real projection evidence from
  [Gnostic #707](https://github.com/phynics/Gnostic/issues/707).
  Try consumer fixtures first. The stable products stay independent.

## Delivery order

The letters identify work in the plan. A, B and E1 can start together.
C can reproduce today's failures immediately, then use the results from
B and E1. D needs A and the dashboard path from C. E2 needs B, C and E1.
Neither consumer needs to wait for the other to qualify its own path.
F requires both consumer reports for the full v2 claim.
An independently useful, compatible change can ship on its own evidence
and release approval while a larger experiment remains open.

| Step and owner | Deliverable | Exit or stop condition |
| --- | --- | --- |
| A · Core and Embedded | Reproduce the false Resolve, specify the supported selector, add a portable matcher and preflight constrained sends. | [P1–P7 and B1–B4](./v2-conformance.md#shared-decisions) agree across profiles. Stop on changed raw dispatch, partial effects or a device budget regression. |
| B · Core and Gnostic | Prototype the approved tracking read behind experimental access. Compare existing and candidate projections on the same input log. | [S1–S7](./v2-conformance.md#presence-and-object-slots) preserve shared behavior. Publish which [catalogue cases](./v2-conformance.md#catalogue-timing) the read can and cannot resolve. Keep the fallback on any miss. |
| C · Core with both consumers | Exercise a scoped watch in a host fixture. Reuse current calls and report exactly which evidence is missing. | [W1–W8](./v2-conformance.md#host-observation-and-recovery) and [L1–L5](./v2-conformance.md#saturation-and-teardown) pass or produce a minimal failing trace for a separate decision. |
| D · Embedded with Core | Adapt the sensor and host peer on a candidate pin. Validate the runner on injected faults before using a board. | [Sensor trial](./v2-sensor-trial.md) passes in full. A failed recovery, invalid control or missing resource measurement blocks the corresponding claim. |
| E1 · Gnostic | Try the existing scopes for Discover, Query and Call on Core 1.8.0. | Publish all three before and after counts, loss behavior and remaining gaps even if a port fails. |
| E2 · Gnostic with Core | Compare catalogue output and actual operations with the baseline on the candidate pin. | [G1–G9](./v2-conformance.md#catalogue-timing), including the G8 timing case, the [command cases](./v2-conformance.md#commands-and-compatibility) and the scorecard pass. Stop on a false eviction, replay or hidden truncation. |
| F · Owners of the affected products | Choose the minimum compatible change, migration and public support claim. | Both priority outcomes have evidence, including smaller applications. Otherwise report the narrower result and keep the unproven path experimental. |

### A. Resolve the first cross-runtime mismatch

Start with `["axoloty.sensor.NodeExtra"]` and `["axoloty.sensor.Node", 42]`.
Run the current firmware response decision on a host, without a board.
Keep the failing result beside the exact-hit control. Implement the matcher
over shared borrowed readers. Preserve the 512-byte padded request. Replace
the device byte scan and hand-built interest where a shared helper fits.
Keep the CBOR build free of JSON scratch storage. Reuse the shared publication
plan to validate every generated route before committing it. Test the
two-route refusal before enabling a constrained host configuration.
Investigate [integer width](./v2-conformance.md#target-integer-width)
separately before extending parity claims to IO.

Record the release tag, commit and output sizes in both repositories.
Use the [external consumer boundary](../embedded-consumer-contract.json)
to test a candidate Core revision in firmware. A preview stays a preview.
An adopted dependency needs its own released pin and fresh evidence.

### B. Test the tracking read on its own terms

The [tracking trial](./tracking-trial.md) compares the three observations
and records the separate host-only freshness experiment.

Run the full-table trace on the 1.8.0 adapter, with 1.9.0's per-event
flag and with a bounded read. Record the exact revision of each build.
Record visibility over time, false removals,
edits, sample count, bytes retained, maximum executor time and time to
a decision. Include a peer without an identity, transient saturation, lost
final events, silent renewals, re-admission and epoch changes.

The [two indistinguishable histories](./v2-conformance.md#a-deadline-that-snapshots-alone-cannot-guarantee)
set a limit on the claim. Separate three outcomes.

1. A bounded read can answer which peers have rows now. Decide whether
   that question justifies a public API on its own.
2. A reliably responding provider can give a positive answer soon enough.
   Measure maximum time to that answer under load. Scope any success to
   those providers.
3. For a silent lease-only provider, test a
   [bounded freshness observation](./v2-conformance.md#what-to-try-if-the-stronger-test-fails)
   only after a separate decision. If neither approach meets the strict
   target, retain the fallback and report the failure. The fallback itself
   can miss a brief period with a full table. Keeping it preserves current
   behavior without promising the 55-second bound. Changing the deadline
   or permitting a false removal requires a new product decision.

### C. Find the smallest missing runtime behavior

The [paused reader trial](./scoped-reader-trial.md) records the gaps in the
original scopes. The [experimental ordered reader](./scoped-reader-trial.md#experimental-ordered-reader)
supplies commit order and recovery generations from the host executor.
Both consumers still need to test it with their own policies.

Use the [existing scopes](../API.md#scoped-requests-and-observations),
an injected clock and a paused reader. Start with W3 and L1. Attach with
`withRunning` where the example owns the runtime. Gnostic lends its existing
runtime. Keep application decoding and catalogue policy outside the runtime
executor.

- Reuse [combined selector dispatch](../../Source/Runtime/AxolotyRuntimeDefinition.swift#L323-L368)
  where possible. It cannot by itself include a silent renewal, lifecycle
  change or a separate expiry. It is package-only and counts capacity per
  selector. Bound the total separately. Do not sort independently drained
  queues by timestamp or rely on a sleep to resolve ordering.
- If an ordered observation is necessary, try a host-only experimental
  path at the executor commit, before fan-out. Include accepted zero-action
  renewals and local removals that change watched facts. Stage owned inputs
  and do bounded, serial decoding. Keep the existing processor, wire bytes,
  delivery counts and firmware storage. Report fixed costs with no watches
  and marginal cost per watch, key, queue entry and payload byte.
- Reuse request admission and retirement. A [scoped collection](../../Source/Runtime/AxolotyRuntimeScopeCalls.swift#L165-L275)
  is limited by stream capacity, at most 64 replies. A wider sweep needs a
  bounded streaming consumer or an explicit incomplete result. Preserve
  terminal status and drop counts. Verify immediate cancellation releases
  retained request state without another discovery.

If a consumer fixture suffices, keep it there. Propose a reusable workflow
only when both clients still implement the same mechanics and #1044's
dependency is met. Compare its memory, latency and application code with the
smallest working alternative.

### D. Qualify the paired observers

Make the harness fail on reused correlations, pre-fault values, one missing
observer, a stopped reader, a second boot, a late serial result masking a
timeout and a control that silently reattaches A. Use the same verdict
logic for the simulated and physical cases. Add bounded measurements for
unobserved queue peaks. Resolve [conversion failures](https://github.com/phynics/axoloty-embedded/issues/183)
before claiming complete carrier loss accounting. Keep [queue experiments](https://github.com/phynics/axoloty-embedded/issues/186)
and the [leased smoke fixture](https://github.com/phynics/axoloty-embedded/issues/156)
separate from the stock sensor result.

Judge progress **during** an outage separately from recovery **after** it.
Retain the one-second burst-report limit and frame accounting in the
[private load bench](https://github.com/phynics/axoloty-embedded/blob/11869a8/docs/recovery-load.md#L135-L165).
Preserve the [failed outage](https://github.com/phynics/axoloty-embedded/issues/107#issuecomment-8116323853)
beside the [two successful repeats](https://github.com/phynics/axoloty-embedded/issues/107#issuecomment-8116679448)
on the same image. The dashboard trial measures a different loop and cannot
explain the load-bench stall.

### E1. Test the existing calls on the released pin

Use [Gnostic `e04b645f`](https://github.com/phynics/Gnostic/blob/e04b645f317ccfa9cea34fec5b31d9ce8401b11f/Package.resolved#L5-L11)
on Core 1.8.0 for the published comparison. Record the exact branch and pin
for an integration containing the later #917 workaround too. Its local
`528fc91` report is separate from this published baseline.

For [#784](https://github.com/phynics/Gnostic/issues/784#issuecomment-7951100499),
keep the same request payloads, provider predicates and ambiguity window.
Use `collect(limit: 1)` with an answer predicate for a single selected Call
when appropriate. Test local refusal, timeout and cancellation separately
from a remote error. Preserve Gnostic's [durable admission](https://github.com/phynics/Gnostic/issues/785),
Workspace generation, identity eviction, paging and raw return envelopes.
Check time to the first usable result, streaming delivery during a sweep,
cancellation before and after admission and recovery of reply slots.
A final array returned at a deadline cannot alone replace an incremental
stream. List any missing capability against its actual call site.

### E2. Prove the reduction in application code

Run the old and new fixtures against the same scripted faults. Count **all**
application-owned helpers, including compatibility modules. Count diagnostic
pumps separately. Moving code to another application file earns no reduction.
Report retained bytes, active tasks, requests per recovery and times to first
usable evidence alongside the counts.

Build the smallest 1.x dashboard control with the same stale deadline,
reconnect behavior and late-join requirements as the candidate. The current
short-lived peer cannot establish the cost of continuous recovery. Count
newly achievable behavior separately from code that disappears.

| Path | Baseline to record | Acceptance |
| --- | --- | --- |
| Sensor | [Raw list search and encoded filter](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeMessages.swift) | Zero application byte searches or hand-built Discover route filters. Keep the device loop and value producer. |
| Dashboard | Persistent 1.x control derived from the [current observer](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/zenoh-host-peer/Sources/ZenohHostPeer/ZenohHostPeer.swift#L140-L192). Record coordination sites and active tasks. | One application reader. Zero application correlations, recovery timers, polling loops or manual stream merges. |
| Gnostic requests | [Three UUID allocations, two subscription sites, two direct request sites and three cancellation sites](https://github.com/phynics/Gnostic/blob/e04b645f317ccfa9cea34fec5b31d9ce8401b11f/Sources/GnosticCore/Compatibility/AxolotyCompatibility.swift#L1207-L1322) | Zero manual correlation, reply-waiter or cancellation sites for migrated paths. List remaining admission and payload work for each of the three paths. Any unported path stays open. |
| Gnostic catalogue | [Three-type discovery and expiry polling](https://github.com/phynics/Gnostic/blob/e04b645f317ccfa9cea34fec5b31d9ce8401b11f/Sources/GnosticCore/Services/GnosticSubscription.swift#L200-L245), 500 ms settle delay and #917's additional fallback | No application table-fullness sample, ordering sleep or timer per peer. Preserve the opted-in three-second sweep roughly every ten seconds. No missed provider loss or duplicate edits. |

### F. Adopt and roll back safely

1. Publish the failing and passing traces, pins, scripts, required limits
   and exact consumer diff. Record each missing capability separately.
   Treat any product or API proposal as a new review decision.
2. Trial behind an explicit opt-in. Shadow the same observations without
   dispatching commands twice. Compare changes before switching a reader.
   Keep one writer of the active catalogue. Give each new watch a distinct
   local lifetime and empty state. Preserve provisioned source and object IDs.
3. On false removal, stale resurrection, replay, unreported loss or budget
   failure, close the candidate, invalidate its projection and rebuild from
   fresh observations with the old adapter. Preserve durable operation IDs.
   Restore the previous verified firmware pin if the image changed.
   Rollback never resubmits in-flight commands.

For implementation changes, start with focused tests. Use the
[Core test tiers](../testing.md#the-test-categories) and
[tier selection](../../Tests/Support/test-tiers.json). Include the new
suites in the actual filters. Run `heavy make verify` on a clean committed
code change, plus `heavy make test-tier TIER=wire` for protocol work and
the `zenoh-offline` and `zenoh-live` tiers for binding and router evidence.
Keep board qualification in Embedded. Archive actual release-image results
separately. An offline replay cannot substitute for a live test.

## Version and scope decisions

The owner's decisions of 1 January 2027 replace the earlier rules in this
section. The [v2 goals](./axoloty-v2.md#decisions-in-force) list them.

- **1.x.** 1.11.0 is provisionally the last feature release. Later 1.x
  releases take fixes. Follow the [versioning policy](../versioning.md) for
  corrections, inventories, release and migration notes. Review changed
  delivery or side-effect counts even if all symbols still compile.
- **Core 2.0.** Decided. It is a breaking release with a redesigned host
  API. The earlier condition, a demonstrated break that a compatible change
  cannot solve, no longer applies. Remove a deprecated symbol only in a
  major. The policy also keeps it for at least one minor release after
  deprecation, which the seven symbols deprecated in 1.11.0 have not had.
  Core 2.0 takes a recorded exception for them, decided on 2 January 2027.
  Supply paired migration examples and the mixed-version results.
- **Independent implementation.** Done once in
  [#1386](https://github.com/phynics/axoloty/issues/1386). A separate
  implementer got the wire documents, fixtures and expected outcomes without
  the Swift processor. The missing rules are in the specification now.
  [Goal 6](./axoloty-v2.md#6-standing-qualification-and-tooling) makes the
  peer a standing check.
- **Native successor.** Decided. v2 introduces
  `axoloty/2`, which
  [goal 3](./axoloty-v2.md#3-a-native-protocol-axoloty2-and-a-stable-host-stack-on-it)
  defines. Keep [`coaty/3`](../protocol/coaty-core-3.md) sealed. The profile
  still requires zero wrong-handler calls across a two-provider restart,
  measured device costs, its own profile ADR and no silent fallback to
  [`axoloty/1`](../protocol/axoloty-1.md).
- **Migration.** Not a goal. Core 2.0 does not have to interoperate with 1.x
  peers. The [versioning policy](../versioning.md) still requires a migration
  note for each removed public symbol.
- **Transports.** Core 2.0 has one carrier, Zenoh, decided on 2 January 2027.
  MQTT and `coaty/3` leave. The goals list the
  [platforms](./axoloty-v2.md#carrier-and-platforms).

## Claims that need separate evidence

Keep [2,048-byte firmware](https://github.com/phynics/axoloty-embedded/issues/155),
[embedded MQTT](https://github.com/phynics/axoloty-embedded/issues/163)
and [Zenoh stability](https://github.com/phynics/axoloty/issues/1278)
on their existing decision paths. A fixed sensor subscription does not
exercise [prefix reuse after unsubscribe](https://github.com/phynics/axoloty-embedded/issues/175).
Check [known carrier limitations](https://github.com/phynics/axoloty/issues/1292)
against the actual versions and topology. Before a multi-site claim, repeat the
[two-network faults](../transports/zenoh.md#what-happens-when-a-link-or-a-host-fails).
Set deadlines for each local and remote pair in advance. Record longest
silence, missing and late messages and time to fresh evidence per fault.
A healthy local pair missing its deadline fails that layout even if every
link returns. Track mobile suspension, trust, silent MQTT loss and tooling
limitations in the [assessment](./v1-assessment.md#which-deployment-claims-are-still-open).
