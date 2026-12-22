// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { parseMakeTargets } from "../validate-test-tiers.mjs";

function recipe(makefile, target) {
  const match = new RegExp(`^${target}:[^\\n]*\\n((?:\\t[^\\n]*\\n)+)`, "m").exec(makefile);
  assert.ok(match, `missing Make target: ${target}`);
  return match[1];
}

function swiftCodeBlockAfter(document, marker) {
  const markerIndex = document.indexOf(marker);
  assert.notEqual(markerIndex, -1, `missing documentation marker: ${marker}`);
  const match = /```swift\n([\s\S]*?)\n```/.exec(document.slice(markerIndex));
  assert.ok(match, `missing Swift code block after: ${marker}`);
  return match[1];
}

function advertisedHelpEntries(output) {
  return output.split(/\r?\n/).filter(line => line.startsWith("make ")).map(line => {
    const separator = line.search(/\s{2,}/);
    assert.ok(separator > 0, `help entry has no description: ${line}`);
    const invocation = line.slice("make ".length, separator).trim();
    const description = line.slice(separator).trim();
    return { target: invocation.split(/\s+/, 1)[0], description };
  });
}

test("make help advertises only declared, documented targets", () => {
  const result = spawnSync("make", ["--no-print-directory", "help"], { encoding: "utf8" });
  assert.equal(result.status, 0, `make help failed: ${result.stderr}`);
  const entries = advertisedHelpEntries(result.stdout);
  const targets = parseMakeTargets("Makefile");
  const names = new Set();
  for (const entry of entries) {
    assert.ok(!names.has(entry.target), `make help documents ${entry.target} more than once`);
    names.add(entry.target);
    assert.ok(targets.has(entry.target), `make help advertises undeclared target: ${entry.target}`);
    assert.match(entry.description, /\S/, `make help has no documentation for ${entry.target}`);
  }
  assert.ok(entries.length > 0, "make help must document at least one target");
});

test("principal Make workflows use the canonical tooling entry points", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  const advertisedTargets = [...makefile.matchAll(/'make ([A-Za-z0-9-]+)/g)].map((match) => match[1]);
  for (const target of advertisedTargets) {
    assert.match(makefile, new RegExp(`^${target}:[^\\n]*$`, "m"), `${target} is advertised but has no Make rule`);
  }
  for (const target of ["verify", "verify-ci", "test-one", "test-tier", "explain"]) {
    assert.match(recipe(makefile, target), /(?:\.devcontainer\/run\.sh.*axoloty-tool|\$\(MAKE\).*\baxoloty-tool\b)/, `${target} must run axoloty-tool in the pinned container`);
  }
  for (const target of [
    "check",
    "test-tooling",
    "wire-codec-test",
    "test-communication",
    "test-observation-linux",
    "test-fast",
    "ci-fast",
    "test-wire-all",
    "broker",
    "broker-stop",
    "embedded-mqtt-test",
    "check-static-io-macro-embedded",
    "check-embedded-swift",
  ]) {
    assert.doesNotMatch(makefile, new RegExp(`^${target}:`, "m"), `${target} should not remain a Make target`);
  }

  for (const target of [
    "test-axoloty-wire-independent-resolution",
    "test-axoloty-wire-distribution",
  ]) {
    assert.match(makefile, new RegExp(`^${target}:.*\\bimage\\b`, "m"), `${target} must establish the dev image`);
  }

  for (const target of [
    "embedded-toolchain-doctor",
    "embedded-swift-build",
    "check-embedded-swift-linker",
    "hardware-check",
    "hardware-require",
    "checkpoint-hardware",
    "embedded-consumer-proof-build",
    "embedded-device-smoke",
    "benchmark-wire-device",
  ]) {
    assert.doesNotMatch(makefile, new RegExp(`^${target}:`, "m"), `${target} must be removed with the migrated firmware`);
  }
});

test("decoder-context diagnostic distinguishes matching, clean, and invalid input", () => {
  const checker = "Tests/Support/checks/check-decoder-context-diagnostic.sh";
  const missing = spawnSync("sh", [checker, path.join(os.tmpdir(), `axoloty-missing-${process.pid}`)], { encoding: "utf8" });
  assert.equal(missing.status, 2, missing.stderr);

  const matchingPath = path.join(os.tmpdir(), `axoloty-matching-${process.pid}.log`);
  const cleanPath = path.join(os.tmpdir(), `axoloty-clean-${process.pid}.log`);
  const unreadablePath = path.join(os.tmpdir(), `axoloty-unreadable-${process.pid}`);
  fs.writeFileSync(matchingPath, "Source/Common/Decoder+Context.swift:42: warning\n  type 'Any' does not conform to the 'Sendable' protocol\n");
  fs.writeFileSync(cleanPath, "build completed without diagnostics\\n");
  fs.mkdirSync(unreadablePath);
  try {
    const matching = spawnSync("sh", [checker, matchingPath], { encoding: "utf8" });
    assert.equal(matching.status, 1, matching.stderr);
    const clean = spawnSync("sh", [checker, cleanPath], { encoding: "utf8" });
    assert.equal(clean.status, 0, clean.stderr);
    const unreadable = spawnSync("sh", [checker, unreadablePath], { encoding: "utf8" });
    assert.equal(unreadable.status, 2, unreadable.stderr);
  } finally {
    fs.rmSync(matchingPath, { force: true });
    fs.rmSync(cleanPath, { force: true });
    fs.rmSync(unreadablePath, { recursive: true, force: true });
  }
});

test("retired broker wrapper is fully removed rather than a stub", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  assert.doesNotMatch(makefile, /^test:\s*$/m);
  assert.doesNotMatch(makefile, /make test is retired/);
});

