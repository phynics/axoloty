// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import test from "node:test";

import { deepestChain, parseDisassembly } from "../checks/check-embedded-stack.mjs";

const functions = parseDisassembly(`
SYMBOL TABLE:
00000000 g     F .text	00000020 .protected entry
00000020 g     F .text	00000010 small
00000020 g     F .text	00000010 .hidden small_alias
00000030 g     F .text	00000020 large
00000040 l       .text	00000000 .LBB2_1
00000050 l     F .text	00000008 leaf
00000060 l     F .text	00000004 leaf

Disassembly of section .text:

00000000 <entry>:
       0: addi    sp, sp, -0x20
       4: auipc   ra, 0x0
                  00000004:  R_RISCV_CALL_PLT     small
       c: auipc   ra, 0x0
                  0000000c:  R_RISCV_CALL_PLT     large
      14: auipc   ra, 0x0
                  00000014:  R_RISCV_CALL_PLT     memcpy
      1c: addi    sp, sp, 0x20

00000020 <small>:
      20: addi    sp, sp, -0x7f0

00000030 <large>:
      30: addi    sp, sp, -0x10
      34: lui     t0, 0x1
      38: addi    t0, t0, -0x100
      3c: sub     sp, sp, t0
00000040 <.LBB2_1>:
      40: auipc   ra, 0x0
                  00000040:  R_RISCV_CALL_PLT     entry
      48: auipc   ra, 0x0
                  00000048:  R_RISCV_CALL_PLT     leaf

00000050 <leaf>:
      50: li      t1, 0x40
      54: sub     sp, sp, t1
      58: addi    sp, sp, -0x700
                  00000058:  R_RISCV_CALL_PLT     small

00000060 <leaf>:
      60: addi    sp, sp, -0x10
`);
const frames = (name) => functions.get(name).map(({ frame }) => frame);

test("frames include immediate and register adjustments", () => {
  assert.deepEqual(frames("entry"), [32]);
  assert.deepEqual(frames("large"), [16 + 4096 - 256]);
});

test("code after the end of a symbol does not count for the symbol", () => {
  assert.equal(frames("leaf")[0], 64);
  assert.equal(functions.get("leaf")[0].calls.size, 0);
});

test("definitions with one name stay separate, and names of one address share a frame", () => {
  assert.deepEqual(frames("leaf"), [64, 16]);
  assert.deepEqual(frames("small_alias"), frames("small"));
});

test("the deepest chain follows direct calls and ends at recursion", () => {
  const { bytes, frames } = deepestChain(functions, "entry");
  assert.equal(bytes, 32 + 3856 + 64);
  assert.deepEqual(frames.map(({ name }) => name), ["entry", "large", "leaf"]);
});

test("a missing entry point and an unknown frame size fail", () => {
  assert.throws(() => deepestChain(functions, "missing"), /entry point not found/);
  assert.throws(() => parseDisassembly("00000000 g     F .text\t00000004 f\n0 <f>:\n 0: sub sp, sp, a0"), /unknown frame size/);
});
