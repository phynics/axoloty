// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import path from "node:path";
import test from "node:test";
import {
  analyze, counterGrowth, firstFreshArrival, load, longestSilence, pathBetween, qualifies, report, ruleFor,
} from "../zenoh-faults/analyze-faults.mjs";
import { checkMatrix, connectedEntryPoint, hostCommand, packetDropCommand, probeArguments, quote } from "../zenoh-faults/run-faults.mjs";

const fixtures = path.resolve(import.meta.dirname, "../fixtures/zenoh-faults");
const { marks, lines } = load(fixtures);
const hosts = marks[0].layout.hosts;
const host = name => hosts.find(candidate => candidate.name === name);
const rowOf = (analysis, window, kind, sender, receiver) => {
  const found = analysis.rows.filter(row => row.window === window && (row.rule === "settled") === (kind === "settled")
    && row.sender === sender && row.receiver === receiver);
  assert.equal(found.length, 1);
  return found[0];
};
const fixture = analyze(marks, lines);

test("a remote pair is measured from the end of the drop", () => {
  const row = rowOf(fixture, "drop", "fault", "a1", "b1");
  assert.equal(row.rule, "link");
  // Silent from 10.050 s to 24.500 s. The newest message of that record is the
  // first one known to be sent after 22.000 s, and arrived at 24.900 s.
  assert.equal(row.silenceMS, 14_450);
  assert.equal(row.freshMS, 2_900);
  assert.equal(row.lost, 70);
  assert.equal(row.late, 30);
  assert.equal(row.latestMS, 5_500);
  assert.deepEqual(row.result, ["pass"]);
});

test("a healthy local pair fails for loss, lateness and damage", () => {
  const row = rowOf(fixture, "drop", "fault", "a2", "a1");
  assert.equal(row.rule, "healthy-local");
  assert.equal(row.lost, 7);
  // Growth inside the fault, without what the sender had counted before it.
  assert.equal(row.refused, 2);
  assert.equal(row.possiblyLost, 2);
  // One of them was dropped by the probe of the receiver.
  assert.equal(row.unreported, 2);
  assert.deepEqual(row.result, ["damaged", "misrouted", "lost", "late"]);
});

test("a message on the wrong Channel belongs to the fault that its record overlaps", () => {
  assert.equal(rowOf(fixture, "drop", "fault", "a2", "a1").misrouted, 1);
  assert.equal(rowOf(fixture, "drop", "settled", "a2", "a1").misrouted, 0);
});

test("a killed entry point sets three different rules", () => {
  const behind = rowOf(fixture, "kill", "fault", "a1", "b1");
  assert.equal(behind.rule, "link");
  assert.equal(behind.freshMS, 1_550);
  const client = rowOf(fixture, "kill", "fault", "b1", "c");
  assert.equal(client.rule, "client");
  // Measured from the kill at 50.100 s. The message before it does not count.
  assert.equal(client.freshMS, 1_500);
  assert.equal(rowOf(fixture, "kill", "fault", "eb", "b1").rule, "healthy-local");
  assert.equal(rowOf(fixture, "kill", "fault", "ea", "a1").rule, "host");
});

test("a pair that is never heard fails in every window", () => {
  assert.deepEqual(rowOf(fixture, "kill", "fault", "ea", "a1").result, ["no fresh message"]);
  const settled = rowOf(fixture, "kill", "settled", "ea", "a1");
  assert.equal(settled.silenceMS, 10_000);
  assert.deepEqual(settled.result, ["silent"]);
  // Also when the window is shorter than the deadline.
  const patient = analyze(marks, lines, { healthy: 60_000 });
  assert.deepEqual(rowOf(patient, "kill", "settled", "ea", "a1").result, ["silent"]);
});

test("the deadlines are parameters", () => {
  const strict = analyze(marks, lines, { link: 2_899 });
  assert.deepEqual(rowOf(strict, "drop", "fault", "a1", "b1").result, ["slow"]);
  assert.equal(strict.rules.find(({ rule }) => rule === "link").deadlineMS, 2_899);
});

