# Migrating CoatyJS applications after Axoloty 1.2.0

[The five decisions in #1119](https://github.com/phynics/axoloty/issues/1119)
keep the sealed `coaty/3` fields and event families. A release containing
all five needs a minor version under the [versioning policy](../versioning.md)
because static external ingress adds public API. The wire corrections can
ship as fixes individually. Review the changes to delivery counts and
endpoint ownership together before a rolling upgrade. No release number
has been assigned.

## Before upgrading

1. **Refresh peer records on Advertise.** Key by source and object ID.
   Expect repeated core publications, including after a restart. A
   noncanonical object also has a double-colon topic. Axoloty delivers
   from the core copy, even if the object-type copy arrives first. At
   tracking capacity an event can arrive without creating a record.
   Disassociate explicitly when a peer may be untracked.
   [Tracking and cleanup](../wire-compatibility.md#peer-advertise-delivery-and-tracking)
2. **Make Update side effects safe to repeat.** A noncanonical Update
   needs two free dispatch slots and two free correlations. A handler
   can see two copies with different IDs. Local request echoes are
   suppressed. Complete and Return can repeat. Cancel either paired ID
   after choosing a single reply, or drain replies and drive expiry.
   [Request delivery](../API.md#request-delivery-and-migration)
3. **Change endpoint filters before upgrading publishers.** Filter
   Advertise and Deadvertise by the runtime source and read endpoint
   IDs from the payload. IoValue still uses the source endpoint ID.
   Configure a runtime identity and a will-capable transport for unclean
   disconnects. Reconnect receivers or reset transport state to clear
   old endpoint-owned records. Static publishers use the owner's
   `registryID` and the binding owns their will.
   [Lifecycle and will limits](../wire-compatibility.md#io-lifecycle-ownership-and-migration)
4. **Announce local IO endpoints before associating them.** An identity
   alone cannot establish an IO route. Observe Associate events for
   foreign pairs. Feed external values to
   `StaticRuntime.receive(externalRoute:payload:nowMS:)` with the same
   route classifier used for association. A profile value cannot reach
   an external actor. Unmatched values return `.ignored`.
   [Route matching](../wire-compatibility.md#io-association-scope-and-routing)
5. **Choose the IO decoder explicitly.** Raw actors receive nonempty
   bytes even when they start like JSON. Require a JSON decoder for
   JSON-only values. Empty values remain invalid.
   [Raw value checks](../wire-compatibility.md#bare-io-value-gate-on-coaty3-and-axoloty1)

The [native profile](../protocol/axoloty-1.md) retains ADR 0015 presence
semantics. Static typed IO registration on that profile reports
`unsupportedCapability` before mutation. The shared processor's raw
routing tests do not imply support for typed registration.

## Reproduce the comparison

Run these from the repository root. The first command runs local host and
static traces. The second exercises the live broker and pinned CoatyJS
scenarios in both directions and prepares the reference image. The last
command uses that image offline to check raw subscription and dispatch
without a broker. Live JSON delivery and offline raw dispatch are separate
pieces of evidence.

```sh
make test-one FILTER='capturedPeerAdvertise|peerAdvertiseAtCapacity|hostAndStaticPublishIdenticalAdvertiseTopics|capturedUpdateCopies|endpointWillReplay|mixedIoRoutes|hostRawVsJsonAndEmptyAdmission|staticRawVsJsonAndEmptyAdmission'
make test-tier TIER=wire NODE=wire-capture-io WIRE_OUTPUT_DIR="$PWD/.testing/parity/wire"
podman run --rm -i --network none --entrypoint node localhost/coatyswift-wire-coatyjs:2.4.0 - \
  < Tests/Support/WireCompatibility/IO/replay-raw-routes.js
```