test("direct test wrappers preserve the invocation resource namespace", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  assert.match(
    makefile,
    /AXOLOTY_RUN_CONTAINER_ENV_VARS := AXOLOTY_RUN_ID AXOLOTY_RUNS_DIR WIRE_OUTPUT_DIR AXOLOTY_RESOURCE_LEASE_ROOT AXOLOTY_CHECK_CONCURRENCY/,
  );
  assert.match(
    recipe(makefile, "test-one"),
    /CONTAINER_ENV_VARS="\$\(AXOLOTY_RUN_CONTAINER_ENV_VARS\)"/,
    "test-one must forward run-scoped values into the project container",
  );
  // test-tier reaches the container through axoloty-tool, which forwards the
  // same run-scoped namespace by reference rather than respelling the list.
  assert.match(recipe(makefile, "test-tier"), /\$\(MAKE\).*\baxoloty-tool\b/s);
  assert.match(
    recipe(makefile, "axoloty-tool"),
    /CONTAINER_ENV_VARS="[^"]*\$\(AXOLOTY_RUN_CONTAINER_ENV_VARS\)"/,
    "axoloty-tool must forward run-scoped values into the project container",
  );
  assert.match(
    recipe(makefile, "explain"),
    /CONTAINER_ENV_VARS="AXOLOTY_OUTPUT AXOLOTY_CHECK_CONCURRENCY"/,
    "explain must use the same scheduler override as tier execution",
  );
});

test("test-one forwards bounded Swift Testing repetition options", () => {
  const result = spawnSync("make", [
    "--no-print-directory", "-n", "test-one", "FILTER=flakyTest",
    "REPEAT=5", "REPEAT_UNTIL=fail", "CONTAINER_RUNTIME=docker",
  ], { encoding: "utf8" });
  assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
  assert.match(result.stdout, /repeat='5'/);
  assert.match(result.stdout, /repeat_until='fail'/);
  assert.match(result.stdout, /--maximum-repetitions "\$repeat"/);
  assert.match(result.stdout, /--repeat-until "\$repeat_until"/);
});

test("service wrappers forward an explicit MCP executable override", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  for (const target of ["serve-mcp", "serve-dev"]) {
    assert.match(
      recipe(makefile, target),
      /CONTAINER_ENV_VARS=AXOLOTY_MCP_EXECUTABLE/,
      `${target} must pass AXOLOTY_MCP_EXECUTABLE into the container`,
    );
  }
});

test("device and hardware wrappers left with the migrated firmware", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  for (const target of [
    "g1-bounded-runtime-device",
    "hardware-check",
    "hardware-require",
    "checkpoint-hardware",
    "embedded-swift-flash",
    "embedded-swift-test",
  ]) {
    assert.doesNotMatch(makefile, new RegExp(`^${target}:`, "m"), `${target} must not remain a Make target`);
  }
});

