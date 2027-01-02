#!/usr/bin/env node
// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.
//
// Turns the output of run-faults.mjs into the tables of
// docs/proposals/zenoh-network-qualification.md: one row for each fault and
// each pair of hosts, and a pass or fail for each deadline.
//
// Usage: analyze-faults.mjs <output directory> [--healthy-ms 2000] ...
// Exit status: 0 if the run meets every deadline, 1 if not, 2 for unusable input.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

/** The deadlines that the plan proposes, in milliseconds. */
export const DEADLINES = {
  /** No message between healthy hosts is lost or later than this. */
  healthy: 2_000,
  /** Link between the LANs works again -> fresh message of a remote pair. */
  link: 10_000,
  /** Killed or stopped host runs again -> fresh message from and to it. */
  host: 10_000,
  /** Entry point of a client is lost -> fresh message from the other LAN. */
  client: 5_000,
  /** Moved host has its new address -> fresh message. */
  move: 15_000,
  /** With a larger clock offset, a run shows silence and loss only. */
  clock: 50,
};

const RULES = {
  "healthy-local": { deadline: "healthy", text: "Healthy local pair, during any fault" },
  "healthy-remote": { deadline: "healthy", text: "Healthy remote pair, during a fault outside its path" },
  link: { deadline: "link", text: "Remote pair, after its path carries packets again" },
  host: { deadline: "host", text: "Pair with a killed or stopped host, after it runs again" },
  client: { deadline: "client", text: "Client and the other LAN, after the client lost its entry point" },
  move: { deadline: "move", text: "Moved host, after it has an address on the new LAN" },
  settled: { deadline: "healthy", text: "Every pair, between two faults" },
};

// MARK: - The path of a pair

/** The entry point through which a host reaches the other LAN, or undefined. */
function attachment(host, hosts, clientEntryPoints) {
  if (host.role === "entry-point") return host.name;
  if (host.role === "client") return clientEntryPoints?.[host.name] ?? undefined;
  return hosts.find(other => other.role === "entry-point" && other.lan === host.lan)?.name;
}

/**
 * How a message of `sender` reaches `receiver`.
 *
 * Hosts on one LAN talk directly. All others go through their entry points, and
 * cross the link if these differ. `known` is false for a client whose entry
 * point the controller could not read.
 */
export function pathBetween(sender, receiver, hosts, clientEntryPoints = {}) {
  if (sender.lan && sender.lan === receiver.lan) return { local: true, known: true, through: [], link: false };
  const ends = [sender, receiver].map(host => attachment(host, hosts, clientEntryPoints));
  return { local: false, known: ends.every(Boolean), through: ends, link: ends[0] !== ends[1] };
}

/**
 * Which rule one action of a fault sets for one pair.
 *
 * @returns {{rule: string, sinceMS: number} | null} null if the pair stays healthy
 */
export function ruleFor(action, sender, receiver, hosts) {
  if (action.host === sender.name || action.host === receiver.name) {
    return { rule: action.kind === "move" ? "move" : "host", sinceMS: action.toMS };
  }
  const route = pathBetween(sender, receiver, hosts, action.clientEntryPoints);
  if (route.local) return null;
  if (action.kind === "drop") {
    return route.link || !route.known ? { rule: "link", sinceMS: action.toMS } : null;
  }
  if (action.kind === "move") return null;
  const clients = [sender, receiver].filter(host => host.role === "client");
  const lost = clients.find(host => action.clientEntryPoints?.[host.name] === action.host);
  if (lost) {
    // The client moves to the other entry point, and hears the LAN behind that
    // one again. The LAN behind the lost entry point must wait for it.
    const other = lost === sender ? receiver : sender;
    const behind = attachment(other, hosts, action.clientEntryPoints);
    if (behind !== action.host) return { rule: "client", sinceMS: action.beganMS };
  }
  return route.through.includes(action.host) || !route.known ? { rule: "link", sinceMS: action.toMS } : null;
}

// MARK: - Measurements of one pair in one window

