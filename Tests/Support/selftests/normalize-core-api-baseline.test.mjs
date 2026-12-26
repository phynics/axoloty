// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

const script = path.resolve(import.meta.dirname, "../checks/normalize-core-api-baseline.py");

function normalize(declaration) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "api-baseline-"));
  try {
    const output = path.join(directory, "baseline.json");
    fs.writeFileSync(path.join(directory, "AxolotyZenoh.symbols.json"), JSON.stringify({
      module: { name: "AxolotyZenoh" },
      symbols: [{
        accessLevel: "public",
        identifier: { precise: "s:S" },
        names: { title: "next()" },
        kind: { identifier: "swift.method" },
        declarationFragments: declaration.map((spelling) => ({ spelling })),
      }],
      relationships: [],
    }));
    const result = spawnSync("python3", [script, "zenoh", directory, output], { encoding: "utf8" });
    assert.equal(result.status, 0, result.stderr);
    return JSON.parse(fs.readFileSync(output, "utf8")).products[0].symbols[0].declaration;
  } finally {
    fs.rmSync(directory, { recursive: true });
  }
}

test("the ABI attributes of the Swift 6.4.4 standard library are not part of the API", () => {
  const source = "mutating func next() async throws(Self.Failure) -> Self.Element?";
  assert.equal(normalize([
    "@abi", "(", "func next_exported() async throws(Self.Failure) -> Self.Element?", ") ",
    "@export", "(implementation) ", source,
  ]), source);
});

test("other attributes stay", () => {
  for (const declaration of [
    "@MainActor func next()",
    "@discardableResult func next() -> Int",
    "func next(body: @escaping () -> Void)",
  ]) {
    assert.equal(normalize([declaration]), declaration);
  }
});
