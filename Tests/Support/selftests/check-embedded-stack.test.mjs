// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import test from "node:test";

import { deepestChain, parseDisassembly } from "../checks/check-embedded-stack.mjs";

const functions = parseDisassembly(`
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
`);

test("frames include immediate and register adjustments", () => {
  assert.equal(functions.get("entry").frame, 32);
  assert.equal(functions.get("large").frame, 16 + 4096 - 256);
  assert.equal(functions.get("leaf").frame, 64);
});

test("the deepest chain follows direct calls and ends at recursion", () => {
  assert.deepEqual(deepestChain(functions, "entry"), { bytes: 32 + 3856 + 64, names: ["entry", "large", "leaf"] });
});

test("a missing entry point and an unknown frame size fail", () => {
  assert.throws(() => deepestChain(functions, "missing"), /entry point not found/);
  assert.throws(() => parseDisassembly("0 <f>:\n 0: sub sp, sp, a0"), /unknown frame size/);
});