const sum = (records, field) => records.reduce((total, record) => total + (record[field] ?? 0), 0);

/** When the first message sent at or after `sinceMS` arrived, or null. */
export function firstFreshArrival(records, sinceMS, beforeMS = Infinity) {
  for (const record of records) {
    if (record.newestSentMS === undefined || record.newestSentMS < sinceMS) continue;
    // Inside one record only the first and the newest message are known, so the
    // answer can be up to one second too late, and never too early.
    const arrival = record.firstSentMS >= sinceMS ? record.firstArrivalMS : record.newestArrivalMS;
    return arrival < beforeMS ? arrival : null;
  }
  return null;
}

/** The longest time without a message, also across a restart of the receiver. */
export function longestSilence(records, earlier, window) {
  let last = earlier?.newestArrivalMS ?? window.fromMS;
  let longest = 0;
  for (const record of records) {
    if (record.firstArrivalMS === undefined) continue;
    longest = Math.max(longest, record.firstArrivalMS - last, record.longestGapMS ?? 0);
    last = record.newestArrivalMS;
  }
  // Reports come once per second. Measure up to the last one, unless the
  // receiver itself stopped reporting.
  const reportedMS = records.at(-1)?.atMS ?? 0;
  const endMS = window.toMS - reportedMS > 1_500 ? window.toMS : Math.min(window.toMS, reportedMS);
  const tail = Math.max(0, endMS - last);
  return { longestMS: Math.max(longest, tail), tailMS: tail };
}

/** The growth of a counter that begins at zero with each run of a host. */
export function counterGrowth(lines, isInside, field) {
  const before = new Map();
  const inside = new Map();
  for (const line of lines) {
    if (isInside(line)) inside.set(line.run, line[field]);
    else if (!inside.has(line.run)) before.set(line.run, line[field]);
  }
  let growth = 0;
  for (const [run, value] of inside) growth += value - (before.get(run) ?? 0);
  return growth;
}

// MARK: - The run

/** Splits a run into its faults and the quiet times after them. */
export function windowsOf(marks) {
  const events = marks.filter(mark => mark.type === "fault" || mark.type === "settled");
  return events.map((event, index) => {
    const next = events[index + 1];
    if (event.type === "settled") {
      const endMS = next?.fromMS ?? event.toMS;
      return {
        ...event,
        // A record that reaches into the next fault belongs to that fault.
        contains: record => record.fromMS >= event.fromMS && record.atMS <= endMS,
      };
    }
    const endMS = next?.fromMS ?? Infinity;
    return {
      ...event,
      toMS: next?.fromMS ?? event.toMS,
      contains: record => record.atMS > event.fromMS && record.fromMS < endMS,
    };
  });
}

function judge(row, deadlines, clocksAgree) {
  const problems = [];
  if (row.damaged > 0) problems.push("damaged");
  if (row.misrouted > 0) problems.push("misrouted");
  if (RULES[row.rule].deadline === "healthy") {
    if (row.lost > 0) problems.push("lost");
    if (clocksAgree && row.latestMS > deadlines.healthy) problems.push("late");
    if (row.received === 0 || row.tailMS > deadlines.healthy) problems.push("silent");
    return problems.length > 0 ? problems : ["pass"];
  }
  if (!clocksAgree) return problems.length > 0 ? problems : ["not judged"];
  if (row.recoveries.some(({ afterMS }) => afterMS === null)) problems.push("no fresh message");
  else if (row.recoveries.some(({ rule, afterMS }) => afterMS > deadlines[rule])) problems.push("slow");
  return problems.length > 0 ? problems : ["pass"];
}

/**
 * The recovery after each action of a fault that touches the pair.
 *
 * If the next action touches the pair before a fresh message arrives, only the
 * later one counts: a restart every 5 seconds cannot show a slower recovery.
 */
