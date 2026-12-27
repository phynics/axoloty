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

// Measured with Swift 6.4.4 for StaticRuntime<2, 512>, plus about 2 %. The
// values of each release are in docs/performance-budgets.md.
export const limits = {
  axoloty_stack_probe_receive: 17_600,
  axoloty_stack_probe_send: 18_000,
  axoloty_stack_probe_drain: 14_000,
};

/**
 * Reads frame sizes and direct calls from `llvm-objdump -t -dr` output.
 *
 * Returns a map from each function name to its definitions. A definition ends
 * at the size in the symbol table: `ld -r` keeps one name for a function that
 * several objects define, but it keeps the code of every copy. The code of the
 * other copies has no symbol and must not count for the function before it.
 */
export function parseDisassembly(text) {
  const functions = new Map();
  const definitions = new Map();
  let current;
  let registers = new Map();
  for (const line of text.split("\n")) {
    let match;
    if ((match = /^([0-9a-f]+) .{6}F \S+\t([0-9a-f]+) (?:\.\w+ )?(\S+)$/.exec(line))) {
      const start = parseInt(match[1], 16);
      const size = parseInt(match[2], 16);
      if (size === 0) continue;
      // Symbols at one address are names of the same code.
      const definition = definitions.get(start) ?? { end: start + size, frame: 0, calls: new Set() };
      definitions.set(start, definition);
      functions.set(match[3], [...(functions.get(match[3]) ?? []), definition]);
      continue;
    }
    if (!(match = /^\s*([0-9a-f]+):\s/.exec(line))) continue;
    const address = parseInt(match[1], 16);
    if (definitions.has(address) && definitions.get(address) !== current) {
      current = definitions.get(address);
      registers = new Map();
    }
    if (!current || address >= current.end) {
      current = undefined;
      continue;
    }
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

/**
 * Returns the direct call chain from `entry` with the largest frame sum. For a
 * local name with several definitions, it uses the one with the deepest chain.
 */
export function deepestChain(functions, entry) {
  const known = new Map();
  const deepest = (names, active) => {
    let best = { bytes: 0, frames: [] };
    for (const name of names) {
      for (const definition of functions.get(name) ?? []) {
        if (active.has(definition)) continue;
        const chain = visit(name, definition, active);
        if (chain.bytes > best.bytes) best = chain;
      }
    }
    return best;
  };
  const visit = (name, definition, active) => {
    if (known.has(definition)) return known.get(definition);
    const best = deepest(definition.calls, new Set([...active, definition]));
    const { frame } = definition;
    const result = { bytes: frame + best.bytes, frames: [{ name, frame }, ...best.frames] };
    known.set(definition, result);
    return result;
  };
  if (!functions.has(entry)) throw new Error(`entry point not found: ${entry}`);
  return deepest([entry], new Set());
}

function run(command, args) {
  const result = spawnSync(command, args, { encoding: "utf8", maxBuffer: 1 << 30 });
  if (result.status !== 0) throw new Error(`${command} failed: ${result.error?.message ?? result.stderr}`);
  return result.stdout;
}

export function main(args = process.argv.slice(2)) {
  const functions = parseDisassembly(run("llvm-objdump", ["-t", "-dr", "--no-show-raw-insn", args[0]]));
  let status = 0;
  for (const [entry, limit] of Object.entries(limits)) {
    const chain = deepestChain(functions, entry);
    console.log(`  ${entry}: ${chain.bytes} of ${limit} bytes of stack`);
    if (chain.bytes <= limit) continue;
    status = 1;
    console.error(`FAIL: ${entry} needs ${chain.bytes} bytes of stack, the limit is ${limit}. Frames:`);
    const names = run("swift", ["demangle", "-simplified", "-compact", ...chain.frames.map(({ name }) => name)]).trimEnd().split("\n");
    chain.frames.forEach(({ frame }, index) => console.error(`  ${frame} ${names[index]}`));
  }
  return status;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) process.exitCode = main();
