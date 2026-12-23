# ``Axoloty``

Axoloty is a Swift implementation of the Coaty Core 3 wire profile. The public
host runtime definition is immutable after configuration, and the portable
protocol processor is shared with the fixed-storage static runtime.

## Overview

Configure a ``RuntimeBuilder`` and finish it into a ``RuntimeDefinition``, then
start one ``AxolotyRuntime`` with an ``AxolotyRuntimeTransport``. The
`AxolotyMQTT` product supplies `MQTTBinding`, the default and validated
transport. Transport bytes are
copied at the transport boundary, processed by `AxolotyProtocol`, and exposed
as owned ``RuntimeEventValue`` values. The host runtime owns lifecycle and
concurrency; protocol semantics remain in the shared processor.

The static profile uses `AxolotyStaticRuntime` with fixed inline storage. It is
suitable for embedded builds and does not depend on actors, Foundation, MQTT,
or dynamic protocol state.

Host failures are represented by ``AxolotyError`` at the public boundary.
Runtime health is available through ``RuntimeState`` and bounded
``RuntimeDiagnostics`` snapshots and streams.

For a compiling introduction, see <doc:GettingStarted>.

## Topics

### Runtime

- ``RuntimeDefinition``
- ``RuntimeBuilder``
- ``AxolotyRuntime``
- ``RuntimeState``
- ``RuntimeEventValue``
- ``RuntimeDiagnostics``
- ``RuntimeReconnectPolicy``
- ``RuntimeHostedLimits``

### Scoped requests and observation

- ``RuntimeScopedRequest``
- ``RuntimeCollectedReplies``
- ``RuntimeCollectionCompletion``
- ``RuntimeObservationSources``
- ``RuntimeObservationOverflow``

### Typed contracts

- ``RuntimeValueCodec``
- ``RuntimeCallContract``
- ``RuntimeCallInvocation``
- ``RuntimeCallReply``
- ``RuntimeDiscoveryInvocation``
- ``RuntimeQueryInvocation``
- ``RuntimeObjectContract``
- ``RuntimeChannelContract``
- ``RuntimeChannelValue``
- ``RuntimeDeparture``
- ``RuntimeTypedPublication``
- ``RuntimeTypedEvent``
- ``RuntimeTypedEventStream``

### Transport

- ``AxolotyRuntimeTransport``
- ``RuntimeInboundFrame``
- ``RuntimeTransportEffect``

### Errors

- ``AxolotyError``
- ``RuntimeAdmissionError``
- ``RuntimePublicationError``
- ``RuntimeRequestError``
- ``RuntimeObservationError``
- ``RuntimeTypedEventFailure``

### Articles

- <doc:GettingStarted>
- [Logging](Logging.md)