test("README package integration links both products by repository identity", () => {
  const readme = fs.readFileSync("README.md", "utf8");
  const packageIntegration = readme.slice(
    readme.indexOf("### Swift Package Manager"),
    readme.indexOf("### Minimal host example"),
  );
  assert.match(packageIntegration, /\.product\(name: "Axoloty", package: "axoloty"\)/);
  assert.match(packageIntegration, /\.product\(name: "AxolotyWire", package: "axoloty"\)/);
});

test("host consumer journey stays synchronized across source and documentation", () => {
  const fixture = fs.readFileSync("Tests/Support/fixtures/semver-consumer/AxolotyConsumer/main.swift", "utf8")
    .replace(/^\/\/ Copyright[^\n]*\n\n/, "")
    .trimEnd();
  const readme = swiftCodeBlockAfter(fs.readFileSync("README.md", "utf8"), "### Minimal host example");
  const docc = swiftCodeBlockAfter(fs.readFileSync("Source/Axoloty.docc/GettingStarted.md", "utf8"), "## Define and start a runtime");
  assert.equal(readme, fixture, "README host example must match the compiled consumer fixture");
  assert.equal(docc, fixture, "DocC host example must match the compiled consumer fixture");
});

test("docs generation forwards the hosting base path across the container boundary", () => {
  // run.sh forwards only names listed in CONTAINER_ENV_VARS, so exporting
  // DOC_HOSTING_BASE_PATH on the recipe line is not enough on its own.
  const target = recipe(fs.readFileSync("Makefile", "utf8"), "docs");
  assert.match(target, /DOC_HOSTING_BASE_PATH="\$\(DOC_HOSTING_BASE_PATH\)"/);
  assert.match(target, /CONTAINER_ENV_VARS=[^\n]*\bDOC_HOSTING_BASE_PATH\b/);

  const script = fs.readFileSync(".github/scripts/build-docs.sh", "utf8");
  assert.match(script, /--hosting-base-path \$\{DOC_HOSTING_BASE_PATH\}/);
  // The prepared renderer is only used when DocC is pointed at it.
  assert.match(script, /prepare-docc-renderer\.sh \.build\/docc-renderer/);
  assert.match(script, /DOCC_HTML_DIR=\/workspace\/\.build\/docc-renderer/);
});

test("release targets fail closed when the container env allowlist is unavailable", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  const helper = "Tests/Support/lib/tool-container-env.sh";
  {
    const target_recipe = recipe(makefile, "checkpoint");
    // The helper runs node on the host; an unchecked command substitution
    // would yield an empty allowlist and still run the release.
    assert.match(target_recipe, new RegExp(`container_env="\\$\\$\\(sh ${helper} release-checkpoint\\)" \\|\\| exit 1`));
    assert.match(target_recipe, /test -n "\$\$container_env" \|\| \{ echo/);
    assert.match(target_recipe, /AXOLOTY_TOOL_CONTAINER_ENV_VARS="\$\$container_env"/);
  }

  const missing = spawnSync("sh", [helper, "release-unknown"], { encoding: "utf8" });
  assert.equal(missing.status, 1, missing.stderr);
  assert.match(missing.stderr, /no allowlist for release-unknown/);
  assert.equal(missing.stdout, "");
});

