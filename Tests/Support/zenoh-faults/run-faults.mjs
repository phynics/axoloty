#!/usr/bin/env node
// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.
//
// Runs the fault matrix of docs/proposals/zenoh-network-qualification.md: starts
// one Examples/ZenohFaultProbe on each host, applies each fault, marks when it
// began and ended, and collects the output for analyze-faults.mjs.
//
// Usage: run-faults.mjs <layout.json> <matrix.json> <output directory>
//
// A layout names the hosts and how to reach them; dry-run.mjs writes one. Two
// functions depend on the kind of host: `hostCommand` and `packetDropCommand`.

import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execute = promisify(execFile);
const sleep = milliseconds => new Promise(resolve => { setTimeout(resolve, Math.max(0, milliseconds)); });
const log = text => process.stderr.write(`${new Date().toISOString()} ${text}\n`);

// MARK: - What a real run replaces

/** Quotes one argument for the shell that `ssh` starts on the remote host. */
export const quote = argument => `'${String(argument).replaceAll("'", "'\\''")}'`;

/**
 * The local command that runs `argv` on a host.
 *
 * A host runs its probe in one of four places: a container on this machine
 * (`container`), a machine that `ssh` reaches without a password prompt (`ssh`,
 * for example `"user@host"`), a container on such a machine (both), or this
 * machine itself (`local: true`). The controller only uses standard input,
 * standard output and the exit status. The probes write their logs on their
 * own host, so a fault cannot hold them up.
 */
export function hostCommand(host, argv) {
  const command = host.container ? ["docker", "exec", "-i", host.container, ...argv] : argv;
  if (host.ssh) {
    if (host.ssh.startsWith("-")) throw new Error(`host ${host.name} has an ssh target that starts with "-"`);
    // One shared connection for each host: a fault must not wait for a login.
    return [
      "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
      "-o", "ControlMaster=auto", "-o", "ControlPersist=120", "-o", "ControlPath=~/.ssh/axoloty-faults-%C",
      "--", host.ssh, command.map(quote).join(" "),
    ];
  }
  if (host.container || host.local === true) return command;
  throw new Error(`host ${host.name} has no container, no ssh target and is not local`);
}

// The anchor must be under "com.apple/": the default rule set of macOS only
// evaluates anchors below that name, and the controller does not change it.
const pfAnchor = "com.apple/axoloty_faults";
const pfToken = "/tmp/axoloty-faults.pf-token";

/**
 * The command that starts or stops dropping all packets between a host and
 * `peerAddress`.
 *
 * With `filter: "nft"` (the default) it owns one nftables table, and with
 * `filter: "pf"` one pf anchor on a Mac, so it never touches another rule. pf
 * is enabled with a reference that the release gives back, so a Mac on which
 * pf was off is off again afterwards. `sudo: true` runs the tool through
 * `sudo -n`, which needs a rule without a password for `nft` or `pfctl`.
 */
export function packetDropCommand({ peerAddress, filter = "nft", nft = "nft", sudo = false }, isDropping) {
  const root = sudo ? ["sudo", "-n"] : [];
  const family = { 4: "ip", 6: "ip6" }[net.isIP(peerAddress)];
  if (!family) throw new Error(`link.peerAddress ${peerAddress} is not an IP address`);
  if (filter === "pf") {
    const pfctl = [...root, "pfctl", "-q"].join(" ");
    if (!isDropping) {
      return ["sh", "-c", [
        `${pfctl} -a ${pfAnchor} -F rules`,
        `if [ -s ${pfToken} ]; then ${pfctl} -X "$(cat ${pfToken})"; rm -f ${pfToken}; fi`,
      ].join("; ")];
    }
    const rules = `block drop quick from ${peerAddress} to any\\nblock drop quick from any to ${peerAddress}\\n`;
    return ["sh", "-c", [
      `printf '${rules}' | ${pfctl} -a ${pfAnchor} -f -`,
      `{ [ -s ${pfToken} ] || ${[...root, "pfctl"].join(" ")} -E 2>&1 | sed -n 's/^Token : //p' > ${pfToken}; }`,
    ].join(" && ")];
  }
  if (filter !== "nft") throw new Error(`link.filter ${filter} is neither "nft" nor "pf"`);
  const name = "inet axoloty_faults";
  if (!isDropping) return [...root, nft, `delete table ${name}`];
  return [...root, nft, [
    `table ${name} {`,
    `chain input { type filter hook input priority -300; ${family} saddr ${peerAddress} drop; };`,
    `chain output { type filter hook output priority -300; ${family} daddr ${peerAddress} drop; };`,
    "}",
  ].join(" ")];
}