function recoveriesOf(records, touches, window) {
  const recoveries = [];
  touches.forEach((touch, index) => {
    const nextMS = touches[index + 1]?.actionFromMS ?? Infinity;
    const arrivalMS = firstFreshArrival(records, touch.sinceMS, nextMS);
    if (arrivalMS === null && nextMS < window.toMS) return;
    recoveries.push({ rule: touch.rule, afterMS: arrivalMS === null ? null : Math.max(0, arrivalMS - touch.sinceMS) });
  });
  return recoveries;
}

/**
 * Measures and judges a whole run.
 *
 * @param {object[]} marks The lines of marks.jsonl.
 * @param {object[]} lines The lines of all hosts.
 */
export function analyze(marks, lines, overrides = {}) {
  const deadlines = { ...DEADLINES, ...overrides };
  const start = marks.find(mark => mark.type === "run");
  if (!start) throw new Error("marks.jsonl has no line of type run");
  const names = new Set(start.layout.hosts.map(host => host.name));
  const byTime = (left, right) => left.atMS - right.atMS;
  const senderLines = lines.filter(line => line.type === "sender").sort(byTime);
  const hostLines = lines.filter(line => line.type === "host").sort(byTime);
  for (const line of [...senderLines, ...hostLines]) {
    if (!names.has(line.host)) throw new Error(`host ${line.host} is not in the layout`);
  }
  const clocks = marks.filter(mark => mark.type === "clock");
  const clocksAgree = clocks.every(clock => Math.abs(clock.offsetMS) <= deadlines.clock);

  const recordsOf = new Map();
  for (const line of senderLines) {
    const key = `${line.sender}>${line.host}`;
    if (recordsOf.has(key)) recordsOf.get(key).push(line);
    else recordsOf.set(key, [line]);
  }
  // A host that moves is on its new LAN from the end of the move.
  let hosts = start.layout.hosts.map(host => ({ ...host }));
  const rows = [];
  for (const window of windowsOf(marks)) {
    const reported = new Map(hosts.map(host => {
      const own = hostLines.filter(line => line.host === host.name);
      return [host.name, {
        possiblyLost: counterGrowth(own, window.contains, "possiblyLostFrames"),
        refused: counterGrowth(own, window.contains, "refused"),
        streamDrops: counterGrowth(own, window.contains, "streamDrops"),
      }];
    }));
    const actions = (window.actions ?? []).map(action => ({ kind: window.kind, ...action }));
    for (const sender of hosts) {
      for (const receiver of hosts) {
        if (sender === receiver) continue;
        const all = recordsOf.get(`${sender.name}>${receiver.name}`) ?? [];
        const records = all.filter(window.contains);
        const earlier = all.findLast(record => record.newestArrivalMS !== undefined
          && record.fromMS < window.fromMS && !window.contains(record));
        const touches = actions.flatMap(action => {
          const touch = ruleFor(action, sender, receiver, hosts);
          return touch ? [{ ...touch, actionFromMS: action.fromMS }] : [];
        });
        const recoveries = recoveriesOf(all, touches, window);
        const silence = longestSilence(records, earlier, window);
        const lost = Math.max(0, sum(records, "missing") - sum(records, "recovered"));
        const { possiblyLost, refused } = reported.get(sender.name);
        const delays = records.flatMap(record => record.maxDelayMS === undefined ? [] : [record.maxDelayMS]);
        const healthy = pathBetween(sender, receiver, hosts).local ? "healthy-local" : "healthy-remote";
        const touched = recoveries.length > 0 ? slowest(recoveries, deadlines).rule : touches.at(-1)?.rule;
        const row = {
          window: window.id,
          kind: window.type === "settled" ? "settled" : window.kind,
          sender: sender.name,
          receiver: receiver.name,
          rule: window.type === "settled" ? "settled" : touched ?? healthy,
          received: sum(records, "received"),
          silenceMS: silence.longestMS,
          tailMS: silence.tailMS,
          recoveries,
          freshMS: recoveries.length > 0 ? slowest(recoveries, deadlines).afterMS : undefined,
          lost,
          refused,
          possiblyLost,
          // Loss that neither the runtime of the sender nor the probe of the
          // receiver knows about.
          unreported: Math.max(0, lost - possiblyLost - refused - reported.get(receiver.name).streamDrops),
          late: sum(records, "late"),
          latestMS: delays.length > 0 ? Math.max(...delays) : undefined,
          damaged: sum(records, "damaged"),
          misrouted: sum(records, "misrouted"),
        };
        row.result = judge(row, deadlines, clocksAgree);
        rows.push(row);
      }
    }
    for (const action of actions.filter(({ kind }) => kind === "move")) {
      hosts = hosts.map(host => host.name === action.host ? { ...host, lan: action.lan } : host);
    }
  }
  const totals = field => Object.fromEntries(start.layout.hosts.map(({ name }) => [
    name, counterGrowth(hostLines.filter(line => line.host === name), () => true, field),
  ]));
  return {
    deadlines,
    clocks,
    clocksAgree,
    rows,
    rules: summarize(rows, deadlines),
    restarted: marks.filter(mark => mark.type === "restart-needed"),
    unattributed: totals("unattributed"),
    streamDrops: totals("streamDrops"),
    receiveDrops: totals("receiveDrops"),
    complete: marks.some(mark => mark.type === "end"),
  };
}