test("clocks that differ leave silence and loss", () => {
  const skewed = analyze([...marks, { type: "clock", host: "a1", offsetMS: -51, errorMS: 1 }], lines);
  assert.deepEqual(rowOf(skewed, "drop", "fault", "a1", "b1").result, ["not judged"]);
  assert.deepEqual(rowOf(skewed, "drop", "fault", "a2", "a1").result, ["damaged", "misrouted", "lost"]);
  assert.equal(qualifies(skewed), false);
});

test("the command line reports the run and fails for a missed deadline", () => {
  const script = path.resolve(import.meta.dirname, "../zenoh-faults/analyze-faults.mjs");
  const run = (...argv) => spawnSync(process.execPath, [script, ...argv], { encoding: "utf8" });
  const result = run(fixtures);
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stdout, /\| a1 → b1 \| link \| 14\.4 \| 2\.9 \| 70 \|/);
  assert.match(result.stdout, /All deadlines met: \*\*no\*\*/);
  assert.equal(run(fixtures, "--link-ms", "soon").status, 2);
  assert.equal(run("/nonexistent").status, 2);
});

test("paths follow the entry points", () => {
  const through = (sender, receiver, clients) => {
    const { local, link } = pathBetween(host(sender), host(receiver), hosts, clients);
    return { local, link };
  };
  assert.deepEqual(through("a1", "a2"), { local: true, link: false });
  assert.deepEqual(through("a1", "b1"), { local: false, link: true });
  assert.deepEqual(through("a1", "c", { c: "ea" }), { local: false, link: false });
  assert.deepEqual(through("a1", "c", { c: "eb" }), { local: false, link: true });
  assert.equal(pathBetween(host("a1"), host("c"), hosts, { c: null }).known, false);
});

test("a fault touches only the pairs that need what failed", () => {
  const rule = (action, sender, receiver) => ruleFor(action, host(sender), host(receiver), hosts)?.rule ?? "healthy";
  const drop = { kind: "drop", clientEntryPoints: { c: "ea" } };
  assert.equal(rule(drop, "a1", "c"), "healthy");
  assert.equal(rule(drop, "c", "b1"), "link");
  assert.equal(rule({ kind: "drop", clientEntryPoints: { c: null } }, "a1", "c"), "link");
  const kill = { kind: "kill", host: "ea", clientEntryPoints: { c: "ea" } };
  assert.equal(rule(kill, "a1", "a2"), "healthy");
  assert.equal(rule(kill, "a1", "c"), "link");
  assert.equal(rule(kill, "c", "eb"), "client");
  assert.equal(rule({ ...kill, clientEntryPoints: { c: "eb" } }, "c", "eb"), "healthy");
  const stop = { kind: "stop", host: "a2", clientEntryPoints: { c: "ea" } };
  assert.equal(rule(stop, "a2", "b1"), "host");
  assert.equal(rule(stop, "a1", "b1"), "healthy");
  assert.equal(rule({ kind: "move", host: "a2", lan: "b" }, "a2", "b1"), "move");
});

/** A run in which every host hears every other host once per 100 ms. */
function healthyRun(change = () => ({})) {
  const names = ["a1", "a2"];
  const sent = (sender, receiver) => Array.from({ length: 40 }, (_, second) => {
    const fromMS = second * 1_000;
    return {
      type: "sender", host: receiver, sender, run: 1, fromMS, atMS: fromMS + 1_000, received: 10, missing: 0,
      recovered: 0, late: 0, damaged: 0, misrouted: 0, longestGapMS: 100, maxDelayMS: 1,
      firstArrivalMS: fromMS + 1, firstSentMS: fromMS, newestArrivalMS: fromMS + 901, newestSentMS: fromMS + 900,
      ...change(sender, receiver, second),
    };
  });
  const restart = (name, fromMS) => ({ host: name, fromMS, beganMS: fromMS, toMS: fromMS + 100, clientEntryPoints: {} });
  const actions = [restart("a1", 10_000), restart("a2", 15_000)];
  return {
    marks: [
      { type: "run", layout: { name: "healthy", hosts: names.map(name => ({ name, lan: "a", role: "peer" })) } },
      { type: "settled", id: "start", fromMS: 0, toMS: 10_000 },
      { type: "fault", id: "restarts", kind: "restarts", fromMS: 10_000, toMS: 15_100, actions },
      { type: "settled", id: "restarts", fromMS: 30_000, toMS: 40_000 },
      { type: "end" },
    ],
    lines: [...sent("a1", "a2"), ...sent("a2", "a1")],
  };
}