// MARK: - Hosts

async function onHost(host, argv, timeout = 30_000) {
  const [command, ...rest] = hostCommand(host, argv);
  const { stdout } = await execute(command, rest, { timeout, maxBuffer: 512 * 1024 * 1024 });
  return stdout;
}

const onHostShell = (host, script, ...parameters) => onHost(host, ["sh", "-c", script, "sh", ...parameters]);

/** The arguments of the probe for one host, which reads all other hosts. */
export function probeArguments(host, hosts) {
  return [
    "run", "--name", host.name, "--role", host.role,
    ...(host.listen ?? []).flatMap(endpoint => ["--listen", endpoint]),
    ...(host.connect ?? []).flatMap(endpoint => ["--connect", endpoint]),
    ...hosts.filter(other => other.name !== host.name).flatMap(other => ["--sender", other.name]),
    "--payload", String(host.payloadBytes ?? 200), "--rate", String(host.rate ?? 10),
  ];
}

/**
 * Finds the entry point that a client uses, from its open TCP connections.
 *
 * The public API reports the number of links but not their addresses. This reads
 * /proc and therefore works on Linux only. Elsewhere the answer is null, and the
 * analysis then treats the pairs of this client as touched by the fault.
 */
export function connectedEntryPoint(tcpTable, entryPoints) {
  const remotes = tcpTable.split("\n").map(line => line.trim().split(/\s+/))
    .filter(fields => fields[3] === "01").map(fields => fields[2].toUpperCase());
  const used = entryPoints.filter(({ address, port = 7447 }) => {
    if (net.isIP(address) !== 4) return false;
    const hex = [...address.split(".")].reverse().map(part => Number(part).toString(16).padStart(2, "0")).join("");
    const suffix = `${hex}:${port.toString(16).padStart(4, "0")}`.toUpperCase();
    return remotes.some(remote => remote.endsWith(suffix));
  });
  return used.length === 1 ? used[0].name : null;
}

/** Checks a matrix against a layout before anything starts. */
export function checkMatrix(matrix, layout) {
  const names = new Set(layout.hosts.map(host => host.name));
  if (names.size !== layout.hosts.length) throw new Error("two hosts of the layout have the same name");
  for (const fault of matrix.faults) {
    if (!["drop", "kill", "restarts", "stop", "move"].includes(fault.kind)) throw new Error(`unknown fault ${fault.kind}`);
    const hosts = fault.hosts ?? (fault.host ? [fault.host] : []);
    if (fault.kind !== "drop" && hosts.length === 0) throw new Error(`fault ${fault.kind} names no host`);
    for (const host of hosts) if (!names.has(host)) throw new Error(`fault ${fault.kind} names ${host}, which is not in the layout`);
    if (fault.kind === "drop" && !(layout.link && names.has(layout.link.host))) throw new Error("the layout has no link to drop");
    if (fault.kind === "move" && !fault.lan) throw new Error("a move needs the new lan");
  }
}

class Controller {
  constructor(layout, matrix, output) {
    this.layout = layout;
    this.matrix = matrix;
    this.output = output;
    this.hosts = new Map(layout.hosts.map(host => [host.name, host]));
    this.pids = new Map();
    this.isDropping = false;
    this.isEnding = false;
    this.lastChange = Promise.resolve();
    // A directory of its own for each run, so that no old log is collected.
    this.logDirectory = `${layout.logDirectory ?? "/tmp/zenoh-fault-probe"}/${Date.now()}`;
  }

  mark(type, fields = {}) {
    const mark = { type, atMS: Date.now(), ...fields };
    fs.appendFileSync(path.join(this.output, "marks.jsonl"), `${JSON.stringify(mark)}\n`);
    return mark;
  }

  start(name) {
    return this.change(() => this.launch(name));
  }

  /**
   * Runs a step that the cleanup must undo. After an interruption, the fault in
   * progress goes on in the background and must not start anything again.
   */
  change(step) {
    if (this.isEnding) throw new Error("the run is ending");
    this.lastChange = step();
    return this.lastChange;
  }

  async launch(name) {
    const host = this.hosts.get(name);
    const environment = Object.entries({ ...this.layout.environment, ...host.environment }).map(([key, value]) => `${key}=${value}`);
    const pid = await onHostShell(
      host,
      'directory=$1; shift; mkdir -p "$directory" && cd "$directory" && { nohup env "$@" >>probe.jsonl 2>>probe.err </dev/null & echo $!; }',
      this.logDirectory, ...environment, this.layout.probe, ...probeArguments(host, this.layout.hosts),
    );
    if (!/^\d+\s*$/.test(pid)) throw new Error(`no process identifier from ${name}: ${pid}`);
    this.pids.set(name, pid.trim());
  }

