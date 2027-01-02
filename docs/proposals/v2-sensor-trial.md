# Can the original dashboard recover?

[Embedded #204](https://github.com/phynics/axoloty-embedded/issues/204)
tracks this trial for [v2 goal 6](./axoloty-v2.md#6-standing-qualification-and-tooling). This document defines how to run
and judge it. Keep the existing firmware runtime, recovery and largest-frame
release checks. Run this trial under a separate name.

The current [runner](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/embedded/run-sensor-node.mjs#L114-L158)
exits the first host and starts fresh observers. A persistent observer
tests recovery. A fresh one tests whether the sensor can serve a late joiner
under the same conditions. They must succeed independently.

## Configuration

Use an isolated trusted network, one Linux host, one router and one
ESP32-C6 running `sensor-node`. Record the selected versions and image.
Use the [firmware identities](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeMessages.swift#L9-L40).
UUIDs below share the prefix `32400000-0000-4000-8000-`.

| Setting | Trial value |
| --- | --- |
| Wire and namespace | `axoloty/1` CBOR over Zenoh in `axoloty-embedded`. Both directions allow 512 payload bytes and 128 route bytes. |
| Device | Source `000000000101`, object `000000000102`, core type `CoatyObject`, type `axoloty.sensor.Node`. Unleased. |
| Device work | [`StaticRuntime<2, 512>`](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeApplication.swift#L15-L18). Two object slots and two action slots. Both Advertise publications fit one batch. No outbound request. One Discover subscription and four receive slots. |
| Host A and B | Source suffixes `000000000003` and `000000000005`. Use the [builder without identity metadata](../../Source/Runtime/AxolotyRuntimeDefinition.swift#L153-L171) to avoid announcing test clients. A persists. Every B uses a fresh runtime. |
| Per host | Two object slots, two pending correlations, ingress 8, dispatch 8, stream 8 and four registered event streams available. Presence disabled. Set the binding and processor to 512, ingress topics to 128 and preflight outbound routes. |
| Per watch | One type, one source and object pair, one Channel, one active request, eight unread changes and 8,192 bytes of variable storage. Reserve fixed metadata separately and report its size. |
| Sensor data | One `object` on `sensor-readings` every two seconds. Require the expected source, object ID and types, a nonnegative integral sequence fitting UInt32 and `value == sequence % 100` for this synthetic source. |

Keep all watch state on the host. The firmware separately has an
[8,192-byte application-state limit](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/app.json).
The device validates a borrowed Discover, retains the correlation before
reusing the receive buffer and drains the Resolve batch before accepting
another operation.

On the device's monotonic clock, measure intervals between consecutive
poll entries in the same serving session. Include any time blocked in a
carrier call. Propose a one-second ceiling in the healthy baseline and
after recovery until the next cut. Report maxima during faults, time from
last poll to session exit, and reconnect periods separately. Record the
interval boundaries and any alignment uncertainty. The existing per-send
duration counters and idle delay cannot establish the poll maximum.

Use fresh correlations across **both** hosts, including after process
restart. The [existing peer](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/zenoh-host-peer/Sources/ZenohHostPeer/ZenohHostPeer.swift#L29-L47)
uses a fixed ID. A Resolve route has no requester ID. Reusing a correlation
could let one response pass both observers. Check the captured request IDs
even when there is no answer.

## Recovery policy

Start the runtime with reconnect enabled and keep draining the same watch.
Begin discovery immediately, without first waiting for an Advertise.
Observe the primary announcement, a matching answer and valid readings in
any order. Treat the first observation as complete only when the watch has
an answer and three increasing readings. Require the initial announcement
in the controlled startup where A is listening before the sensor boots.

- Service host timers at least once per second, including during recovery.
  Use six seconds for the reading deadline and 45 seconds for the lifetime
  of a provisional answer or an unleased announcement. Neither horizon
  is a protocol lease. An expired answer prompts discovery.
- Use five-second rounds, a five-second minimum between starts and at most
  20 attempts per episode including the first. Stop on one matching answer.
  Coalesce triggers and skip work while the runtime cannot send. One failed
  five-second attempt cannot consume the whole recovery window.
- After an overdue first reading or a stale interval, the first **fresh**
  matching reading requires a round started after that reading. Remember
  this once even if an older round is still open. A new answer to that older
  round cannot satisfy it. Determine whether the first reading is overdue
  at its commit, even if the scheduled deadline check has yet to run.
  Do not replenish the budget on each reading.
  This covers a Wi-Fi cut with no host link event and a suppressed duplicate
  Advertise. Exercise recovery after exhaustion explicitly in a fake-clock
  test.

These numbers are proposed fixture inputs. Measure the physical publications
separately from watch attempts and same-ID link repetitions.

### Example of one recovery

Times are seconds on the host. Assume immediate application of each change.

| Time | What A observes | What counts |
| --- | --- | --- |
| 0 | Reading 40 | Fresh. Start the six-second clock. |
| 1 | The connection is interrupted | The previous reading is still young. Continuity is uncertain. |
| 6 | No reading | Report stale once, even while reconnecting. |
| 11 | Router returns. A issues a new Discover. B starts. | Start the shared deadline at 11. |
| 11.2 | A's first matching Resolve | The sensor answered. Reading 40 is still stale. |
| 12, 14, 16 | Fresh, independently verified readings 41, 42 and 43 | Reading 41 triggers confirmation. The minimum start interval permits it at 16. |
| 16.2 | A receives the answer to the round started at 16 | A qualifies. The cycle still needs B's own matching answer and three fresh readings by the deadline. |

## Fault schedule

Use the host's monotonic clock across the runner and observers. Align
binding times to that clock, including wrap. Keep serial timestamps in
their own domain and stamp their arrival on the host. Drain both observers
and serial concurrently. Replace the current 180-second whole-peer timeout
for A with a finite run watchdog, for example six hours. Enforce each
cycle's own deadline.

1. Start A, register the watch, boot the sensor and record the initial
   exchange. Save the device boot marker, process, runtime and watch IDs.
2. Capture a metrics sample, record the stop request and verify the router
   is down. Hold it down for ten seconds. Require at least seven seconds
   of continuous reading silence.
   Let `r` be A's last valid receipt before that silence. Require exactly
   one stale transition between `r + 6 s` and `r + 7 s` inclusive. Record
   any interruption separately. A silent fault may yield no link notice.
3. Restart the router. Hold forwarding closed until the start command
   returns successfully. Record that return as `t0` and release forwarding
   immediately. Include any release delay in the budget. Launch B at `t0`.
   If traffic could flow before the recorded boundary, record an invalid
   run and start a new series. The watch receives no signal from the harness.
4. In **one** interval `[t0, t0 + 90 s)` require each observer to admit
   its own new Discover, receive and apply a matching Resolve, and receive
   and apply at least three readings with strictly increasing sequences.
   Both receipt and application must be inside the interval. Every reading
   must be fresh when applied. On A the qualifying round must start **after**
   the first fresh reading following stale, even if an earlier round got an
   answer. B may see either order only if its first fresh reading commits
   before its six-second deadline from attachment. Otherwise B also needs
   a successful round started after that reading. Compare ordinals on a
   clock tie. Require advancement beyond A's pre-fault sequence in a
   continuous boot. Record any gaps. Count no duplicates.
   Require the qualifying exchange to occur in one recovery generation.
   After a new interruption or stale interval, discard partial progress
   and require a fresh round and three readings within the original window.
   From the first qualifying reading through completion, the latest
   advancing reading must stay under six seconds old. Check receipt times
   as well as stale transitions so a late timer cannot hide a gap.
5. Close B after both qualify. A must continue receiving advancing readings
   with no new interruption or six-second gap through `t0 + 120 s`.
   Collect the post-recovery firmware metrics and settle test-owned
   resources by that time. This extra time cannot extend the 90 seconds
   for observations.
   Repeat for 100 consecutive router outages on one sensor boot and one A
   watch. No manual reattachment, injected rediscovery or discarded failed
   cycles.

Run two additional isolated faults with A still observing. Cut device Wi-Fi
for 90 seconds, then restore it. Separately hold the sensor powered off
for ten seconds and boot with the same IDs. Use the host timestamp of
network restoration or power restoration as `t0`. Require the stale
transition and repeat the two-observer 90-second check. Verify the reboot
independently on serial and compare sequences within the new boot.

### Prove which readings count

An unseen pre-fault reading can wait in a native queue until after
`t0`. Its binding timestamp and higher sequence can both look fresh.
Require an independent record of the post-restoration publications matched
to the received values and session, or a verified barrier that excludes
old buffered traffic end to end without replacing A. Record session and
boot provenance when sequences repeat. A serial boot marker alone cannot
date an individual Channel. If attribution remains ambiguous, the cycle
cannot pass.

### Check the verdict before the board run

Begin with a synthetic 100-cycle pass. Change one input at a time and
check that the runner points to the first affected observer and cycle.

| Control | Required verdict |
| --- | --- |
| A goes stale at 6,000 or 7,000 ms from its last receipt | Pass either boundary. Fail at 5,999 or 7,001 ms, or on a missing or duplicate transition. |
| B's first fresh reading commits 5,999 or 6,000 ms after attachment | An earlier round suffices only at 5,999. At 6,000 require another round after the reading. |
| Both hosts use one correlation, or A reuses an ID from an earlier cycle | Fail even if each host reports a valid answer. |
| A qualifying sample includes a pre-fault publication, the reader stalls past the deadline, or a new runtime replaces A | Fail. A subsequent success cannot repair the series. |
| A gap of six seconds separates counted readings, or A stops receiving at 90 seconds | Fail the proposed sample or the continued-service check respectively. |
| Apply the final answer exactly at 90 seconds, then receive a good serial record | Fail the observer deadline. |
| Median free heap loss is 1,024 or 1,025 bytes | Pass only the lower loss. Separately fail a single sample below either resource floor. |
| Two dropped frames share one queue report, then a retry succeeds | Report two losses alongside recovery. Missing or saturated counters cannot establish a loss count. |

## Evidence and verdict

Record these fields in the engineering run, independently of release records.

| Scope | Required evidence |
| --- | --- |
| Run | Board and revision, reset evidence, firmware commit, image digest and build flags, Core pin on each side, profile, SDK, carrier and router versions, network layout, configured limits and clock origins. |
| Cycle | Fault and index, verified down interval, command start and return, `t0`, forwarding release, boot count, serial milestones and metrics, cycle outcome and first miss. |
| Observer | Source, runtime, watch, transport epoch and recovery generation, every attempt ID, admission and start ordinal, repeat count, completion and drops, last pre-fault receipt, uncertainty or no signal, stale time, first and qualifying answers, all three readings with provenance, receipt, commit and apply times. |
| Limits | Peaks for queues, keys, pending work and bytes, post-cycle occupancy, poll gaps, firmware publish failures, oversize and drop counts, free heap and stack. Mark an unavailable measurement explicitly. |

Report individual failures and the worst cycle for each observer. For each
fault report missing, duplicate and out-of-order sequences, rejected frames
and unaccounted traffic. Compare attempted sends, observed transport frames
and accepted readings separately. [Device counters](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeSession.swift#L229-L250)
advance before publication. Without a sender record or capture the cause of
a gap can remain unknown.

Take deltas of [`framesDropped` and `framesOversized`](https://github.com/phynics/axoloty-embedded/blob/11869a8/docs/zenoh-embedded.md#L167-L188)
between the last pre-cut sample and the last sample before cycle end.
Report each boot's totals through its final sample. Mark any unobserved
tail and split at the intentional reboot. If either counter is missing,
decreases or saturates within a boot, mark the count unknown.
The [largest-frame check](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/embedded/frame-probe.mjs#L142-L155)
deliberately sends two oversized frames. This trial sends none, so any
oversize refusal fails it. A counted full-queue drop may coexist with a
successful recovery. It rules out a lossless result. A counter alone cannot
identify which observer's request was lost.

Pass only with 100 of 100 router cycles, both extra faults, every timing
and resource bound and no hidden observer gaps or runtime replacement.
Require the [profile](https://github.com/phynics/axoloty-embedded/blob/11869a8/Profiles/esp32c6-sensor-node-zenoh/profile.json)
ceilings of 814,080 image bytes, 642,048 flash text bytes, 153,600 static
RAM bytes and 38,912 DRAM BSS bytes, at least 246,784 free heap bytes and
6,144 remaining stack bytes. Check the floors across **every** sample.

For each router cut require a session end, re-announcement and at least
two subsequent metrics samples before the fixed cycle end. Use the last
such `freeHeap` value, following the
[existing validator](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/embedded/sensor-node-validator.mjs#L237-L268).
Preserve the
[heap check](https://github.com/phynics/axoloty-embedded/blob/11869a8/docs/resource-budgets.md)
using post-recovery samples. The median for cycles 1–10 may exceed the
median for 91–100 by at most 1,024 bytes.

A missing required measurement leaves the corresponding claim unqualified.
The [normal-traffic probe](https://github.com/phynics/axoloty-embedded/issues/186#issuecomment-8103492112)
sampled a queue depth of one. Concurrent draining can hide a higher peak.
Record a high-water mark at admission, report how in-flight reservations
are counted and disclose the instrumentation cost and any image change.
Report a preview separately from an exact release build.
A result for this unleased sensor establishes no lease, multi-site or mobile
suspension guarantee.
