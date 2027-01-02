---
status: proposed
---

# Make AxolotyZenoh the seventh stable product

The owner decides whether to promote `AxolotyZenoh`. Promotion requires all
five conditions in [#1278](https://github.com/phynics/axoloty/issues/1278).
This draft leaves the product experimental.

## Context

Gnostic uses Zenoh as its main transport. Firmware uses different interfaces.
[ADR 0026](0026-smaller-zenoh-api.md) separated them in 1.8.0. An application
should be able to update Axoloty without rewriting its Zenoh configuration.

### Conditions on 2027-01-02

| Condition | Evidence and state |
|---|---|
| A real application passes a long run on Zenoh | Open. Gnostic uses Zenoh as its main transport. The long run is outstanding. |
| Fault tests pass, including the report of possible loss | Met on Linux x86_64. See the [host run](../dependencies/zenoh.md#zenoh-fault-tests-for-1278). Both Zenoh tiers also pass natively on macOS 27 for 1.11.1. |
| One `zenoh-c` update preserves the Swift API | Met. [#1348](https://github.com/phynics/axoloty/pull/1348) moved from 1.10.0 to 1.10.2 without a public API change. |
| One minor release preserves the trimmed API | Met. 1.9.0, 1.10.0 and 1.11.0 kept the inventory of 1.8.0. The changes proposed below would break it once more; see [What the freeze should not include](#what-the-freeze-should-not-include). |
| Trim the public API and replace the stable product list | Partial. The trim shipped in 1.8.0. This ADR proposes a second, smaller trim and still awaits acceptance. |

### What applications use on 2027-01-02

The inventory of 1.8.0 has 32 symbols. Three consumers exist. Each uses the same two
calls and nothing else of the product:

| Consumer | Use |
|---|---|
| Gnostic (`main`, `aecf64b`) | `ZenohBinding(configuration:)` and `ZenohBindingConfiguration(connectEndpoints:maximumPayloadBytes:)`, in one production file and two test files |
| Axoloty Embedded host test peer (`main`, `a15dabe`) | `ZenohBinding(configuration:)` and `ZenohBindingConfiguration(connectEndpoints:)` |
| The examples and tests of this repository | The same two, plus `mode`, `listenEndpoints` and the scouting settings for peer and router layouts |

No consumer names `ZenohBindingMode` in a `switch`, reads a stored property of the
configuration, reads one of its four constants, or calls a method of `ZenohBinding`.
The runtime calls those methods through `AxolotyRuntimeTransport`.

## Proposed decision

On acceptance, supersede the six-product limit and the exclusion of
`AxolotyZenoh` in [ADR 0012, Stable products](0012-approved-product-and-ownership-contracts.md#stable-products).
Keep the six existing products and their responsibilities. Add `AxolotyZenoh`
as the host transport adapter for `axoloty/1` CBOR. Repository ownership,
wire versioning and all other exclusions stay in force.

Apply the [versioning and deprecation policy](../versioning.md) from the
first release that adopts this decision. Cover the normal Swift import of
`AxolotyZenoh` with the [Zenoh trait](0018-opt-in-root-zenoh-product.md).
This includes `ZenohBinding`, `ZenohBindingMode`, `ZenohBindingConfiguration`,
their public members, defaults, conformances and documented behavior in
client, peer and router modes, after the changes in
[What the freeze should not include](#what-the-freeze-should-not-include). Keep the [symbol inventory](../api/zenoh-public-symbols.json)
and release comparison in `zenoh-offline`. Review behavior separately.
After promotion, minor releases must preserve the API. Patch releases may
only fix bugs under the versioning policy.
The default build must still work without the SDK.

SPI, the native ABI and the C façade are outside this Swift promise.
`AxolotyZenohCore` stays experimental for firmware under the
[embedded consumer contract](../embedded-consumer-contract.md).
Host results do not qualify devices or extend the [support matrix](../SUPPORT_MATRIX.md).

## What the freeze should not include

A stable product keeps each public symbol until the next major release. Four parts
of the 1.8.0 inventory cost more to keep than any consumer gains from them. Each
item is a separate decision of the owner. None is implemented.

1. **Make `ZenohBindingMode` a struct with `client`, `peer` and `router` as static
   members.** A frozen enum promises that no mode is ever added, because a new case
   breaks every exhaustive `switch` in an application. A call such as `mode: .peer`
   compiles unchanged. A `switch` over the mode needs a `default`; no consumer has one.
2. **Withdraw the four public constants** `defaultPayloadCapacity`,
   `maximumHostedPayloadBytes`, `maximumExternalRouteCapacity` and
   `maximumEndpointCount`. They turn limits of the current native library into
   values that an application can compile against. The documentation of the
   initializer and the text of `AxolotyError.invalidConfiguration` keep the numbers.
   The promise then has two rules: a limit is never lowered within a major version,
   and the default of `maximumPayloadBytes` stays 2,048 bytes. Nobody reads the
   constants outside this repository.
3. **Keep the endpoints as Zenoh endpoint strings, and add settings only as
   parameters with a default.** A typed endpoint would need a second type for each
   future link kind. The Zenoh syntax already carries parameters. A new setting,
   for example for authenticated links under
   [ADR 0025](0025-zenoh-encryption-waits-for-devices.md), becomes one more
   parameter of the initializer with a default, and the old initializer stays as an
   overload, so that the symbol comparison sees an addition.
4. **Promise the methods of `ZenohBinding` only as its conformance to
   `AxolotyRuntimeTransport`.** They must be public, because the protocol is. The
   product promises how a runtime behaves over the binding. It does not promise a
   result to an application that calls `start`, `perform`, `classifyRoute` or a
   handler setter itself. `docs/API.md` and the DocC of the class say so.

Items 1 and 2 remove or change public symbols. `AxolotyZenoh` is experimental, so
the versioning policy allows this in a minor release with a changelog entry, but
two owner decisions stand against it as they are written:

- 1.11.0 is provisionally the last feature release of 1.x. Items 1 and 2 need a
  1.12.0, or they wait for 2.0.
- Condition 4 asks for one minor release without a breaking change. A second trim
  makes the release after it the one that counts.

The alternative is to accept items 3 and 4 only, which change no symbol, and to
freeze the inventory of 1.8.0 as it is. The cost is the enum and the four constants
for the life of 1.x.

## Consequences

### Cost of freezing the API

This proposal identifies four risks in the 1.8.0 inventory. The section above
proposes an answer to each.

- A new mode can break exhaustive switches over `ZenohBindingMode`.
- The configuration initializer takes string arrays, optional defaults and
  scouting flags. A future authenticated endpoint type needs a compatible
  way to keep existing calls and their defaults. The initializer also commits
  to throwing `AxolotyError`.
- Applications can size buffers and validate layouts against the four public
  constants. Lowering the 8 MiB ceiling, four endpoints per list or six
  external routes can break them. Changing the 2,048-byte default can change
  memory use. A symbol comparison cannot see these values.
- `ZenohBinding` exposes the transport methods directly. Changes to callback
  signatures, route classification or recovery affect direct callers too.

### Native updates

Follow the [pin policy](../dependencies/zenoh.md#version-matrix). Check once
per minor release. The owner decides each update. Move Zenoh, `zenoh-c` and
`zenoh-pico` together and coordinate with the embedded repository.
The binding relies on an unstable native connection listener to count possible
loss. If it changes, adapt behind the façade and rerun both Zenoh tiers,
including the loss checks. If the Swift contract cannot be preserved, keep
the current pin or plan a major release with migration notes. Deprecate in
source and keep deprecated symbols for at least one minor release before
removal. The existing urgent security exception still applies.

### Remaining limits

The [Zenoh bug list](https://github.com/phynics/axoloty/issues/1292) records
these risks for the 1.10.2 pin.

- A blocked send can damage content (2880). Peer reconnects can misroute
  samples (2882). The checksum covers key and payload. Older senders can
  omit it. A successful send does not confirm delivery.
- Mutual dialing can leave one direction silent (2806). Dial from one side
  only. A quick router return can lose subscriptions (2874). A silent loss
  can delay healthy traffic (2718). Keep to [two entry points](0022-zenoh-without-a-central-router.md)
  at most. [Real network qualification](https://github.com/phynics/axoloty/issues/1286)
  remains separate.
- Liveliness queries can miss tokens (2958, 2969). The runtime uses
  [token changes and leases](0024-zenoh-liveliness.md).
- Use trusted networks. The pin lacks the TLS fix (2910) and can still
  trust public roots alongside private ones (2711). Certificate replacement,
  expiry and QUIC IPv6 literals also have limits. [ADR 0025](0025-zenoh-encryption-waits-for-devices.md)
  defers encrypted links until devices can participate.

## Alternatives

- **Keep the host binding experimental.** Future changes to endpoints would
  be easier. Applications could still need source changes at each minor release.
- **Freeze both products.** This would also commit to the session, frame
  storage and poll results that firmware uses. Host applications need none
  of these to configure the transport.