test("checkpoint forwards an explicit consumer revision through its container allowlist", () => {
  const temporaryRoot = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-checkpoint-consumer-revision-"));
  const fixture = path.join(temporaryRoot, "checkout");
  const bin = path.join(temporaryRoot, "bin");
  const capture = path.join(temporaryRoot, "container-capture.txt");
  fs.mkdirSync(path.join(fixture, "Tests/Support/lib"), { recursive: true });
  fs.mkdirSync(path.join(fixture, ".devcontainer"), { recursive: true });
  fs.mkdirSync(bin);
  fs.copyFileSync("Makefile", path.join(fixture, "Makefile"));
  fs.copyFileSync("Tests/Support/lib/tool-container-env.sh", path.join(fixture, "Tests/Support/lib/tool-container-env.sh"));
  fs.copyFileSync("Tests/Support/test-tiers.json", path.join(fixture, "Tests/Support/test-tiers.json"));
  fs.writeFileSync(path.join(fixture, "VERSION"), "1.0.1\n");
  fs.writeFileSync(path.join(bin, "git"), "#!/bin/sh\ncase \"$1 $2\" in\n  'rev-parse HEAD') echo 1111111111111111111111111111111111111111 ;;\n  'rev-parse HEAD^{tree}') echo 2222222222222222222222222222222222222222 ;;\n  'status --porcelain') : ;;\n  *) exit 2 ;;\nesac\n");
  fs.writeFileSync(path.join(fixture, ".devcontainer/run.sh"), `#!/bin/sh
set -eu
printf 'argv=%s\\n' "$*" > "$AXOLOTY_TEST_CAPTURE"
found=0
for name in $CONTAINER_ENV_VARS; do
  if [ "$name" = AXOLOTY_CONSUMER_REVISION ]; then found=1; fi
done
if [ "$found" -eq 1 ]; then
  printf 'revision=%s\\n' "\${AXOLOTY_CONSUMER_REVISION-}" >> "$AXOLOTY_TEST_CAPTURE"
else
  printf 'revision=<not-allowlisted>\\n' >> "$AXOLOTY_TEST_CAPTURE"
fi
`);
  fs.chmodSync(path.join(bin, "git"), 0o755);
  fs.chmodSync(path.join(fixture, ".devcontainer/run.sh"), 0o755);

  const invoke = (revision) => {
    fs.rmSync(capture, { force: true });
    const args = ["--no-print-directory", "checkpoint", "AXOLOTY_DEVCONTAINER=1", `AXOLOTY_TEST_CAPTURE=${capture}`];
    if (revision !== undefined) args.push(`AXOLOTY_CONSUMER_REVISION=${revision}`);
    return spawnSync("make", args, {
      cwd: fixture,
      encoding: "utf8",
      env: {
        ...Object.fromEntries(Object.entries(process.env).filter(([name]) => name !== "AXOLOTY_CONSUMER_REVISION")),
        PATH: `${bin}${path.delimiter}${process.env.PATH}`,
      },
    });
  };

  try {
    const revision = "0123456789abcdef0123456789abcdef01234567";
    const supplied = invoke(revision);
    assert.equal(supplied.status, 0, `make checkpoint failed: ${supplied.stdout}\n${supplied.stderr}`);
    const suppliedCapture = fs.readFileSync(capture, "utf8");
    assert.match(suppliedCapture, /^argv=\/opt\/axoloty\/bin\/axoloty-tool release checkpoint$/m);
    assert.match(suppliedCapture, new RegExp(`^revision=${revision}$`, "m"));

    const absent = invoke(undefined);
    assert.equal(absent.status, 0, `make checkpoint without a revision failed: ${absent.stdout}\n${absent.stderr}`);
    assert.match(fs.readFileSync(capture, "utf8"), /^revision=$/m);

    const checkpointRecipe = recipe(fs.readFileSync("Makefile", "utf8"), "checkpoint");
    assert.match(checkpointRecipe, /AXOLOTY_CONSUMER_REVISION="\$\(AXOLOTY_CONSUMER_REVISION\)"/);
    const allowlist = JSON.parse(fs.readFileSync("Tests/Support/test-tiers.json", "utf8")).toolContainerEnv["release-checkpoint"];
    assert.ok(allowlist.includes("AXOLOTY_CONSUMER_REVISION"));
  } finally {
    fs.rmSync(temporaryRoot, { recursive: true, force: true });
  }
});

