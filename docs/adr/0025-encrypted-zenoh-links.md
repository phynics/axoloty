---
status: proposed
---

# Zenoh links between networks use QUIC with certificates on both sides

Proposed on 2026-12-25 for [#1285](https://github.com/phynics/axoloty/issues/1285) in
release 1.7.0. The owner has not accepted it yet. It adds what
[ADR 0022](./0022-zenoh-without-a-central-router.md) left out: an entry point that hosts
outside its own network can use. No accepted ADR is superseded.

## Context

Zenoh links have no encryption, and an entry point accepts everybody. That is enough in
a trusted network. It is not enough for an address that other networks can reach.

We tested the pinned `zenoh-c` 1.10.2 on one Linux machine, in small C programs:

| Situation | What Zenoh does |
|---|---|
| Certificates of the same private authority on both sides | connects in less than 0.4 s |
| Certificate of another authority, or expired | refuses it; the connecting host can see only "connection lost" |
| Listening host has another name, is expired or is from another authority | the connecting host refuses it and logs why |
| Certificate name not in the access list | connects, but passes no message and logs nothing |
| Peer or router whose certificate is refused | opens without a link; the reason is only in the log |
| Certificate file of a connecting host replaced | the next link uses the new file |
| Certificate file of a listening host replaced | it keeps the old one until its session opens again |
| Certificate of a client expires during a link, with `close_link_on_expiration` | 16 of 16 links closed; a client is back after 0.1 s if its file was replaced |
| Certificate of the entry point expires during a link | 7 of 10 links closed, 3 stayed open |
| Connection to `quic/[::1]:7447` | fails, because Zenoh does not accept a literal IPv6 address there |
| TCP and QUIC endpoints on one entry point | works, also with an access list |

The links that stayed open were new ones. The client connected again within the second in
which the certificate ended, and Zenoh then missed its end.

Two more limits come from Zenoh:

- **TLS over TCP can crash** (zenoh 2910). The fix is in no release yet.
- **The connecting side also trusts the public authorities** (zenoh 2711). A setting that
  turns this off exists only on the default branch of Zenoh. The listening side trusts
  only the private authority.

## Decision

1. **Encryption means QUIC.** `quic/` endpoints need certificates, and `tls/` endpoints
   are refused.
2. **Both sides always show a certificate**, and the connecting side checks the name or
   address of the endpoint. No setting turns either off, so endpoint settings after `#`
   are refused for `quic/`.
3. **One optional value has all settings**: `ZenohLinkSecurity` with the files of the
   authority, the certificate and the key, and optionally the allowed names. The names
   are the common names of the certificates. `nil` allows every certificate of the
   authority. An empty list is an error. With names that no public authority issues, such
   as `entry-a`, the list also closes the gap of zenoh 2711.
4. **A host with certificates uses TCP only where the configuration asks for it.** Such a
   `tcp/` endpoint needs a literal address of a private network or `localhost`. So an
   entry point can serve its own network without certificates and all others with them.
   A wildcard such as `0.0.0.0` is refused, because it would open the same door to
   everybody.
5. **A peer that looks for hosts needs `allowedNames`, and no `tcp/` endpoint.** A peer
   connects to every host that answers its multicast search or that it learns by gossip.
   The other host chooses the name that is checked, so a public certificate for any
   domain would be enough. In router mode, Zenoh never connects to a host that it finds.
6. **Without certificates, a literal public listen address is an error.** A wildcard and
   a name stay possible, because they do not show who can reach them.
7. **Refused certificates can be read.** `start()` names the reason if Zenoh gives one.
   `ZenohBinding.certificateRefusals()` has the number and the last reason for hosts that
   accept connections. The façade gets them from the log of Zenoh, which reports them
   nowhere else, and from the names of connected hosts.
8. **A connecting host uses replaced files for its next link. A listening host needs a
   new start.** Axoloty does not start the session again by itself, because this would
   cut all links of an entry point at a time that nobody chose.

## Consequences

- There is no revocation list. To shut out one host before its certificate expires, use
  the allowed names, and start the entry points again with the new list. The end of a
  certificate is not enough, because a running link can outlive it.
- Without `allowedNames`, a public authority that issues a certificate for the name of an
  entry point could let somebody pose as it, until a Zenoh release can trust the private
  authority alone.
- Entry points need a new start before their certificates expire. With two entry points,
  the clients move to the other one in the meantime.
- The façade takes over the log of Zenoh in a process with certificates. An application
  that sets up this log itself does so before, and then the refusals by certificate are
  not counted.
- The numbers of refusals are for the whole process, because the log names no session.
- The reasons depend on texts in the log. The live tests check them, so an update of
  Zenoh that changes them fails there.
- Peers that find each other by multicast connect by address. Their certificates need
  the IP addresses of the host.
- A `quic/` connect endpoint cannot have a literal IPv6 address. Hosts that have only
  IPv6 cannot find each other by multicast with certificates.
- Three endpoint configurations that Axoloty accepted before are now errors: `tls/`,
  `quic/` without certificates, and an unencrypted literal public listen address.
- The façade contract is 2.7.0. Firmware can refuse certificates.

## Alternatives

- **A setting that turns off the name check or the certificate of the client.** It would
  mostly be used to silence an error, and the link would then only look safe.
- **A warning for a public address without encryption.** It is easy to miss, and Axoloty
  cannot know whether a firewall protects the host.
- **Certificates as data and not as files.** Zenoh reads the files again when it
  connects. With data, a client would also need a new session to replace its certificate.
  It can be added later.
- **Wait for a Zenoh release that trusts only the private authority.** Its date is
  unknown. The rest of the protection does not depend on it.