/** The recovery that is closest to its deadline, or furthest past it. */
function slowest(recoveries, deadlines) {
  const weight = ({ rule, afterMS }) => afterMS === null ? Infinity : afterMS / deadlines[rule];
  return recoveries.reduce((worst, recovery) => weight(recovery) > weight(worst) ? recovery : worst);
}

function summarize(rows, deadlines) {
  return Object.entries(RULES).map(([rule, { deadline, text }]) => {
    const own = rows.filter(row => row.rule === rule);
    const failed = own.filter(row => !["pass", "not judged"].includes(row.result[0]));
    const values = own.map(row => deadline === "healthy" ? row.latestMS : row.freshMS);
    const result = own.length === 0 ? "not tested"
      : failed.length > 0 ? "FAIL"
      : own.some(row => row.result[0] === "not judged") ? "not judged" : "pass";
    return {
      rule, text, result,
      deadlineMS: deadlines[deadline],
      checked: own.length,
      failed: failed.length,
      lost: own.reduce((total, row) => total + row.lost, 0),
      worstMS: values.includes(null) ? null : Math.max(...values.filter(value => value !== undefined)),
    };
  });
}

/** Whether the run shows a layout that the plan calls qualified. */
export function qualifies(analysis) {
  return analysis.complete && analysis.clocksAgree && analysis.restarted.length === 0
    && Object.values(analysis.unattributed).every(count => count === 0)
    && analysis.rules.every(({ result }) => result === "pass" || result === "not tested");
}

// MARK: - Output

const seconds = value => value === null ? "never" : value === undefined || !Number.isFinite(value) ? "-" : (value / 1_000).toFixed(1);
const table = (header, body) => [header, header.map(() => "---"), ...body].map(cells => `| ${cells.join(" | ")} |`).join("\n");

const PAIR_HEADER = [
  "Pair", "Rule", "Longest silence", "Fresh after", "Lost", "Refused", "Possibly lost", "Unreported",
  "Late", "Latest", "Damaged", "Wrong Channel", "Result",
];
const pairCells = row => [
  `${row.sender} → ${row.receiver}`, row.rule, seconds(row.silenceMS), seconds(row.freshMS), row.lost, row.refused,
  row.possiblyLost, row.unreported, row.late, seconds(row.latestMS), row.damaged, row.misrouted, row.result.join(", "),
];

