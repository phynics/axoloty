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

### Conditions on 2026-12-27

| Condition | Evidence and state |
|---|---|
| A real application passes a long run on Zenoh | Open. [Gnostic #936](https://github.com/phynics/Gnostic/issues/936) moved Gnostic to 1.8.0. The long run is outstanding. |
| Fault tests pass, including the report of possible loss | Met on Linux x86_64 at `a6296c32`. See the [host run](../dependencies/zenoh.md#zenoh-fault-tests-for-1278). |
| One `zenoh-c` update preserves the Swift API | Met. [#1348](https://github.com/phynics/axoloty/pull/1348) moved from 1.10.0 to 1.10.2 without a public API change. |
| One minor release preserves the trimmed API | Open. 1.8.0 removed symbols. 1.9.0 could qualify once released. A comparison on a branch cannot meet this condition. |
| Trim the public API and replace the stable product list | Partial. The trim shipped in 1.8.0. This ADR still awaits acceptance. |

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
client, peer and router modes. Keep the [symbol inventory](../api/zenoh-public-symbols.json)
and release comparison in `zenoh-offline`. Review behavior separately.
After promotion, minor releases must preserve the API. Patch releases may
only fix bugs under the versioning policy.
The default build must still work without the SDK.

SPI, the native ABI and the C façade are outside this Swift promise.
`AxolotyZenohCore` stays experimental for firmware under the
[embedded consumer contract](../embedded-consumer-contract.md).
Host results do not qualify devices or extend the [support matrix](../SUPPORT_MATRIX.md).

## Consequences

### Cost of freezing the API

This proposal identifies four risks in the 1.8.0 inventory.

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