test("checkpoint forwards CI run links and attestation paths into the container", () => {
  const temporaryRoot = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-checkpoint-gate-env-"));
  const fixture = path.join(temporaryRoot, "checkout");
  const bin = path.join(temporaryRoot, "bin");
  const capture = path.join(temporaryRoot, "container-capture.txt");
  fs.mkdirSync(path.join(fixture, "Tests/Support/lib"), { recursive: true });
  fs.mkdirSync(path.join(fixture, ".devcontainer"), { recursive: true });
  fs.mkdirSync(bin);
  fs.copyFileSync("Makefile", path.join(fixture, "Makefile"));
  fs.copyFileSync("Tests/Support/lib/tool-container-env.sh", path.join(fixture, "Tests/Support/lib/tool-container-env.sh"));
  fs.copyFileSync("Tests/Support/test-tiers.json", path.join(fixture, "Tests/Support/test-tiers.json"));
  fs.writeFileSync(path.join(bin, "git"), "#!/bin/sh\ncase \"$1 $2\" in\n  'rev-parse HEAD') echo 1111111111111111111111111111111111111111 ;;\n  'rev-parse HEAD^{tree}') echo 2222222222222222222222222222222222222222 ;;\n  'status --porcelain') : ;;\n  *) exit 2 ;;\nesac\n");
  // Like run.sh, pass through only the variables named in CONTAINER_ENV_VARS.
  fs.writeFileSync(path.join(fixture, ".devcontainer/run.sh"), `#!/bin/sh
set -eu
for name in $CONTAINER_ENV_VARS; do
  eval "value=\\\${$name-}"
  printf '%s=%s\\n' "$name" "$value"
done > "$AXOLOTY_TEST_CAPTURE"
`);
  fs.chmodSync(path.join(bin, "git"), 0o755);
  fs.chmodSync(path.join(fixture, ".devcontainer/run.sh"), 0o755);

  // Derived from the manifest, so a new release gate cannot be left behind.
  const tiers = JSON.parse(fs.readFileSync("Tests/Support/test-tiers.json", "utf8")).tiers
    .filter(tier => tier.id !== "release");
  const suffix = tier => tier.id.toUpperCase().replaceAll("-", "_");
  const supplied = Object.fromEntries([
    ["AXOLOTY_EVIDENCE_PRODUCER_ID", "producer"],
    ...tiers.filter(tier => !tier.required)
      .map(tier => [`AXOLOTY_CI_RUN_URL_${suffix(tier)}`, `https://example.invalid/runs/${tier.id}`]),
    ...tiers.map(tier => [`AXOLOTY_ATTESTATION_${suffix(tier)}_PATH`, `.testing/attestation/${tier.id}`]),
  ]);
  assert.ok("AXOLOTY_CI_RUN_URL_WIRE" in supplied);
  assert.ok("AXOLOTY_CI_RUN_URL_ZENOH_LIVE" in supplied);

  try {
    const result = spawnSync("make", ["--no-print-directory", "checkpoint", "AXOLOTY_DEVCONTAINER=1"], {
      cwd: fixture,
      encoding: "utf8",
      env: { ...process.env, ...supplied, AXOLOTY_TEST_CAPTURE: capture, PATH: `${bin}${path.delimiter}${process.env.PATH}` },
    });
    assert.equal(result.status, 0, `make checkpoint failed: ${result.stdout}\n${result.stderr}`);
    const forwarded = fs.readFileSync(capture, "utf8").split("\n");
    for (const [name, value] of Object.entries(supplied)) {
      assert.ok(forwarded.includes(`${name}=${value}`), `${name} is not forwarded into the container`);
    }
  } finally {
    fs.rmSync(temporaryRoot, { recursive: true, force: true });
  }
});

test("canonical tiers are the only test entry points", () => {
  const makefile = fs.readFileSync("Makefile", "utf8");
  // Per-subject aliases were replaced by `make test-tier TIER=<category>`;
  // a single suite is reached with `make test-one FILTER=...`.
  for (const retired of ["build", "test-unit", "test-module", "test-wire", "test-support", "test-wire-live"]) {
    assert.doesNotMatch(makefile, new RegExp(`^${retired}:`, "m"), `${retired} must not remain a Make target`);
  }
  for (const kept of ["test-tier", "test-one", "explain", "verify"]) {
    assert.match(makefile, new RegExp(`^${kept}:`, "m"), `${kept} must remain a Make target`);
  }
  const document = JSON.parse(fs.readFileSync("Tests/Support/test-tiers.json", "utf8"));
  assert.deepEqual(document.tiers.map(tier => tier.id), ["ci", "wire", "wire-cbor", "embedded", "release", "zenoh-live", "zenoh-offline"]);
});