/** Writes the analysis as Markdown. All times are in seconds. */
export function report(analysis) {
  const parts = ["## Deadlines", "", table(
    ["Pair and situation", "Deadline", "Worst", "Lost", "Checked", "Failed", "Result"],
    analysis.rules.map(rule => [
      rule.text, seconds(rule.deadlineMS), seconds(rule.worstMS), rule.lost, rule.checked, rule.failed, rule.result,
    ]),
  ), ""];
  const offsets = analysis.clocks.map(clock => `${clock.host} ${clock.offsetMS} ± ${clock.errorMS}`).join(", ");
  parts.push(`- Clock offsets in ms: ${offsets || "not measured"}.`);
  if (!analysis.clocksAgree) parts.push("- **The clocks differ too much.** Only silence and loss count.");
  parts.push(`- Hosts that needed a restart: ${analysis.restarted.map(mark => mark.host).join(", ") || "none"}.`);
  const nonzero = counts => Object.entries(counts).filter(([, count]) => count > 0)
    .map(([host, count]) => `${host} ${count}`).join(", ") || "none";
  parts.push(`- Payloads on the Channel of the receiving host itself: ${nonzero(analysis.unattributed)}.`);
  parts.push(`- Gaps that the receive queue of a host reported: ${nonzero(analysis.receiveDrops)}.`);
  parts.push(`- Messages that a probe dropped itself, which is no loss of Zenoh: ${nonzero(analysis.streamDrops)}.`);
  if (!analysis.complete) parts.push("- **The run ended early.** It has no end mark.");
  parts.push(`- All deadlines met: **${qualifies(analysis) ? "yes" : "no"}**.`, "");

  for (const id of new Set(analysis.rows.map(row => row.window))) {
    for (const settled of [false, true]) {
      const rows = analysis.rows.filter(row => row.window === id && (row.rule === "settled") === settled);
      if (rows.length === 0) continue;
      // A quiet time needs no row for each of the pairs that met the deadline.
      const shown = settled ? rows.filter(row => row.result[0] !== "pass") : rows;
      parts.push(`## ${settled ? "After " : ""}${id}`, "");
      if (settled) parts.push(`${rows.length - shown.length} of ${rows.length} pairs met the healthy deadline.`, "");
      if (shown.length > 0) parts.push(table(PAIR_HEADER, shown.map(pairCells)), "");
    }
  }
  return parts.join("\n");
}

// MARK: - Command line

function readLines(file) {
  const lines = fs.readFileSync(file, "utf8").split("\n");
  return lines.flatMap((line, index) => {
    if (line === "") return [];
    try {
      return [JSON.parse(line)];
    } catch (error) {
      // SIGKILL can cut the last line of a process. The next process of that
      // host then goes on behind it, so no other line is at risk.
      process.stderr.write(`${file}:${index + 1}: skipped a broken line: ${error.message}\n`);
      return [];
    }
  });
}

/** Reads the output directory of run-faults.mjs. */
export function load(directory) {
  const marks = readLines(path.join(directory, "marks.jsonl"));
  const logs = fs.readdirSync(directory).filter(name => name.endsWith(".jsonl") && name !== "marks.jsonl").sort();
  return { marks, lines: logs.flatMap(name => readLines(path.join(directory, name))) };
}

function main(argv) {
  const overrides = {};
  const directories = [];
  let asJSON = false;
  for (let index = 0; index < argv.length; index += 1) {
    const option = /^--(healthy|link|host|client|move|clock)-ms$/.exec(argv[index]);
    if (option) {
      const value = Number(argv[index += 1]);
      if (!Number.isInteger(value) || value < 0) throw new Error(`${argv[index - 1]} needs a number of milliseconds`);
      overrides[option[1]] = value;
    } else if (argv[index] === "--json") asJSON = true;
    else if (argv[index].startsWith("--")) throw new Error(`unknown option ${argv[index]}`);
    else directories.push(argv[index]);
  }
  if (directories.length !== 1) throw new Error("name the output directory of one run");
  const { marks, lines } = load(directories[0]);
  const analysis = analyze(marks, lines, overrides);
  process.stdout.write(asJSON ? `${JSON.stringify(analysis, null, 2)}\n` : `${report(analysis)}\n`);
  return qualifies(analysis) ? 0 : 1;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (error) {
    process.stderr.write(`analyze-faults: ${error.message}\n`);
    process.exitCode = 2;
  }
}