  /** Signals the probe of a host, and only if its process still is that probe. */
  async signal(name, signal) {
    await onHostShell(
      this.hosts.get(name),
      'case "$(ps -ww -o args= -p "$2")" in *" run --name $3 "*) kill "-$1" "$2" ;; *) exit 1 ;; esac',
      signal, this.pids.get(name), name,
    );
  }

  async isRunning(name) {
    try {
      await this.signal(name, "0");
      return true;
    } catch {
      return false;
    }
  }

  /**
   * Measures how far the clock of a host is ahead of this machine. The probe
   * answers over one open connection. The exchange with the shortest way there
   * and back gives the value, and half of that time is its possible error.
   */
  async measureClock(name, phase) {
    const host = this.hosts.get(name);
    const environment = Object.entries({ ...this.layout.environment, ...host.environment }).map(([key, value]) => `${key}=${value}`);
    const [command, ...rest] = hostCommand(host, ["env", ...environment, this.layout.probe, "clock"]);
    const child = spawn(command, rest, { stdio: ["pipe", "pipe", "inherit"] });
    const failure = new Promise((_, reject) => { child.once("error", reject); });
    const answers = readline.createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    let best;
    try {
      for (let round = 0; round < 10; round += 1) {
        const sent = performance.now();
        const sentMS = Date.now();
        child.stdin.write("\n");
        const answer = await Promise.race([answers.next(), failure, sleep(30_000).then(() => ({ done: true }))]);
        if (answer.done) throw new Error(`no clock answer from ${name}`);
        const tripMS = performance.now() - sent;
        if (!best || tripMS < best.tripMS) best = { tripMS, offsetMS: Number(answer.value) - (sentMS + tripMS / 2) };
      }
    } finally {
      child.stdin.end();
    }
    this.mark("clock", {
      host: name, phase, offsetMS: Math.round(best.offsetMS), errorMS: Math.ceil(best.tripMS / 2) + 1,
    });
  }

  async clientEntryPoints() {
    const entryPoints = this.layout.hosts.filter(host => host.role === "entry-point");
    const clients = this.layout.hosts.filter(host => host.role === "client");
    return Object.fromEntries(await Promise.all(clients.map(async host => {
      const connections = await onHostShell(host, "cat /proc/net/tcp /proc/net/tcp6 2>/dev/null || true");
      return [host.name, connectedEntryPoint(connections, entryPoints)];
    })));
  }

  async setPacketDrop(isDropping) {
    const { link } = this.layout;
    const apply = () => onHost(this.hosts.get(link.host), packetDropCommand(link, isDropping));
    if (isDropping) {
      // Set first: if the command fails halfway, the cleanup still removes the rule.
      await this.change(() => {
        this.isDropping = true;
        return apply();
      });
    } else {
      await apply();
      this.isDropping = false;
    }
  }

  async kill(name, id) {
    if (await this.isRunning(name)) await this.signal(name, "KILL");
    else this.markEnded(name, id);
  }

  /** A probe ends by itself only if its runtime can no longer be used. */
  markEnded(name, id) {
    log(`${name} ended by itself, starting it again`);
    this.mark("restart-needed", { host: name, id });
  }

  /** Applies one fault and returns what it did, with the time of each step. */
  async apply(fault, id) {
    const act = async (host, begin, seconds, end) => {
      const clientEntryPoints = await this.clientEntryPoints();
      const fromMS = Date.now();
      await begin();
      // A message can still pass between fromMS and this time.
      const beganMS = Date.now();
      await sleep(seconds * 1_000);
      await end();
      return { ...(host ? { host } : {}), fromMS, beganMS, toMS: Date.now(), clientEntryPoints };
    };
    const kill = (host, seconds) => act(host, () => this.kill(host, id), seconds, () => this.start(host));
    switch (fault.kind) {
      case "drop":
        return [await act(null, () => this.setPacketDrop(true), fault.seconds, () => this.setPacketDrop(false))];
      case "kill":
        return [await kill(fault.host, fault.seconds)];
      case "stop":
        return [await act(fault.host, () => this.signal(fault.host, "STOP"), fault.seconds, () => this.signal(fault.host, "CONT"))];
      case "restarts": {
        const actions = [];
        const beganMS = Date.now();
        for (let index = 0; index < fault.count; index += 1) {
          await sleep(beganMS + index * fault.everySeconds * 1_000 - Date.now());
          actions.push(await kill(fault.hosts[index % fault.hosts.length], 0));
        }
        return actions;
      }
      case "move": {
        const action = await act(
          fault.host,
          () => confirm(`Take ${fault.host} off its network now, then press Enter.`), 0,
          () => confirm(`Connect ${fault.host} to LAN ${fault.lan}. Press Enter as soon as it has an address.`),
        );
        return [{ ...action, lan: fault.lan }];
      }
      default: throw new Error(`unknown fault ${fault.kind}`);
    }
  }