test("a run without a problem meets all deadlines", () => {
  const run = healthyRun();
  const analysis = analyze(run.marks, run.lines);
  assert.equal(qualifies(analysis), true, report(analysis));
  assert.equal(qualifies(analyze(run.marks.slice(0, -1), run.lines)), false, "a run without an end mark");
  assert.equal(qualifies(analyze([...run.marks, { type: "restart-needed", host: "a1" }], run.lines)), false);
});

test("a later restart of the same pair replaces a recovery that it cut off", () => {
  const silentFrom = (first, last) => (sender, receiver, second) => second < first || second > last ? {} : {
    received: 0, firstArrivalMS: undefined, firstSentMS: undefined, newestArrivalMS: undefined, newestSentMS: undefined,
    maxDelayMS: undefined, longestGapMS: (second - first + 1) * 1_000 + 99,
  };
  const cut = healthyRun(silentFrom(10, 16));
  const [row] = analyze(cut.marks, cut.lines).rows.filter(({ window, rule }) => window === "restarts" && rule === "host");
  assert.equal(row.recoveries.length, 1);
  assert.equal(row.freshMS, 17_001 - 15_100);
  assert.deepEqual(row.result, ["pass"]);
  const never = healthyRun(silentFrom(10, 39));
  assert.equal(qualifies(analyze(never.marks, never.lines)), false);
});

test("a fresh message was sent after the fault", () => {
  const record = (firstSentMS, newestSentMS) => ({ firstSentMS, newestSentMS, firstArrivalMS: 500, newestArrivalMS: 900 });
  assert.equal(firstFreshArrival([record(100, 200), record(100, 450)], 400), 900);
  assert.equal(firstFreshArrival([record(400, 450)], 400), 500);
  assert.equal(firstFreshArrival([record(100, 200)], 400), null);
  assert.equal(firstFreshArrival([record(400, 450)], 400, 500), null);
});

test("a silence goes on while the receiver is down", () => {
  const window = { fromMS: 0, toMS: 20_000 };
  const record = { atMS: 1_000, firstArrivalMS: 100, newestArrivalMS: 900, longestGapMS: 100 };
  const back = { atMS: 20_000, firstArrivalMS: 15_900, newestArrivalMS: 19_900, longestGapMS: 100 };
  assert.deepEqual(longestSilence([record, back], undefined, window), { longestMS: 15_000, tailMS: 100 });
  assert.deepEqual(longestSilence([record], undefined, window), { longestMS: 19_100, tailMS: 19_100 });
});

test("a counter begins again with each run of its host", () => {
  const ea = lines.filter(line => line.type === "host" && line.host === "ea");
  assert.equal(counterGrowth(ea, line => line.atMS > 1_010_000, "possiblyLostFrames"), 3 + 4);
});

test("the controller reads the entry point of a client from its connections", () => {
  const entryPoints = [{ name: "ea", address: "10.213.3.10", port: 7447 }, { name: "eb", address: "10.213.3.11", port: 7447 }];
  const line = (address, state) => `   0: 0C03D50A:D2F0 ${address}:1D17 ${state} 00000000:00000000`;
  assert.equal(connectedEntryPoint(line("0A03D50A", "01"), entryPoints), "ea");
  assert.equal(connectedEntryPoint(`${line("0A03D50A", "06")}\n${line("0B03D50A", "01")}`, entryPoints), "eb");
  assert.equal(connectedEntryPoint(line("0000000000000000FFFF00000B03D50A", "01"), entryPoints), "eb");
  assert.equal(connectedEntryPoint("", entryPoints), null);
});

