// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

const script = path.resolve(import.meta.dirname, "../checks/compare-core-api-release.py");
const released = { identifier: "s:S", declaration: "struct S", conformances: ["Swift.Error", "Swift.Sendable"] };

function compare(before, after) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "core-api-"));
  try {
    const files = [before, after].map((symbols, index) => {
      const file = path.join(directory, `${index}.json`);
      fs.writeFileSync(file, JSON.stringify({ products: [{ product: "Axoloty", symbols }] }));
      return file;
    });
    return spawnSync("python3", [script, "v1.0.0", ...files], { encoding: "utf8" });
  } finally {
    fs.rmSync(directory, { recursive: true });
  }
}

test("additions pass", () => {
  const extended = { ...released, conformances: [...released.conformances, "Swift.Hashable"] };
  assert.equal(compare([released], [extended, { identifier: "s:T", declaration: "struct T" }]).status, 0);
});

test("a release without recorded conformances passes", () => {
  const { conformances, ...legacy } = released;
  assert.equal(compare([legacy], [released]).status, 0);
});

test("removed symbols, changed declarations, and lost conformances fail", () => {
  for (const [after, message] of [
    [[], /removed or changed signature/],
    [[{ ...released, declaration: "final class S" }], /now: final class S/],
    [[{ ...released, conformances: ["Swift.Error"] }], /struct S no longer conforms to Swift\.Sendable/],
  ]) {
    const result = compare([released], after);
    assert.equal(result.status, 1);
    assert.match(result.stderr, message);
  }
});
