# Independent `axoloty/1` peer (#1386)

Evidence for [#1386](https://github.com/phynics/axoloty/issues/1386). Not for `main`: this is
a snapshot of one trial against v1.9.0.

| Path | Content |
|---|---|
| `implementation/` | Python peer written from the documents alone, and its frozen guess log `INFERENCES.md` |
| `inputs.sha256`, `frozen.sha256` | Checksums of the documents handed over and of the peer before first contact |
| `harness/` | Live runner, neutral capture, edge-case probes, measurements |
| `results/` | Output of the probes and the live measurements |
| `../../Examples/WireTrialPeer` | The released side, on the public API of v1.9.0 |

`results/probe.txt` marks seven frames as `DIFFER`. Three are Discover selectors that the
trial program, not the release, matches with a plain byte search. They are not findings.

The golden tests of the peer read `../inputs`, the bundle listed in `inputs.sha256`. The
harness needs the pinned zenoh 1.10.2 router and C library under `.build/trial/deps`, and
the `WireTrialPeer` build under `.build/trial/swift`.