test("commands for a host name the host, the probe and the rule", () => {
  assert.deepEqual(hostCommand({ name: "a1", container: "f00" }, ["true"]), ["docker", "exec", "-i", "f00", "true"]);
  assert.throws(() => hostCommand({ name: "a1" }, ["true"]), /a1 has no container, no ssh target and is not local/);
  assert.deepEqual(hostCommand({ name: "a1", local: true }, ["true"]), ["true"]);
  const ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=auto",
    "-o", "ControlPersist=120", "-o", "ControlPath=~/.ssh/axoloty-faults-%C", "--", "tester@a1.example"];
  assert.deepEqual(
    hostCommand({ name: "a1", ssh: "tester@a1.example" }, ["sh", "-c", "echo 'it'; exit 3", "sh"]),
    [...ssh, `'sh' '-c' 'echo '\\''it'\\''; exit 3' 'sh'`],
  );
  assert.deepEqual(
    hostCommand({ name: "a1", ssh: "tester@a1.example", container: "f00" }, ["true"]),
    [...ssh, "'docker' 'exec' '-i' 'f00' 'true'"],
  );
  assert.throws(() => hostCommand({ name: "a1", ssh: "-oProxyCommand=x" }, ["true"]), /starts with "-"/);
  assert.equal(quote("a b"), "'a b'");
  assert.deepEqual(packetDropCommand({ peerAddress: "10.0.0.2", sudo: true }, false), ["sudo", "-n", "nft", "delete table inet axoloty_faults"]);
  const [shell, flag, drop] = packetDropCommand({ peerAddress: "10.0.0.2", filter: "pf", sudo: true }, true);
  assert.deepEqual([shell, flag], ["sh", "-c"]);
  assert.match(drop, /^printf 'block drop quick from 10\.0\.0\.2 to any\\nblock drop quick from any to 10\.0\.0\.2\\n' \| sudo -n pfctl -q -a com\.apple\/axoloty_faults -f - && /);
  assert.match(drop, /&& \{ \[ -s \/tmp\/axoloty-faults\.pf-token \] \|\| sudo -n pfctl -E 2>&1 \| sed -n 's\/\^Token : \/\/p' > \/tmp\/axoloty-faults\.pf-token; \}$/);
  assert.match(packetDropCommand({ peerAddress: "10.0.0.2", filter: "pf" }, false)[2], /^pfctl -q -a com\.apple\/axoloty_faults -F rules; if .* pfctl -q -X /);
  assert.throws(() => packetDropCommand({ peerAddress: "10.0.0.2", filter: "ipfw" }, true), /neither "nft" nor "pf"/);
  assert.throws(() => packetDropCommand({ peerAddress: "1; flush", filter: "pf" }, true), /not an IP address/);
  const [, rule] = packetDropCommand({ peerAddress: "10.0.0.2" }, true);
  assert.match(rule, /ip saddr 10\.0\.0\.2 drop/);
  assert.match(rule, /ip daddr 10\.0\.0\.2 drop/);
  assert.match(packetDropCommand({ peerAddress: "fd00::2" }, true)[1], /ip6 saddr fd00::2 drop/);
  assert.throws(() => packetDropCommand({ peerAddress: "1; flush ruleset" }, true), /not an IP address/);
  assert.deepEqual(
    probeArguments({ name: "c", role: "client", connect: ["tcp/x:1", "tcp/y:1"] }, [{ name: "a1" }, { name: "c" }]),
    ["run", "--name", "c", "--role", "client", "--connect", "tcp/x:1", "--connect", "tcp/y:1", "--sender", "a1", "--payload", "200", "--rate", "10"],
  );
});

test("a matrix must fit its layout", () => {
  const layout = { hosts, link: { host: "ea" } };
  checkMatrix({ faults: [{ kind: "drop", seconds: 3 }, { kind: "kill", host: "ea", seconds: 1 }] }, layout);
  assert.throws(() => checkMatrix({ faults: [{ kind: "kill", host: "m" }] }, layout), /not in the layout/);
  assert.throws(() => checkMatrix({ faults: [{ kind: "drop" }] }, { hosts }), /no link/);
  assert.throws(() => checkMatrix({ faults: [{ kind: "melt" }] }, layout), /unknown fault/);
});
