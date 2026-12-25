---
status: accepted
---

# Publish only what applications need from Zenoh

The owner accepted this decision on 2026-12-25. It concerns
[#1278](https://github.com/phynics/axoloty/issues/1278), which tracks the conditions
for a stable Zenoh product and stays open. No accepted ADR is superseded.

## Context

`AxolotyZenoh` and `AxolotyZenohCore` published more than anybody uses: storage helpers,
allocation counters, link and liveliness functions, two ways to create a binding, and
four settings that can only lower a limit. A stable product must keep each public symbol
until the next major release. Removing them later would thus cost much more.

On 2026-12-25 we checked what the two known consumers use:

- **Gnostic** uses `ZenohBinding(configuration:)` and
  `ZenohBindingConfiguration(connectEndpoints:maximumPayloadBytes:)`. One of its tests
  uses `ZenohBinding(connectEndpoints:)`.
- **Axoloty Embedded** uses the same two types in its host test peer. Its firmware
  compiles the source files of `AxolotyZenohCore` as Embedded Swift and uses the session,
  its configuration, the frame storage and the results.

## Decision

1. `AxolotyZenoh` publishes `ZenohBinding`, `ZenohBindingMode` and
   `ZenohBindingConfiguration`. A binding has one public initializer,
   `init(configuration:)`.
2. The configuration has the mode, the endpoints, the two scouting settings and
   `maximumPayloadBytes`. The other limits are always at their maximum.
3. The configuration reports an invalid setting as
   `AxolotyError.invalidConfiguration(option:reason:)`. There is no Zenoh error type.
4. `AxolotyZenohCore` publishes what the firmware uses. The rest has `package` access.
   Such a declaration must be inside `#if !hasFeature(Embedded)`, because the firmware
   compiles the files without a package name.
5. `AxolotyZenoh` imports `AxolotyZenohCore` with `internal import`. The compiler then
   refuses a public declaration that uses a type of the Core.
6. Only `AxolotyZenoh` can become a stable product. `AxolotyZenohCore` stays a part for
   firmware under the
   [embedded consumer contract](../embedded-consumer-contract.md).
7. From 1.8.0 on, the `zenoh-api-compatibility` node compares the public symbols of
   `AxolotyZenoh` with those of the last release. It is in the `zenoh-offline` tier,
   because only a build with the pinned `zenoh-c` archive has these symbols.

Zenoh stays experimental. When the conditions in #1278 hold, a later ADR changes the
list of stable products in [ADR 0012](./0012-approved-product-and-ownership-contracts.md).

## Consequences

- 1.8.0 breaks programs that use a removed symbol. The changelog has the replacements.
- An application cannot lower the key, receive or route limits. To limit the memory of
  one message, it lowers `maximumPayloadBytes`.
- Applications cannot read how much memory the queues of the binding use. The tests of
  this repository still can.
- The C façade and its contract version do not change.

## Alternatives

- **Hide the symbols with `@_spi`.** It works in every build, but consumers can still
  import them. `package` access makes that impossible.
- **Deprecate first and remove later.** The deprecation policy does not cover
  experimental products, and the removal would delay the minor release without breaking
  changes that #1278 asks for.
- **Add Zenoh to the Core inventory.** The default build would then need `zenoh-c`.