  async settle(id) {
    const fromMS = Date.now();
    await sleep(this.matrix.settleSeconds * 1_000);
    this.mark("settled", { id, fromMS, toMS: Date.now() });
    for (const name of this.hosts.keys()) {
      if (await this.isRunning(name)) continue;
      this.markEnded(name, id);
      await this.start(name);
    }
  }

  async run() {
    this.mark("run", { layout: this.layout, matrix: this.matrix });
    for (const name of this.hosts.keys()) await this.measureClock(name, "start");
    for (const name of this.hosts.keys()) await this.start(name);
    log(`started ${this.hosts.size} hosts`);
    await sleep(this.matrix.warmUpSeconds * 1_000);
    await this.settle("start");
    for (let round = 1; round <= this.matrix.repeat; round += 1) {
      for (const fault of this.matrix.faults) {
        const target = fault.kind === "restarts" ? `${fault.count} times` : [fault.host, `${fault.seconds ?? 0} s`].filter(Boolean).join(" ");
        const id = `${fault.kind} ${target}, run ${round}`;
        log(id);
        const actions = await this.apply(fault, id);
        this.mark("fault", { id, kind: fault.kind, fromMS: actions[0].fromMS, toMS: actions.at(-1).toMS, actions });
        await sleep(this.matrix.recoverySeconds * 1_000);
        await this.settle(id);
      }
    }
    for (const name of this.hosts.keys()) await this.measureClock(name, "end");
    this.mark("end");
  }

  /** Undoes everything on the hosts and fetches the logs, also after a failure. */
  async finish() {
    const problems = [];
    const attempt = async (what, step) => {
      try {
        await step();
      } catch (error) {
        problems.push(`${what}: ${error.message}`);
      }
    };
    this.isEnding = true;
    await Promise.allSettled([this.lastChange]);
    if (this.isDropping) await attempt("packet rule", () => this.setPacketDrop(false));
    for (const [name, host] of this.hosts) {
      if (!this.pids.has(name)) continue;
      // A stopped process does not see any other signal.
      if (await this.isRunning(name)) await attempt(`stop ${name}`, () => this.signal(name, "KILL"));
      await attempt(`log of ${name}`, async () => {
        for (const [file, extension] of [["probe.jsonl", "jsonl"], ["probe.err", "err"]]) {
          const text = await onHost(host, ["cat", `${this.logDirectory}/${file}`], 300_000);
          fs.writeFileSync(path.join(this.output, `${name}.${extension}`), text);
        }
      });
    }
    if (problems.length > 0) throw new Error(`could not clean up: ${problems.join("; ")}`);
  }
}

async function confirm(question) {
  if (!process.stdin.isTTY) throw new Error("a move needs an operator at a terminal");
  const prompt = readline.createInterface({ input: process.stdin, output: process.stderr });
  await new Promise(resolve => { prompt.question(`${question} `, resolve); });
  prompt.close();
}

/** Runs a matrix on a layout. The output directory must not exist yet. */
export async function runFaults(layout, matrix, output) {
  checkMatrix(matrix, layout);
  fs.mkdirSync(path.dirname(path.resolve(output)), { recursive: true });
  fs.mkdirSync(output);
  const controller = new Controller(layout, matrix, output);
  // The first signal ends the run, but the hosts are still cleaned up.
  const interrupted = new Promise((_, reject) => {
    for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => reject(new Error(`ended by ${signal}`)));
  });
  const errors = [];
  for (const step of [() => Promise.race([controller.run(), interrupted]), () => controller.finish()]) {
    try {
      await step();
    } catch (error) {
      errors.push(error.message);
    }
  }
  if (errors.length > 0) throw new Error(errors.join("; "));
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [layout, matrix, output, ...rest] = process.argv.slice(2);
  if (!output || rest.length > 0) {
    process.stderr.write("usage: run-faults.mjs <layout.json> <matrix.json> <output directory>\n");
    process.exit(2);
  }
  const read = file => JSON.parse(fs.readFileSync(file, "utf8"));
  try {
    await runFaults(read(layout), read(matrix), output);
    process.exit(0);
  } catch (error) {
    process.stderr.write(`run-faults: ${error.message}\n`);
    process.exit(1);
  }
}
