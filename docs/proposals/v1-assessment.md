# How well does Axoloty 1.x meet its goals?

Assessment of 2026-12-27, written for the v2 specification of that day.
The [v2 goals](./axoloty-v2.md) replace that specification.
Release and issue status below refers to the [review baseline](#scope-of-the-review).

**Axoloty succeeds at sharing a bounded protocol. Applications still have to
work out what they can trust after a failure.** A host and a device can
interpret the same frame and agree on a state change. Their applications can
still disagree about which object a search found, whether it is reachable,
and what to do when messages stop.

## What counts as success

The [original promise](../../README.md#about-axoloty) is that loosely coupled
agents can collaborate in soft real time across devices and hosts. The
[accepted direction](https://github.com/phynics/axoloty/issues/1125) narrows
the protocol's job to bounded discovery, routing, and observation.
[Applications own durable facts](../adr/0012-approved-product-and-ownership-contracts.md#wire-profiles-and-object-authority),
conflict resolution, and authorization. The test is what an application can
conclude from an exchange, especially when a peer stops answering.

| Goal | Verdict | Evidence and limit |
| --- | --- | --- |
| Keep Coaty peers working | Strong for the main exchanges | [Live CoatyJS scenarios](../wire-compatibility.md) run in both directions on MQTT. [Parity decisions](https://github.com/phynics/axoloty/issues/1119) cover repeats and dual Updates. Cross-implementation IO and a silently lost Axoloty MQTT host still have [evidence gaps](../SUPPORT_MATRIX.md#transport-and-connectivity). |
| Run one protocol on hosts and small devices | Met for shared operations | [Trace parity](../../Tests/AxolotyTests/ProtocolTrace/) checks actions, rejections, and state. [CBOR-only consumers](../protocol/axoloty-1.md#cbor-only-consumers) have a smaller operation set. Update and Complete have host evidence only. The static runtime cannot register typed IO endpoints on this profile. |
| Keep resource use finite | Met locally, conditional across peers | [Frame limits](../API.md#frame-capacity-by-version) separate the 2,048-byte default and opt-in hosted frames up to 8 MiB. The [reference sensor](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/app.json) accepts 512 payload bytes and 128 route bytes. A common prefix says nothing about a peer's capacity. |
| Support decentralized, timely collaboration | Demonstrated in specific layouts | [Two Linux networks](https://github.com/phynics/axoloty/issues/1286#issuecomment-8110342606) recovered without a restart. None of 180,995 received messages was damaged or misrouted. A silent link delayed traffic within healthy networks by up to 12 seconds. The run did not account for loss per fault. |
| Make ordinary applications smaller | Partly met | [Scoped requests and typed contracts](https://github.com/phynics/axoloty/issues/1128#issuecomment-7952000493) hide host mechanics. The mixed host and device example was dropped from that ticket. [Gnostic uses Zenoh](https://github.com/phynics/Gnostic/issues/843) but its [before and after study](https://github.com/phynics/Gnostic/issues/784#issuecomment-7951100499) remains open. |

The recent releases addressed real failures. [Tests under application load](https://github.com/phynics/axoloty/issues/1260)
led to [bounded overload and loss reporting](../releases/1.5.0.md).
[Peer discovery and entry points](../releases/1.6.0.md) removed the need
for a central router in some host deployments. [Host liveliness](../adr/0024-zenoh-liveliness.md)
can end a lease early. [Core 1.8](../releases/1.8.0.md) reduced stack use
enough to unblock the firmware upgrade. The [1.9.0 notes on Core main](https://github.com/phynics/axoloty/blob/49509205/docs/releases/1.9.0.md#less-stack-on-devices)
correct the older estimates and report a further reduction. For the
sensor-sized runtime on RISC-V, the deepest direct receive chain fell
from 20,816 to 11,312 bytes. These are compiler-derived estimates.
They cannot replace stack measurements on the locked image.

## Where the application still has to guess

### Do both peers answer the same question?

Ask only for `axoloty.sensor.NodeExtra`. The [host's typed responder](../../Source/Runtime/AxolotyRuntimeRequestMatching.swift)
compares complete names. The [sensor's responder](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeMessages.swift#L156-L185)
searches the encoded list for the bytes of `axoloty.sensor.Node`. It can
send an extra Resolve. It also ignores a search by object ID alone.
This difference follows from source inspection. Both use the shared
processor, which delivers the request before the application selects an answer.

A portable matcher would remove protocol work from the application. A common
description of the supported selectors would also tell a host which searches
it can use with a particular image.

One other blind spot is target width. Host and static tests running on the
same computer share the size of Swift's `Int`. The
[Associate rate path](./v2-conformance.md#target-integer-width) predicts
different results for some UInt32 values on a 32-bit target. That needs a
target test before extending parity claims beyond the supported sensor
operations.

### Can an observer tell when it has lost track?

1. A host tracks a leased peer object. Its local and peer objects share
   [up to 256 slots](../API.md#object-limits).
2. A local Advertise takes the peer's slot under [ADR 0021](../adr/0021-untracked-objects-on-axoloty-1.md).
3. The peer loses power before it sends another frame. Nothing remains to expire.

The [1.9.0 `RuntimeEventContext.isTracked` flag](https://github.com/phynics/axoloty/issues/1371#issuecomment-8115414796)
reports tracking **when the runtime delivers the Advertise**.
The [test](../../Tests/AxolotyTests/ProtocolTrace/ObjectCapacityTraceParityTests.swift)
then sends another Advertise. [Gnostic identified the missing case](https://github.com/phynics/Gnostic/issues/917#issuecomment-8115272050)
when that message never comes. Sampling the table can miss the entire transition.

The [subsequent decision](https://github.com/phynics/axoloty/issues/1371#issuecomment-8115689280)
keeps this flag in 1.9.0 and approves a prototype for reading the current
peer rows. It defers a displacement notification. The
[catalogue timing cases](./v2-conformance.md#catalogue-timing) show what a
current row can establish and what requires other evidence.

Even with room, [expiry and Advertise arrive on separate streams](../API.md#order-expiries-and-advertisements).
[The published Gnostic adapter waits 500 ms](https://github.com/phynics/Gnostic/blob/8ec79e76/Sources/GnosticCore/Compatibility/AxolotyCompatibility.swift#L1019-L1065)
and compares timestamps. There is no upper bound on the delay between those
streams. A full [expiry stream](../../Source/Runtime/Executor/ProtocolExecutor+Presence.swift#L312-L317)
can also lose the event. [An identity expiry can race a returning object](https://github.com/phynics/Gnostic/issues/933).
Gnostic [reports a local fix](https://github.com/phynics/Gnostic/issues/933#issuecomment-8107007162).
The runtime knows the local order and could report it directly.

### What actually recovered?

The [sensor](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeSession.swift#L207-L250)
announces an unleased object and publishes a synthetic reading every two
seconds. In a separate two-board fixture with a 45-second lease the observer
expired one tracked peer after [45,003 ms in the earlier run](https://github.com/phynics/axoloty-embedded/issues/156#issuecomment-8106155745)
and [45,000 ms at `11869a8`](https://github.com/phynics/axoloty-embedded/issues/156#issuecomment-8116624725).
In the latter run a 15,170 ms reconnect gap caused no departure. The
Associate row survived expiry and the first return. A later live epoch
change removed it, as the [processor specifies](../../Packages/AxolotyProtocol/Sources/AxolotyProtocol/ProtocolProcessor.swift#L354-L396).
That establishes neither a deadline for removing the route nor a lease
on the sensor's readings.

The [sensor recovery test](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/embedded/run-sensor-node.mjs#L131-L158)
waits for the first host observer to exit before the outages begin. A new
observer discovers the sensor and reads values after each return. That proves
a late join can work. It leaves the original dashboard's recovery untested.

The [queue ticket](https://github.com/phynics/axoloty-embedded/issues/165)
still listed counting and reporting as open at review time. At `11869a8`
the Zenoh backend already
[counts each refused frame](https://github.com/phynics/axoloty-embedded/blob/11869a8/Transports/zenoh-pico/main/zenoh_pico_queue.c#L235-L245)
and the [sensor reports both queue and size losses](https://github.com/phynics/axoloty-embedded/blob/11869a8/Applications/sensor-node/main/SensorNodeMetrics.swift#L85-L90).
The [recovery validator](https://github.com/phynics/axoloty-embedded/blob/11869a8/Tests/embedded/sensor-node-validator.mjs#L102-L149)
does not check those counters. In an offline control, changing
`framesDropped` from zero to two after sample 70 in an otherwise passing
synthetic 100-cycle record left the verdict unchanged. A successful
retry can hide an earlier lost Discover in the verdict.

In the [C carrier trial](https://github.com/phynics/axoloty-embedded/blob/11869a8/docs/recovery-load.md),
all 80 confirmed drops in the 10% loss run had returned success locally.
The test did not run the Swift sensor. Host [loss counters](../API.md#messages-lost-with-the-connection)
estimate exposure on local links. They cannot say which remote consumer saw
a particular reading. A recovered connection, a new discovery response, and
a recent reading answer different questions.

The [first unforced Wi-Fi outage at firmware `11869a8`](https://github.com/phynics/axoloty-embedded/issues/107#issuecomment-8116323853)
illustrates a further distinction. The load image completed a fresh round
trip 3,068 ms after restoration. Its longest gap between burst reports was
8,086 ms against a 1,000 ms limit. Of 3,488 offers, 48 arrived, 3,424
failed locally and 16 remained unaccounted for. The run failed sustained
load despite recovering. It did not identify where the delay occurred.

[Two repeats on the same image passed](https://github.com/phynics/axoloty-embedded/issues/107#issuecomment-8116679448),
with maximum gaps of 104 and 125 ms. A separate USB failure happened before
an outage. All ten load checks now have a passing record. The first stall
remains unexplained, so these runs support recovery in this setup but
cannot establish a general one-second bound on publishing.

### Did the intended provider act?

[A Call reaches every matching provider](../API.md#typed-contracts). Choosing
the first reply from one source cannot prevent another handler from running.
A [noncanonical Update](../API.md#request-delivery-and-migration) can invoke
one handler twice. Tests need to count effects at each provider.
[Gnostic owns durable admission](https://github.com/phynics/Gnostic/issues/785)
and decides how to reconcile a missing answer. Axoloty can remove the
[correlation and cleanup code](https://github.com/phynics/Gnostic/blob/8ec79e76/Sources/GnosticCore/Compatibility/AxolotyCompatibility.swift#L1207-L1322)
without making that decision.

## Which deployment claims are still open?

- **Release evidence.** The [firmware lock](https://github.com/phynics/axoloty-embedded/blob/11869a8/axoloty-core.lock.json)
  selects Core 1.8.0. The [README at the review baseline](https://github.com/phynics/axoloty/blob/49509205/README.md)
  described the 1.0.1 certificates as current.
  Firmware [superseded both](https://github.com/phynics/axoloty-embedded/tree/11869a8/releases/revocations).
  The [preview soak](https://github.com/phynics/axoloty-embedded/issues/168#issuecomment-8101158225)
  recovered 100 times in one boot. Since the review, both sensor images
  [passed the release-image checks](https://github.com/phynics/axoloty-embedded/issues/167#issuecomment-8118814431).
  At [handoff](https://github.com/phynics/axoloty-embedded/issues/162#issuecomment-8118884512)
  the two Zenoh certificates had passed validation and awaited publication.
  The persistent dashboard trial remains open.
- **Reach and trust.** [Zenoh promotion](../adr/0027-stable-zenoh-host-product.md)
  still needs a long application run and owner acceptance.
  [1.9.0 satisfied the compatible minor release condition](https://github.com/phynics/axoloty/issues/1278).
  [Encrypted links](../adr/0025-zenoh-encryption-waits-for-devices.md)
  await a device-inclusive design. [Mobile suspension](https://github.com/phynics/axoloty/issues/1372),
  [MQTT silence](https://github.com/phynics/axoloty/issues/1373), and
  [simultaneous isolated runtimes](https://github.com/phynics/axoloty/issues/1374)
  are tests requested by [Yakamoz](https://github.com/phynics/Yakamoz/blob/main/docs/design/timeline-composition.md).
  No mobile or dual-network guarantee follows from the design.
- **Independent use.** The [native corpus](../wire-compatibility.md#axoloty1-cbor-profile)
  has independent CBOR checks. Both Swift runtime profiles share the processor.
  These checks cannot show that a second team can implement the state machine
  from the spec. [Live inspection](https://github.com/phynics/axoloty-debug/issues/3)
  and [qualified replay](https://github.com/phynics/axoloty-debug/issues/5)
  also remain open. An empty result can mean that the tool lacks support.

## Scope of the review

The comparison uses [Core 1.8.0](../releases/1.8.0.md), the consumer pin.
The review covered code and open issues in [Core](https://github.com/phynics/axoloty/issues?q=is%3Aissue+is%3Aopen)
at `20c621ab`, the 1.9.0 release preparation merged at `49509205`,
[firmware](https://github.com/phynics/axoloty-embedded/issues?q=is%3Aissue+is%3Aopen)
at `11869a8`, and [debug](https://github.com/phynics/axoloty-debug/issues?q=is%3Aissue+is%3Aopen)
at `ff65a5a`, plus the linked historical decisions and consumer reports.
Device and network measurements come from those records. The validator
control used synthetic inputs. This assessment ran no device or network trial.
