---
status: accepted
---

# Expose the root Zenoh product through a SwiftPM trait

This decision follows [Gnostic #763](https://github.com/phynics/Gnostic/issues/763)
and supersedes the root-product decisions in
[ADR 0007](0007-zenoh-adapter-package-boundary.md) and
[ADR 0014](0014-optional-zenoh-root-packaging-disposition.md).

## Decision

The repository root exposes the experimental `AxolotyZenoh` host library.
Consumers enable its implementation by requesting the nondefault `Zenoh`
SwiftPM trait. Builds that enable the trait use the pinned `zenoh-c` SDK and
the existing `axoloty/1` CBOR transport. Host qualification uses the root
product. The nested package keeps the portable core and embedded source
entry points. This avoids duplicate SwiftPM targets when the host tests or
example consume Axoloty.

SwiftPM 6.4 still compiles local targets during a default root build when
their incoming dependency edges are conditional. Both the dependency edges
and the implementation source are gated. The disabled target compiles without
the `zenoh-c` headers or library. Swift Build may still probe `pkg-config`
while planning the root graph. That probe does not affect the build result.

## Alternatives

An always-enabled root product makes the default root build depend on
`zenoh-c`, as shown in ADR 0014. A separate Git repository lets SwiftPM
consume the native adapter by URL and requires a second distribution
repository. The trait uses the existing repository and release tags.

## Verification

Build the root package with both the SDK and library absent. Build an external
SwiftPM consumer from the root Git URL with `traits: ["Zenoh"]` and the pinned
SDK, then exchange a channel through `zenohd`. Run the Zenoh host and
embedded gates to verify the trait and portable core entry points.
