---
status: accepted
---

# Field limits follow the role, not the parser

The owner accepted this decision on 2026-12-25. It replaces in part the rule of 24 fields in
[ADR 0017](0017-configurable-payload-limits.md) ("Codec and storage"). The frame
limits, the wire profiles and the frozen products do not change.

## Context

An object could have at most 24 fields everywhere. The number comes from the
reader of small devices: it keeps an index of 24 fields on the stack. The host
runtime took over the limit, also where it only passes bytes on.

- An object inside a message was refused with 25 properties, although the
  protocol documents name no limit for nested objects
  ([#1307](https://github.com/phynics/axoloty/issues/1307)).
- CoatyJS has no field limit. A `coaty/3` host therefore meets peers that send
  larger objects.
- Only Axoloty speaks `axoloty/1`. Every sender has the same limit there.
- Devices use both profiles. A limit tied to MQTT would change devices too.

## Decision

1. **The outer object of a message keeps 24 fields for every role.** A Coaty event
   has about five. Host and device thus read a frame in the same way.
2. **An object inside a message has no field limit of its own.** Its size and the
   work to check its keys stay limited. Host and static runtimes deliver it as
   bytes.
3. **A typed value on a `coaty/3` host may have up to 256 fields, in a minor
   release after 1.6.0.** Until then the limit is 24.
4. **A typed value on `axoloty/1` keeps 24 fields on every host**, whether or not
   the host uses `RuntimeHostedLimits`.
5. **Devices, the object model, object macros, filters, SensorThings and IO
   routing keep 24 fields.**

## Why `axoloty/1` stays at 24

The alternative was 256 fields for hosts with `RuntimeHostedLimits`.

| | 24 on every `axoloty/1` host | 256 with `RuntimeHostedLimits` |
|---|---|---|
| Rule for applications | one number per profile | depends on the profile and the composition |
| Devices and old hosts | can read each typed value | can refuse it, and then report a leased object as gone |
| CBOR writer | unchanged | needs a larger table and another sort |
| Unsorted keys | existing work limit is enough | needs another check |
| Application with 25 to 256 fields | must group fields in nested objects | works unchanged |

An application that moves from `coaty/3` to `axoloty/1` can meet the lower limit.
It writes a new codec for that move in any case, because
`RuntimeValueCodec.json()` supports `coaty/3` only. Encoding a larger value fails
with a reason that names the limit.

A later minor release can raise the limit. It cannot lower it in 1.x.

## Consequences

- Raw publications can carry an object with more than 24 properties on both
  profiles. Axoloty 1.5.0 and earlier refuse it. If such a receiver tracks the
  object, it reports the object as gone when the lease ends.
- Keep an object at 24 properties, Coaty's own included, if a device or an older
  host reads it through the object model.
- Parameters of a Call and the result of a Return belong in `parameters` and
  `result`. Without this wrapper they are the outer object.
