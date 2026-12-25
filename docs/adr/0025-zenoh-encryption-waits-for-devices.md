---
status: accepted
---

# Encrypted Zenoh links wait for a solution on devices

The owner accepted this decision on 2026-12-25. It concerns
[#1285](https://github.com/phynics/axoloty/issues/1285), which stays open. No accepted
ADR is superseded.

## Context

Zenoh links have no encryption, and an entry point accepts everybody
([ADR 0022](./0022-zenoh-without-a-central-router.md)). That is enough only in a
trusted network.

A design for hosts exists in the draft
[#1349](https://github.com/phynics/axoloty/pull/1349). Links between networks use QUIC,
and both sides show a certificate of a private authority. An entry point serves its own
network with TCP and without certificates.

This design does not protect devices:

- **A device cannot use QUIC.** `zenoh-pico` 1.10.2 does not have it. It has TLS with
  certificates on both sides, but our firmware builds without TLS. The memory that TLS
  needs on the ESP32-C6 is not measured.
- **Hosts cannot offer TLS yet.** TLS links of the pinned `zenoh-c` 1.10.2 can crash
  (zenoh 2910). The fix is in no release that we use.
- **A device has no identity.** A TCP link has no certificate name, so the list of
  allowed names cannot tell devices apart. Each host in the local network could send
  messages to all joined networks.
- **A new certificate disconnects the devices.** An entry point must start again to use
  it. The firmware has the address of only one entry point.

## Decision

1. Axoloty does not ship encrypted Zenoh links until there is a solution that includes
   devices. #1349 stays an unmerged draft.
2. #1285 stays open and tracks the search for this solution.
3. A later ADR records the complete design. The design in #1349 is input for it and is
   not accepted.

## Consequences

- Zenoh links stay without encryption. Use entry points only in networks that you trust,
  or connect the networks with an encrypted tunnel such as a VPN.
- No release waits for #1285. Release 1.7.0 ships without encrypted links.
- The new errors for unsafe endpoints are a part of #1349 and wait too. Axoloty still
  accepts a public listen address without encryption.

## Alternatives

- **Ship encryption for hosts now, and require a separate trusted network for devices.**
  The links between networks would be safe earlier. Devices would be the open door to all
  joined networks, and a later solution for them could change the design.
