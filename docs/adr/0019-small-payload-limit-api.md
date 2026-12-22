---
status: accepted
---

# Freeze a small payload limit API

The owner accepted this decision on 2026-12-22, before release 1.3.0. It
supersedes parts of [ADR 0017](0017-configurable-payload-limits.md): the public
shape of hosted admission, the capacity diagnostics and the status of the
framed static runtime. The frame limits, memory budgets, traffic isolation and
transport qualification in ADR 0017 stay in force.

## Context

The work under ADR 0017 added public settings for retained frames and bytes,
public usage counters, a second transport protocol and a second static runtime.
None of them has shipped in a release. Public API in a frozen product stays
until the next major release, so 1.3.0 would freeze all of it.

Applications need one of these settings: the payload limit. In this repository
only tests and qualification runs use the others. No firmware product uses the
framed static runtime yet.

## Decision

### Host runtime

- `RuntimeHostedLimits(maximumPayloadBytes:)` is the only public setting. It
  accepts 1 byte to 8 MiB. `RuntimeCapacities(hosted:base:)` applies it.
- The runtime still bounds retained frames and bytes: 64 frames and 128 MiB for
  each direction. These settings and their usage counters have `package`
  access.
- An application sees a refusal by a budget as `capacityExceeded` in the
  receipt or in the admission error. The saturation counters and diagnostics
  that 1.2.0 already had stay public.
- `AxolotyRuntimeTransport.maximumPayloadBytes` declares the limit of a
  transport. Its default is 2,048 bytes. It replaces the separate
  `RuntimeHostedTransport` protocol.

### Portable packages

- `WireCodec(profile:maximumPayloadBytes:)` sets the frame limit for a codec.
- `WireValueReader(_:maximumPayloadBytes:)` stays public because a value codec
  needs it to read a nested value above 2,048 bytes.
- The other new overloads with a payload limit, the owned field initializers
  that take a codec, and the codec reader with caller-owned scratch are
  `@_spi(AxolotyRuntimeAdapter)`.

### Static runtime

`StaticFramedRuntime` and `StaticFramedRuntimeDefinition` are
`@_spi(AxolotyExperimental)`. They are not part of the frozen API and may change
or go away in any release. `StaticRuntime` does not change.

## Alternatives

- **Release everything.** Each setting would stay until 2.0 without a known
  user.
- **Remove the budgets.** 64 queued messages of 8 MiB could then hold 512 MiB in
  one queue.
- **Remove `StaticFramedRuntime`.** The firmware request in
  [axoloty-embedded#154](https://github.com/phynics/axoloty-embedded/issues/154)
  is still open, and the type has test and layout evidence.

## Consequences

- An application cannot lower the memory budget. Making the setting public later
  is an additive change.
- Firmware that tries the framed runtime imports it with
  `@_spi(AxolotyExperimental) import AxolotyStaticRuntime`.
- When a firmware product qualifies the framed runtime, a new decision can make
  it public.
