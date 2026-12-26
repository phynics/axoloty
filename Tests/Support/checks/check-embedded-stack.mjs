#!/usr/bin/env node
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Fails when an entry point of the static runtime needs more stack than its
// limit. The input is the partial link of `embedded-stack-probe.swift` with
// the CBOR-only Core modules. The result is the largest sum of fixed frames
// along direct calls. Indirect calls and library functions are not included,
// so the values compare builds and are not a complete device budget.
//
// Usage: check-embedded-stack.mjs <linked.o>

import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

// Measured with Swift 6.4.4 for StaticRuntime<2, 512>, plus about 2 %. In
// 1.0.1, before the copies of #1359, these were 28,240, 19,360 and 25,344.
export const limits = {
  axoloty_stack_probe_receive: 26_500,
  axoloty_stack_probe_send: 28_000,
  axoloty_stack_probe_drain: 19_300,
};

/** Reads frame sizes and direct calls from `llvm-objdump -dr` output. */
export function parseDisassembly(text) {
  const functions = new Map();
  let current;
  let registers = new Map();
  for (const line of text.split("\n")) {
    const symbol = /^[0-9a-f]+ <(.+)>:$/.exec(line);
    if (symbol) {
      if (symbol[1].startsWith(".L")) continue;
      current = functions.get(symbol[1]) ?? { frame: 0, calls: new Set() };
      functions.set(symbol[1], current);
      registers = new Map();
      continue;
    }
    if (!current) continue;
    let match;
    if ((match = /\blui\s+(\w+), (\w+)/.exec(line))) {
      registers.set(match[1], Number(match[2]) * 4096);
    } else if ((match = /\bli\s+(\w+), (-?)(\w+)/.exec(line))) {
      registers.set(match[1], Number(match[3]) * (match[2] ? -1 : 1));
    } else if ((match = /\baddi\s+(\w+), (\w+), (-?)(\w+)/.exec(line))) {
      const value = Number(match[4]) * (match[3] ? -1 : 1);
      if (match[1] !== "sp") registers.set(match[1], (registers.get(match[2]) ?? 0) + value);
      else if (match[2] === "sp" && value < 0) current.frame -= value;
    } else if ((match = /\bsub\s+sp, sp, (\w+)/.exec(line))) {
      if (!registers.has(match[1])) throw new Error(`unknown frame size: ${line.trim()}`);
      current.frame += registers.get(match[1]);
    } else if ((match = /R_RISCV_(?:CALL|CALL_PLT|JAL|PLT32)\s+(\S+)/.exec(line))) {
      current.calls.add(match[1]);
    }
  }
  return functions;
}

/** Returns the direct call chain from `entry` with the largest frame sum. */
export function deepestChain(functions, entry) {
  const known = new Map();
  const visit = (name, active) => {
    if (known.has(name)) return known.get(name);
    const { frame, calls } = functions.get(name);
    let best = { bytes: 0, names: [] };
    for (const callee of calls) {
      if (!functions.has(callee) || active.has(callee)) continue;
      const chain = visit(callee, new Set([...active, callee]));
      if (chain.bytes > best.bytes) best = chain;
    }
    const result = { bytes: frame + best.bytes, names: [name, ...best.names] };
    known.set(name, result);
    return result;
  };
  if (!functions.has(entry)) throw new Error(`entry point not found: ${entry}`);
  return visit(entry, new Set([entry]));
}

function run(command, args) {
  const result = spawnSync(command, args, { encoding: "utf8", maxBuffer: 1 << 30 });
  if (result.status !== 0) throw new Error(`${command} failed: ${result.error?.message ?? result.stderr}`);
  return result.stdout;
}

export function main(args = process.argv.slice(2)) {
  const functions = parseDisassembly(run("llvm-objdump", ["-dr", "--no-show-raw-insn", args[0]]));
  let status = 0;
  for (const [entry, limit] of Object.entries(limits)) {
    const chain = deepestChain(functions, entry);
    console.log(`  ${entry}: ${chain.bytes} of ${limit} bytes of stack`);
    if (chain.bytes <= limit) continue;
    status = 1;
    console.error(`FAIL: ${entry} needs ${chain.bytes} bytes of stack, the limit is ${limit}. Frames:`);
    const names = run("swift", ["demangle", "-simplified", "-compact", ...chain.names]).trimEnd().split("\n");
    chain.names.forEach((name, index) => console.error(`  ${functions.get(name).frame} ${names[index]}`));
  }
  return status;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) process.exitCode = main();
