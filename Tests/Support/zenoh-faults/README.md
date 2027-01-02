# Zenoh fault runs

These scripts run the plan in
[zenoh-network-qualification.md](../../../docs/proposals/zenoh-network-qualification.md):

| File | Task |
|---|---|
| [`Examples/ZenohFaultProbe`](../../../Examples/ZenohFaultProbe) | One host: sends, receives, counts |
| `run-faults.mjs` | Starts the hosts, applies the faults, marks their times, collects the logs |
| `analyze-faults.mjs` | Turns one run into a table and a pass or fail for each deadline |
| `dry-run.mjs` | Runs both on one machine with containers |
| `matrix-plan.json`, `matrix-short.json` | The faults of the plan, and a short set for the dry run |

No test tier starts them. The `support-node-tests` node checks the analysis with
the fixed files in `Tests/Support/fixtures/zenoh-faults`.

## Dry run

It needs Linux x86_64, Docker, Node and `nft`, and no root rights. A dry run proves
the tools. It is not evidence for a network layout.

1. Provision `zenoh-c` and build the probe in the pinned container:

   ```sh
   make test-tier TIER=zenoh-offline NODE=zenoh-offline-package BUILD_DIR="$PWD/.build"
   CONTAINER_ENV_VARS='PKG_CONFIG_PATH LD_LIBRARY_PATH' \
   PKG_CONFIG_PATH=/workspace/.build/zenoh-offline/dependencies/zenoh-c/unpacked/lib/pkgconfig \
   LD_LIBRARY_PATH=/workspace/.build/zenoh-offline/dependencies/zenoh-c/unpacked/lib \
   .devcontainer/run.sh swift build -c release --package-path Examples/ZenohFaultProbe \
     --scratch-path .build/zenoh-fault-probe --cache-path .swiftpm-cache \
     --disable-automatic-resolution -Xswiftc -warnings-as-errors
   ```

2. Run the short matrix. It takes about five minutes:

   ```sh
   node Tests/Support/zenoh-faults/dry-run.mjs \
     --probe .build/zenoh-fault-probe/out/Products/Release-linux-x86_64/ZenohFaultProbe \
     --zenoh-lib .build/zenoh-offline/dependencies/zenoh-c/unpacked/lib
   ```

   The pinned image has no `nft`. The script uses the one of this machine if it comes
   from the Nix store. Otherwise name an image that contains it with `--image`, and
   its path there with `--nft`.

The script creates three container networks (one for each group, and an internal one
for the link) and seven containers, and removes them by ID at the end. The packet rules exist only inside the container of
the entry point `ea`. The output is in `.testing/zenoh-faults/`.

## A run on real machines

Write a layout file as `dry-run.mjs` does, and start the controller with it:

```sh
node Tests/Support/zenoh-faults/run-faults.mjs layout.json Tests/Support/zenoh-faults/matrix-plan.json <output>
node Tests/Support/zenoh-faults/analyze-faults.mjs <output>
```

Two functions in `run-faults.mjs` depend on the kind of host. `hostCommand` returns
the local command that runs something on a host: `docker exec` for a host with
`container`, `ssh` for a host with `ssh` (for example `"ssh": "tester@a1.lan"`), both
for a container on a remote machine, and the plain command for a host with
`"local": true`. The login must work without a password prompt. `packetDropCommand` returns the command
that sets or removes the packet rule on the host of `link`:

| Field of `link` | Meaning |
|---|---|
| `host` | The entry point that drops the packets |
| `peerAddress` | The address of the other entry point |
| `filter` | `"nft"` (default, Linux) or `"pf"` (macOS) |
| `sudo` | `true` runs `nft` or `pfctl` through `sudo -n`; the account needs a rule without a password for that tool |

The `nft` rule lives in a table of its own, and the `pf` rule in the anchor
`com.apple/axoloty_faults`, so no other rule changes. On a Mac the controller enables
pf with a reference and gives it back when the drop ends. The `ssh` and `pf` commands
have unit tests only; no run has used them yet.

Each probe logs to a file on its own host, so a fault cannot block its output.

Keep `recoverySeconds` of the matrix longer than the longest deadline. Otherwise a
pair that recovers in time still fails in the quiet time that follows.

For L4, add `{"kind": "move", "host": "m", "lan": "b"}` to the matrix. The controller
then asks the operator to change the network, and takes the time of each answer.

## What the numbers mean

- **The controller tells each host the names of all others**, from the layout. A host
  could also read all Channels of the namespace at once, but that is one event stream
  for everybody. Such a stream holds 64 events, and in a dry run it overflowed after a
  stall of 3 seconds. Now each Channel has its own.
- **A probe can still drop messages itself** when more than 64 of one sender arrive at
  once. The report lists them, and **Unreported** leaves them out.
- **Missing** is a number that a later message of the same run skipped. If the message
  still comes, it counts as `recovered`. **Lost** is the difference. Each receiver
  keeps one bit for each of the last 1,024 numbers, to tell a late message from a
  duplicate.
- **A restart loses nothing by itself.** Each message holds the start time of its
  sender as a run identifier. The first message that arrives from a new run starts a
  new count. The numbers before it are in `unseen`, because nobody can say whether
  they were lost or sent before the connection. Messages of an ended run are `stale`.
- **A refused message uses a number**, so its receivers count it as missing. The
  sender reports it in `refused`. **Unreported** is the loss minus
  `possiblyLostFrames`, the refused messages of the sender, and the messages that the
  probe of the receiver dropped.
- **Loss shows late.** A receiver sees a hole only when the next message arrives. The
  window of a fault therefore lasts until the recovery time is over. The quiet time
  after it has a result of its own.
- **Fresh after** is the time from the end of the fault to the first message that was
  sent after it. The probe reports the first and the newest message of each second,
  so the value can be up to one second too high, and never too low.
- **The entry point of a client** comes from its TCP connections, read before each
  fault. Where this is not possible, its pairs count as touched by the fault.
- **A pair that is hit again before it recovered** is measured from the last hit. With
  a restart every 5 seconds, a 10 second deadline cannot be judged for each restart,
  so the plan leaves 15 seconds between two restarts.
