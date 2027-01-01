# Superseded decisions

An accepted ADR is not rewritten. This table lists the ADRs that a later ADR
replaces in part. The rest of each ADR stays in force.

| ADR | Superseded part | Current decision |
|---|---|---|
| [0005](0005-portable-object-model-boundary.md) | The 512-byte payload bound of the object aliases | [0016](0016-object-aliases-follow-wire-payload-bound.md) |
| [0006](0006-zenoh-host-dependency-packaging.md) | The supported Zenoh hosts | [0010](0010-zenoh-supported-host-matrix.md) |
| [0007](0007-zenoh-adapter-package-boundary.md), [0014](0014-optional-zenoh-root-packaging-disposition.md) | No Zenoh product in the root package | [0018](0018-opt-in-root-zenoh-product.md) |
| [0008](0008-axoloty-1-cbor-extension-profile.md) | The choice of wire profile for Zenoh | [0009](0009-zenoh-carries-only-axoloty-1.md) |
| [0015](0015-axoloty-1-soft-state-presence.md) | A local Advertise replaces a peer only while presence is suspended | [0021](0021-untracked-objects-on-axoloty-1.md) |
| [0021](0021-untracked-objects-on-axoloty-1.md) | A host runtime does not report the expiry of an untracked object | [0028](0028-host-keeps-leases-of-untracked-objects.md) |
| [0017](0017-configurable-payload-limits.md) | The public hosted admission API, its capacity diagnostics and the status of `StaticFramedRuntime` | [0019](0019-small-payload-limit-api.md) |
| [0017](0017-configurable-payload-limits.md) | The 64 MiB hosted target | [0020](0020-hosted-frames-stay-at-8-mib.md) |
| [0017](0017-configurable-payload-limits.md) | 24 fields as the limit of every object | [0023](0023-field-limits-by-role.md) |

[ADR 0012](0012-approved-product-and-ownership-contracts.md) has a similar table.
It is older than ADR 0018, so its row for ADR 0007 is out of date.
