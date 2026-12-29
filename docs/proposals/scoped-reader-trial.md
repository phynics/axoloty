# What a paused reader can recover

[Step C](./v2-plan.md#c-find-the-smallest-missing-runtime-behavior)
tests the [watch cases](./v2-conformance.md#host-observation-and-recovery)
in Core [#1382](https://github.com/phynics/axoloty/issues/1382).
The public scopes handle a bounded exchange. They cannot tell a paused
reader which side of an interruption produced a buffered value.

## Two traces that decide the question

[ScopedReaderTests](../../Tests/AxolotyTests/Runtime/ScopedReaderTests.swift)
runs both traces on a host with an injected clock. One caller owns the
runtime through `withRunning`. The other attaches to a running runtime
and checks that detaching leaves it running. These are Core tests with an
in-process transport. They use neither a device nor a Gnostic binary.

1. **W3.** Attach an Advertise reader. Submit Discover, accept a Resolve
   into the caller's decoder and pause there. Queue an Advertise, reconnect
   and open another Discover. Release the caller. The first collection can
   still report `limitReached`. The old Advertise has `isTracked == true`.
   Neither result identifies its connection. A new reader gets no initial
   rows and sees no event for a same-epoch renewal.
2. **L1.** Pause two readers with room for one and two events respectively.
   Send two announcements and stop sending. The first reader gets the old
   value before `observe` throws `overflowed`. The second receives both.
   A terminal gap that takes precedence over unread work would require
   different delivery semantics.

A current table read cannot reconstruct either queue. An executor would
need to stamp a **single ordered sequence** at commit, including interruption,
silent renewal, local displacement and removal. The sequence needs a
generation, ordinal, round, commit time and a way to report lost work before
returning buffered values. Receipt time remains separate for reading age.
Starting the request after several separate registrations leaves a window
between those registrations. No public operation attaches that whole set
atomically.

## Results by case

The [scope tests](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeScopeTests.swift)
and [link tests](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeLinkTests.swift)
exercise the existing runtime. The [reference projection](../../Tests/AxolotyTests/Runtime/ReaderProjectionTests.swift)
uses stamps supplied by a script. A reference result only checks what
a consumer could do **if** it received those facts.

| Case | Observation and limit |
| --- | --- |
| W1 | Attach before Discover. Answer before the collection returns, in both orders relative to Advertise. Two sources share one ID. A second answer from the first source replaces its reply. Resolve carries no tracking assertion. The submission boundary inside `collect` is private. |
| W2 | Expiry and return at one tick have no shared ordinal. In the reference, an old revision cannot expire the new entry, including at clock wrap. A later withdrawal still removes it. |
| W3 | The queued results above cannot establish freshness after reconnect. |
| W4 | An end before the first Advertise creates no entry. In the reference, withdrawal or replacement blocks an old answer for that key until a new round. A sibling can still answer. Public queues lack a common cut for that decision. |
| W5 | A reading from time 0 is stale at 8,000 ms with a 6,000 ms horizon. The reference rejects wrong keys and malformed readings. A valid Resolve does not refresh the reading. Extended time prevents a stale reading from becoming fresh after wrap. |
| W6 | A 4,999 ms commit qualifies before a 5,000 ms deadline even if decoding finishes late. A reset during decoding invalidates it. Commits at 5,000 and 5,001 miss. Public context lacks the executor commit time. |
| W7 | The reference starts at 0, 5,000 and 10,000 ms. It reports exhaustion once. A return at 14,999 or 15,001 starts one new episode at 15,000 or 15,001 respectively. This is application policy. |
| W8 | The version 1 projection succeeds. The version 9 projection fails. Both original replies survive with their source and unknown field. Decoding and the choice of authority stay with the application. |
| L1 | The public failure is above. The reference rejects an entire batch at the key, byte, work or unread change limit, discards queued work and returns one gap then end. |
| L2 | With one shared reservation, the older observer keeps the 100-byte value. The newer one overflows despite free local space. A stalled collector counts dropped replies. [Running ingress overflow](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeBurstTests.swift) fails the runtime. |
| L3 | Cancellation clears the correlation and the scope. On a link-reporting transport the 2-byte Discover and its answer cache can remain until another Discover, repetition or shutdown. A pending repetition prunes the cancelled request before sending. Stop, close and terminal failure clean up. Transport loss ends the collection but leaves the runtime reconnecting with its repetition timer and payload. Racing the last reply against each exit produces one outcome. Only an accepted last answer can complete the collection. |
| L4 | After 257 distinct objects, repeating the same Discover can deliver object 257 again. A consumer can deduplicate it. A 64-reply collection cannot certify a complete sweep. One source's reading cannot refresh another. |
| L5 | A wrong-type answer occupies the repeat cache. The valid same-key answer after a link change is suppressed. A new correlation succeeds. Three physical sends cover two attempts. |

The [retry test](../../Tests/AxolotyTests/Runtime/AxolotyRuntimeReconnectPolicyTests.swift)
checks that stopping during a retry wait or connection attempt releases
the timer. The [repeat cache](../../Source/Runtime/Executor/ProtocolExecutor+Links.swift)
also holds state after cancellation when no link appears. A test reads its
retained payload length directly on the executor. That inspection is an
oracle for cleanup only. An application cannot do it through the public API.

## Cost and scope

The public trial uses one observation body and one concurrent collector.
The test stalls that caller on a separate queue. The reference has one
serial coordinator per reader and one caller-driven clock. No task starts
per key or event. It adds no storage to an idle runtime.

The hosted budget counts one 100-byte allocation and one 100-byte scope
reservation for the surviving reader. Those counters describe the same
bytes. Each additional reader would need a separate logical reservation.

In a Linux debug run the two-source exchange retained 511 encoded bytes.
It took 91.7 ms with the first answer first and 105.6 ms with Advertise
first. The timer includes request submission, the test transport, the
publication barrier and draining the replies. It excludes attachment.
These are individual observations on a shared host.

The scripted coordinator occupies 104 bytes inline. Each key uses 32
bytes, its entry 56 and each unread batch header 16. An unread batch
also holds an array of keys. Count retained reply bytes separately.
These strides exclude dictionary buckets, array capacity and allocator
overhead. The script supplies commit facts synchronously, so it cannot
measure the latency or memory cost of a future runtime producer.

Run the focused tests from the repository root with the pinned image.

```sh
heavy make test-one FILTER='scopedReader|ReaderProjectionTests|scopeDroppedReplies|burstAtIngressLimit|scopeTerminalPaths|scopeLateTimer|reconnectStopDuringRetry'
```

This trial leaves the public scopes, the processor and the wire unchanged.
The decision on a reusable reader remains with
[#1044](https://github.com/phynics/axoloty/issues/1044).
