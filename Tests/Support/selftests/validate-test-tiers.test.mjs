// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import crypto from "node:crypto";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { validate as validateResourceEvidence } from "../evidence/validate-g6-resource-evidence.mjs";
import { collectFilterSymbols, collectFilterSymbolsByPackage, discoverSelfTests, discoverTargetSelfTests, expandFilterAlternatives, findUnselectedTests, parseMakeTargets, tierNodeCommandsFrom, validate } from "../validate-test-tiers.mjs";

const root = path.resolve(import.meta.dirname, "../../..");

test("checked-in contract covers discovered self-tests", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const errors = validate(document, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: discoverSelfTests(path.join(root, "Tests")),
    invokedSelfTests: discoverTargetSelfTests(path.join(root, "Makefile"), document.selfTests.map(entry => entry.path), tierNodeCommandsFrom(document)),
    exists: relative => fs.existsSync(path.join(root, relative)),
    filterSymbols: collectFilterSymbolsByPackage(root),
  });
  assert.deepEqual(errors, []);
});

test("canonical contract contains no retired test gates", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const retired = new Set(["integration-tests", "logging-global", "test-tooling-check"]);
  assert.deepEqual(document.nodes.filter(node => retired.has(node.id)), []);
  assert.equal(document.tiers.some(tier => tier.id === "integration"), false);
  assert.equal(document.requiredGates.some(gate => retired.has(gate)), false);
  for (const tier of document.tiers) {
    assert.equal(tier.nodes.some(node => retired.has(node)), false, tier.id);
  }
});

test("CI preserves the firmware-independent Embedded Core contract", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const ci = document.tiers.find(tier => tier.id === "ci");
  const node = id => document.nodes.find(candidate => candidate.id === id);
  const consumer = node("embedded-core-consumer");

  assert.ok(ci);
  assert.ok(consumer);
  assert.equal(consumer.command.executable, "Tests/Support/checks/check-embedded-swift-core.sh");
  assert.deepEqual(consumer.dependencies, []);
  assert.equal(consumer.hardware, "forbidden");
  assert.equal(consumer.network, "none");
  assert.equal(consumer.broker, "none");
  assert.deepEqual(consumer.resources, ["source-tree", "swiftpm-build"]);
  assert.equal(consumer.resources.includes("embedded-build"), false);
  assert.equal(ci.nodes.includes(consumer.id), true);
  assert.equal(document.requiredGates.includes(consumer.id), true);

  // repository-authority enforces docs/module-policy.yml; g6-profile-trace
  // owns the shared host/static semantic replay suite.
  for (const required of ["repository-authority", "g6-profile-trace"]) {
    assert.ok(node(required), required);
    assert.equal(ci.nodes.includes(required), true, required);
    assert.equal(document.requiredGates.includes(required), true, required);
  }
});

test("graph concurrency is opt-in and shared resources are declared", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const lint = document.nodes.find(node => node.id === "lint");
  const packageTests = document.nodes.find(node => node.id === "g3-object-macros-tests");

  assert.equal(lint.concurrency, "parallel");
  assert.deepEqual(lint.sharedResources, ["source-tree"]);
  assert.equal(packageTests.concurrency, undefined, "new nodes must remain serial unless explicitly audited");

  const options = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  };
  const badIsolation = JSON.parse(JSON.stringify(document));
  badIsolation.nodes.find(node => node.id === "build").concurrency = "parallel";
  assert.ok(validate(badIsolation, options).includes("build: graph concurrency requires parallel process isolation"));

  const badResource = JSON.parse(JSON.stringify(document));
  badResource.nodes.find(node => node.id === "lint").sharedResources = ["not-declared"];
  assert.ok(validate(badResource, options).includes('lint: shared resource "not-declared" must also be declared in resources'));
});

test("package CI checks use stable isolated scratch paths", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const expected = new Map([
    ["repository-authority", ".build/tooling"],
    ["g3-object-macros-tests", ".build/packages/axoloty-object-macros"],
    ["g4-static-runtime", ".build/packages/axoloty-static-runtime"],
  ]);

  for (const [id, scratchPath] of expected) {
    const candidate = document.nodes.find(node => node.id === id);
    assert.ok(candidate, `missing node: ${id}`);
    const args = candidate.command.arguments;
    assert.equal(args[args.indexOf("--scratch-path") + 1], scratchPath, id);
  }
  assert.equal(new Set(expected.values()).size, expected.size);

  const protocolChecker = fs.readFileSync(path.join(root, "Tests/Support/checks/check-axoloty-protocol-package.sh"), "utf8");
  assert.match(protocolChecker, /--scratch-path "\$root\/\.build\/packages\/axoloty-protocol"/);
  assert.match(protocolChecker, /--target AxolotyProtocol/);
  assert.doesNotMatch(protocolChecker, /--product AxolotyProtocol/);
  const objectChecker = fs.readFileSync(path.join(root, "Tests/Support/checks/check-axoloty-object-model-package.sh"), "utf8");
  assert.match(objectChecker, /--scratch-path "\$root\/\.build\/packages\/axoloty-object-model"/);
  assert.match(objectChecker, /--scratch-path "\$root\/\.build\/packages\/axoloty-coaty-models"/);
  assert.match(objectChecker, /--target AxolotyObjectModel/);
  assert.match(objectChecker, /--target AxolotyCoatyModels/);
  assert.doesNotMatch(objectChecker, /--product (?:AxolotyObjectModel|AxolotyCoatyModels)/);
});

test("G6 public product builds are offline-only", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const inventory = document.nodes.find(node => node.id === "g6-public-products");
  const build = document.nodes.find(node => node.id === "g6-public-products-build");

  assert.ok(inventory);
  assert.equal(inventory.ci, true);
  assert.equal(inventory.command.environment.AXOLOTY_G6_PRODUCT_BUILD, "0");

  assert.ok(build);
  assert.equal(build.local, true);
  assert.equal(build.ci, false);
  assert.equal(build.command.environment.AXOLOTY_G6_PRODUCT_BUILD, "1");
  // Building every public product in debug and release takes longer than
  // the rest of ordinary verification combined, so it runs only in the
  // release checkpoint, which its cadence already names.
  assert.equal(build.cadence, "release-and-checkpoint");
  assert.ok(!document.tiers.find(tier => tier.id === "ci").nodes.includes(build.id));
  assert.ok(document.tiers.find(tier => tier.id === "release").nodes.includes(build.id));
  assert.equal(document.requiredGates.includes(build.id), false);
});

test("validator rejects retired canonical nodes and filters if reintroduced", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const template = document.nodes.find(node => node.id === "build");
  for (const [id, filter] of [["integration-tests", "MQTTNIOClientTests"], ["logging-global", "LogManagerTests"], ["test-tooling-check", "AxolotyCheckTests"]]) {
    document.nodes.push({
      ...template,
      id,
      filter,
      command: { ...template.command, arguments: [...template.command.arguments, "--filter", filter] },
    });
  }
  const errors = validate(document, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  });
  assert.ok(errors.includes("integration-tests: retired canonical node must not be declared"));
  assert.ok(errors.includes("logging-global: retired canonical node must not be declared"));
  assert.ok(errors.includes("test-tooling-check: retired canonical node must not be declared"));
  assert.ok(errors.includes('integration-tests: retired test filter "MQTTNIOClientTests" must not be declared'));
  assert.ok(errors.includes('logging-global: retired test filter "LogManagerTests" must not be declared'));
});

test("validator enforces the tool container env allowlist contract", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const base = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  };

  const missingSection = JSON.parse(JSON.stringify(document));
  delete missingSection.toolContainerEnv;
  let errors = validate(missingSection, base);
  assert.ok(errors.includes("toolContainerEnv must be an object keyed by tool command identifier"));

  const badShape = JSON.parse(JSON.stringify(document));
  badShape.toolContainerEnv["release-checkpoint"] = ["AXOLOTY_OK", "not an identifier"];
  badShape.toolContainerEnv["release-unknown"] = ["AXOLOTY_X"];
  errors = validate(badShape, base);
  assert.ok(errors.includes('toolContainerEnv release-checkpoint: invalid env name "not an identifier"'));
  assert.ok(errors.includes("toolContainerEnv release-unknown: unknown tool command identifier"));

  const missingAllowlist = JSON.parse(JSON.stringify(document));
  delete missingAllowlist.toolContainerEnv["release-checkpoint"];
  errors = validate(missingAllowlist, base);
  assert.ok(errors.includes("toolContainerEnv: missing allowlist for release-checkpoint"));
});

test("retired make test alias stays removed so no stale integration tier can return", () => {
  const makefile = fs.readFileSync(path.join(root, "Makefile"), "utf8");
  assert.doesNotMatch(makefile, /^test:\s*$/m);
  assert.doesNotMatch(makefile, /^test:\s*TIER=integration\s*$/m);
  for (const filter of ["MQTTNIOClientTests", "DecentralizedLoggingTest", "LogManagerTests"]) {
    assert.doesNotMatch(makefile, new RegExp(`(?:--filter|\\|)\\s*[^"]*${filter}`), filter);
  }
});

test("cold semver consumer gates allow a full dual-configuration build", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const nodes = document.nodes.filter(candidate =>
    candidate.command.executable === "Tests/Support/checks/check-axoloty-semver-consumer.sh");
  assert.deepEqual(nodes.map(node => node.id), ["release-semver-consumer"]);
  const [node] = nodes;
  assert.equal(node.timeoutSeconds, 3600);
  assert.equal(node.expectedDurationSeconds, 2100);
  assert.equal(node.network, "external");
});

test("cold semver consumer bounds SwiftPM build parallelism", () => {
  const script = fs.readFileSync(path.join(root, "Tests/Support/checks/check-axoloty-semver-consumer.sh"), "utf8");
  assert.match(script, /jobs=\$\{AXOLOTY_CONSUMER_JOBS:-2\}/);
  for (const target of ["CoreConsumer", "PortableConsumer", "MQTTConsumer", "TransportSPIConsumer"]) {
    assert.ok(script.includes(target), `consumer target ${target} is declared`);
  }
  assert.match(script, /all\|core-wire/);
  assert.match(script, /targets="WireConsumer CoreConsumer"/);
  assert.match(script, /executables="WireConsumer CoreConsumer"/);
  assert.match(script, /for target in \$targets/);
  assert.match(script, /consumer_swiftpm build --jobs "\$jobs" --configuration "\$configuration" --target "\$target"/);
  assert.match(script, /revision:/);
  assert.match(script, /\$revision/);
  assert.match(script, /consumer_swiftpm run --jobs "\$jobs" --configuration "\$configuration" "\$executable"/);
  assert.match(script, /AXOLOTY_CONSUMER_EVIDENCE_DIR/);
  assert.match(script, /axoloty_check_consumer_paths/);
  assert.match(script, /axoloty_check_core_pin/);
});

test("consumer provenance guards reject noncanonical URLs, path dependencies, and mismatched revisions", () => {
  const result = spawnSync("sh", [path.join(root, "Tests/Support/selftests/check-axoloty-consumer-provenance.sh")], {
    cwd: root,
    encoding: "utf8",
  });
  assert.equal(result.status, 0, result.stderr || result.stdout);
  assert.match(result.stdout, /reject noncanonical URLs, paths, and mismatched Core pins/);
});

test("G4 runtime gates select whole suites and their owning Swift packages", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const node = id => document.nodes.find(candidate => candidate.id === id);

  // The host runtime suite was once three gates splitting one suite by a
  // hand-listed set of method names, which left every test added to the suite
  // afterwards unowned. One gate now selects the suite itself.
  const host = node("g4-host-runtime");
  assert.ok(host.filter.split("|").includes("AxolotyRuntimeTests"));
  assert.equal(host.command.arguments[host.command.arguments.indexOf("--filter") + 1], host.filter);
  assert.equal(host.dependencies.includes("build"), true);
  for (const retired of ["g4-runtime-definition", "g4-runtime-concurrency"]) {
    assert.equal(node(retired), undefined, `${retired} must stay consolidated into g4-host-runtime`);
    assert.equal(document.requiredGates.includes(retired), false);
  }
  assert.equal(host.filter.includes("AxolotyStaticRuntimeTests"), false);

  const packageAssertions = [
    ["g4-static-runtime", "Packages/AxolotyStaticRuntime", ["StaticRuntimeTests", "StaticTypedIoTests", "StaticIoActorMacroTests", "staticIoActorRejectsNonEnum"]],
  ];
  for (const [id, packagePath, filters] of packageAssertions) {
    const candidate = node(id);
    const args = candidate.command.arguments;
    assert.equal(args[args.indexOf("--package-path") + 1], packagePath, `${id} must invoke its owning package`);
    assert.ok(filters.every(filter => candidate.filter.split("|").includes(filter)), id);
    assert.equal(args.includes("--product"), false, `${id} must run tests, not request a product`);
  }
});

test("make parser ignores assignments and special targets", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-tiers-"));
  const makefile = path.join(directory, "Makefile");
  fs.writeFileSync(makefile, "VALUE := x\n.PHONY: test\ntest: dependency\nname-with-dot.x:\n");
  assert.deepEqual([...parseMakeTargets(makefile)].sort(), ["name-with-dot.x", "test"]);
});

test("discovery includes shell and Node self-tests", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-tests-"));
  const tests = path.join(directory, "Tests");
  fs.mkdirSync(path.join(tests, "Support"), { recursive: true });
  fs.writeFileSync(path.join(tests, "Support/test-one.sh"), "");
  fs.writeFileSync(path.join(tests, "Support/one.test.mjs"), "");
  assert.deepEqual(discoverSelfTests(tests), ["Tests/Support/one.test.mjs", "Tests/Support/test-one.sh"]);
});

test("canonical tooling tests run the entire package once with signal isolation", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const toolingRuns = document.nodes.filter(node => {
    const args = node.command.arguments;
    return node.command.executable === "swift" && args[0] === "test" && args[args.indexOf("--package-path") + 1] === "Tools";
  });
  assert.deepEqual(toolingRuns.map(node => node.id), ["test-tooling"]);
  const [node] = toolingRuns;
  assert.equal(node.filter, null);
  assert.equal(node.command.filterFlag, undefined);
  assert.equal(node.command.arguments.some(argument => /^(--filter|--skip)(=|$)/.test(argument)), false);
  assert.ok(node.command.arguments.includes("--no-parallel"));
  assert.ok(node.resources.includes("signal-disposition"));
  assert.ok(node.resources.includes("swiftpm-build"));
  assert.equal(node.isolation, "separate-process");
  assert.equal(node.lane, "swift-global");
});

test("validator rejects tooling test inclusion and exclusion filters", () => {
  for (const [argumentsToAdd, filter] of [
    [["--filter", "AxolotyCheckTests"], "AxolotyCheckTests"],
    [["--filter"], null],
    [["--filter=AxolotyCheckTests"], null],
    [["--skip", "AxolotyCheckTests"], null],
    [["--skip=AxolotyCheckTests"], null],
    [[], "AxolotyCheckTests"],
  ]) {
    const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
    const node = document.nodes.find(candidate => candidate.id === "test-tooling");
    node.command.arguments.push(...argumentsToAdd);
    node.filter = filter;
    const errors = validate(document, {
      makeTargets: parseMakeTargets(path.join(root, "Makefile")),
      discoveredSelfTests: [],
      exists: () => true,
    });
    assert.ok(errors.includes("test-tooling must run the full Tools test target without filters"), JSON.stringify({ argumentsToAdd, filter }));
  }
});

test("a listed test that no pull-request gate selects is reported", () => {
  const swiftTest = (id, filter) => ({ id, filter, command: { executable: "swift", arguments: ["test", "--filter", filter] } });
  const document = {
    nodes: [
      swiftTest("unit", "FirstTests|SecondTests"),
      swiftTest("oracle", "ReleaseOnlyTests"),
      { id: "script", filter: "ScriptTests", command: { executable: "check.sh", arguments: [] } },
    ],
    tiers: [{ id: "ci", nodes: ["unit", "script"] }, { id: "release", nodes: ["unit", "oracle"] }],
  };
  const listing = [
    "Building for debugging...",
    "warning: no rule to process file 'a.xcstrings'",
    "Module.FirstTests/covered()",
    "Module.ReleaseOnlyTests/onlyAtRelease()",
    "Module.ForgottenTests/neverRuns()",
    "Module.ScriptTests/notASwiftNode()",
    "AxolotyLiveWireTests.BrokerTests/needsBroker()",
  ].join("\n");
  assert.deepEqual(findUnselectedTests(document, listing), [
    "Module.ReleaseOnlyTests/onlyAtRelease()",
    "Module.ForgottenTests/neverRuns()",
    "Module.ScriptTests/notASwiftNode()",
  ]);
});

test("the test listing and the nodes in the root build folder use the same compiler flags", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const compilerFlags = args => args.flatMap((argument, index) =>
    /^-X(swiftc|cc|cxx|linker)$/.test(argument) ? [`${argument} ${args[index + 1]}`] : []);
  const compilingNodes = document.nodes.filter(node => {
    const args = node.command.arguments;
    return node.command.executable === "swift" && ["build", "test"].includes(args[0])
      && !["--package-path", "--scratch-path", "--skip-build"].some(option => args.includes(option));
  });
  assert.ok(compilingNodes.some(node => node.id === "build"));
  assert.ok(compilingNodes.some(node => node.id === "g4-host-runtime"));

  const script = fs.readFileSync(path.join(root, "Tests/Support/checks/check-swift-test-filter-contract.sh"), "utf8");
  const listing = /args=\((test --list-tests[^)]*)\)/.exec(script)?.[1];
  assert.ok(listing, "the filter contract no longer lists tests with one argument array");
  const expected = compilerFlags(listing.split(/\s+/));
  assert.deepEqual(expected, ["-Xswiftc -warnings-as-errors"]);
  for (const node of compilingNodes) {
    assert.deepEqual(compilerFlags(node.command.arguments), expected, node.id);
  }
});

test("nodes that skip the build depend on a node that builds the root tests", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const isRootTest = node => node.command.executable === "swift" && node.command.arguments[0] === "test"
    && !node.command.arguments.includes("--package-path");
  const skipsBuild = node => node.command.arguments.includes("--skip-build");
  const builders = new Set(document.nodes.filter(node => isRootTest(node) && !skipsBuild(node)).map(node => node.id));
  const consumers = document.nodes.filter(node => isRootTest(node) && skipsBuild(node));
  assert.ok(consumers.length > 0);
  for (const node of consumers) {
    assert.ok(node.dependencies.some(id => builders.has(id)), `${node.id} relies on tests that no dependency builds`);
  }
});

test("filter discovery records preserve an empty root scratch path", () => {
  const script = fs.readFileSync(path.join(root, "Tests/Support/checks/check-swift-test-filter-contract.sh"), "utf8");
  // Bash treats adjacent tabs as one separator. ASCII unit separator keeps the
  // empty scratch-path field in root-package records intact.
  assert.match(script, /IFS=\$'\\x1f' read -r node_id package_path scratch_path branch/);
  assert.match(script, /\.join\("\\x1f"\)/);
  const result = spawnSync("bash", ["-c", "while IFS=$'\\x1f' read -r a b c d; do printf '%s|%s|%s|%s\n' \"$a\" \"$b\" \"$c\" \"$d\"; done", "--"], {
    input: "root\x1f.\x1f\x1fProtocolTraceTests\n",
    encoding: "utf8",
  });
  assert.equal(result.status, 0);
  assert.equal(result.stdout, "root|.| |ProtocolTraceTests\n".replace("| |", "||"));
});

test("target self-test discovery recognizes shell commands and Node test globs", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-invocations-"));
  const makefile = path.join(directory, "Makefile");
  fs.writeFileSync(makefile, "test-support:\n\t/workspace/Tests/Support/test-one.sh\n\tnode --test Tests/Support/*.test.mjs\n\t$(call run_container,600) /workspace/Tests/Support/test-two.sh\n");
  const invoked = discoverTargetSelfTests(makefile, [
    "Tests/Support/one.test.mjs",
    "Tests/Support/nested/one.test.mjs",
    "Tests/Support/test-one.sh",
    "Tests/Support/test-two.sh",
  ]);
  assert.deepEqual(invoked, new Map([["test-support", new Set([
    "Tests/Support/one.test.mjs",
    "Tests/Support/test-one.sh",
    "Tests/Support/test-two.sh",
  ])]]));
});

test("target self-test discovery ignores path mentions outside executable positions", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-invocations-"));
  const makefile = path.join(directory, "Makefile");
  fs.writeFileSync(makefile, "test-support:\n\tprintf '%s\\n' Tests/Support/test-one.sh\n\tsh Tests/Support/test-two.sh\n");
  const invoked = discoverTargetSelfTests(makefile, [
    "Tests/Support/test-one.sh",
    "Tests/Support/test-two.sh",
  ]);
  assert.deepEqual(invoked, new Map([["test-support", new Set(["Tests/Support/test-two.sh"])]]));
});

test("target self-test discovery only counts the shell script operand", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-invocations-"));
  const makefile = path.join(directory, "Makefile");
  fs.writeFileSync(makefile, "test-support:\n\tsh wrapper.sh Tests/Support/test-one.sh\n\tbash -eu Tests/Support/test-two.sh fixture\n");
  const invoked = discoverTargetSelfTests(makefile, [
    "Tests/Support/test-one.sh",
    "Tests/Support/test-two.sh",
  ]);
  assert.deepEqual(invoked, new Map([["test-support", new Set(["Tests/Support/test-two.sh"])]]));
});

test("target self-test discovery recursively unwraps the devcontainer runner", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-invocations-"));
  const makefile = path.join(directory, "Makefile");
  fs.writeFileSync(makefile, "test-support:\n\t.devcontainer/run.sh sh Tests/Support/test-one.sh\n\t.devcontainer/run.sh sh wrapper.sh Tests/Support/test-two.sh\n");
  const invoked = discoverTargetSelfTests(makefile, [
    "Tests/Support/test-one.sh",
    "Tests/Support/test-two.sh",
  ]);
  assert.deepEqual(invoked, new Map([["test-support", new Set(["Tests/Support/test-one.sh"])]]));
});

test("target self-test discovery follows recursive Make wrappers without looping", () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-invocations-"));
  const makefile = path.join(directory, "Makefile");
  fs.writeFileSync(makefile, "test-support:\n\t$(MAKE) --no-print-directory child-target\nchild-target:\n\tTests/Support/test-one.sh\ncycle-a:\n\t$(MAKE) cycle-b\n\tTests/Support/test-one.sh\ncycle-b:\n\t$(MAKE) cycle-a\n\tTests/Support/test-two.sh\n");
  const invoked = discoverTargetSelfTests(makefile, ["Tests/Support/test-one.sh", "Tests/Support/test-two.sh"]);
  assert.deepEqual(invoked.get("test-support"), new Set(["Tests/Support/test-one.sh"]));
  assert.deepEqual(invoked.get("cycle-a"), new Set(["Tests/Support/test-one.sh", "Tests/Support/test-two.sh"]));
  assert.deepEqual(invoked.get("cycle-b"), new Set(["Tests/Support/test-one.sh", "Tests/Support/test-two.sh"]));
});

test("validator rejects duplicate ownership and unknown targets", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  document.selfTests.push({ ...document.selfTests[0] });
  document.tiers[0].makeTarget = "not-a-target";
  const errors = validate(document, { makeTargets: new Set(["test-support"]), discoveredSelfTests: [], exists: () => true });
  assert.ok(errors.some(error => error.includes("not a Makefile target")));
  assert.ok(errors.some(error => error.includes("duplicate ownership")));
});

test("validator requires every maintained self-test in a canonical verify gate", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const omitted = "Tests/Support/selftests/package-layout.test.mjs";
  document.requiredGates = document.requiredGates.filter(id => id !== "support-package-layout-self-test");
  const node = document.nodes.find(candidate => candidate.id === "support-package-layout-self-test");
  node.required = false;
  node.local = false;
  node.ci = false;
  const errors = validate(document, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  });
  assert.ok(errors.includes(`selfTest ${omitted}: no required gate invokes it`));
});

test("validator rejects required-gate metadata weakened with the gate list", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  document.requiredGates = document.requiredGates.filter(node => node !== "support-tier-contract");
  document.nodes.find(node => node.id === "support-tier-contract").required = true;
  const errors = validate(document, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  });
  assert.ok(errors.some(error => error.includes('required node "support-tier-contract" is absent from requiredGates')));
});

test("validator CLI reports stable selfTests schema errors", t => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-tiers-"));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const base = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const cases = [
    ["missing", document => { delete document.selfTests; }, "selfTests must be an array"],
    ["null", document => { document.selfTests = null; }, "selfTests must be an array"],
    ["non-array", document => { document.selfTests = {}; }, "selfTests must be an array"],
    ["malformed-entry", document => { document.selfTests = [null]; }, "selfTests entries must be objects"],
  ];

  for (const [name, mutate, expected] of cases) {
    const document = structuredClone(base);
    mutate(document);
    const config = path.join(directory, `${name}.json`);
    fs.writeFileSync(config, JSON.stringify(document));
    const result = spawnSync(process.execPath, [path.join(root, "Tests/Support/validate-test-tiers.mjs"), config], { encoding: "utf8" });
    assert.equal(result.status, 1, name);
    assert.match(result.stderr, new RegExp(`test-tier configuration error: ${expected}`), name);
    assert.doesNotMatch(result.stderr, /TypeError|Cannot read properties|\.map is not a function/, name);
  }
});

test("validator CLI reports stable quarantine schema errors", t => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-tool-quarantine-"));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const base = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const entry = () => ({
    id: "q-fixture",
    testNamePrefixes: ["fixtureFlake"],
    nodeIds: ["test-tooling"],
    owner: "someone",
    ticket: "#1",
    evidence: "https://example.invalid/comment",
    deadline: "2026-10-18",
    reason: "fixture",
  });
  const cases = [
    ["missing-owner", document => { const e = entry(); delete e.owner; document.quarantine = [e]; }, "owner must be a nonempty string"],
    ["missing-ticket", document => { const e = entry(); delete e.ticket; document.quarantine = [e]; }, "ticket must be a nonempty string"],
    ["dangling-node", document => { document.quarantine = [{ ...entry(), nodeIds: ["not-a-real-node"] }]; }, "nodeIds must be a nonempty array of declared node ids"],
    ["empty-prefixes", document => { document.quarantine = [{ ...entry(), testNamePrefixes: [] }]; }, "testNamePrefixes must be a nonempty array"],
    ["bad-deadline", document => { document.quarantine = [{ ...entry(), deadline: "not-a-date" }]; }, "deadline must be an ISO date"],
    ["duplicate-id", document => { document.quarantine = [entry(), entry()]; }, "duplicate id"],
  ];

  for (const [name, mutate, expected] of cases) {
    const document = structuredClone(base);
    mutate(document);
    const config = path.join(directory, `${name}.json`);
    fs.writeFileSync(config, JSON.stringify(document));
    const result = spawnSync(process.execPath, [path.join(root, "Tests/Support/validate-test-tiers.mjs"), config], { encoding: "utf8" });
    assert.equal(result.status, 1, name);
    assert.match(result.stderr, new RegExp(`test-tier configuration error: quarantine .*: ${expected}`), name);
  }
});

test("filter alternatives expand through top-level and grouped alternation", () => {
  assert.deepEqual(expandFilterAlternatives("A|B"), ["A", "B"]);
  assert.deepEqual(expandFilterAlternatives("Suite/(a|b)"), ["Suite/a", "Suite/b"]);
  assert.deepEqual(expandFilterAlternatives("Plain"), ["Plain"]);
  assert.deepEqual(expandFilterAlternatives(null), []);
});

test("validator requires testOne alternates to select an explicit package", () => {
  const base = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  };
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  assert.deepEqual(validate(document, base), []);

  const tools = structuredClone(document.testOne.alternates[0]);
  const noWarnings = { executable: "swift", arguments: ["test", "--package-path", "Tools"], filterFlag: "--filter" };
  const noPackage = { executable: "swift", arguments: ["test", "-warnings-as-errors"], filterFlag: "--filter" };
  const rootPackage = { executable: "swift", arguments: ["test", "-warnings-as-errors", "--package-path", "."], filterFlag: "--filter" };
  const cases = [
    ["non-array", () => ({}), "testOne.alternates must be a nonempty array when present"],
    ["empty", () => [], "testOne.alternates must be a nonempty array when present"],
    ["no-package", () => [noPackage], "testOne.alternates\\[0\\] must declare --package-path"],
    ["root-package", () => [rootPackage], "testOne.alternates\\[0\\] duplicates the primary root package"],
    ["duplicate", () => [tools, tools], "testOne.alternates\\[1\\] repeats package"],
    ["no-warnings", () => [noWarnings], "testOne.alternates\\[0\\] must compile with -warnings-as-errors"],
  ];

  for (const [name, alternates, expected] of cases) {
    const fixture = structuredClone(document);
    fixture.testOne.alternates = alternates();
    const errors = validate(fixture, base);
    assert.ok(
      errors.some(error => new RegExp(expected).test(error)),
      `${name}: expected ${expected} in ${JSON.stringify(errors)}`
    );
  }
});

test("validator rejects a test filter branch that selects nothing", () => {
  // Swift Testing ignores a filter branch matching no test: the run still
  // exits 0 on the branches that did match, so a decayed gate stays green.
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const base = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
    filterSymbols: collectFilterSymbols(root),
  };
  assert.deepEqual(validate(document, base).filter(error => error.includes("test filter selects")), []);

  const decayed = JSON.parse(JSON.stringify(document));
  const unit = decayed.nodes.find(node => node.id === "test-unit");
  unit.filter = `${unit.filter}|RenamedAwayTests`;
  unit.command.arguments[unit.command.arguments.indexOf("--filter") + 1] = unit.filter;
  const runtime = decayed.nodes.find(node => node.id === "g4-host-runtime");
  runtime.filter = "AxolotyRuntimeTests/(lifecycleOrdering|stopDrainsOutboundPump)";
  runtime.command.arguments[runtime.command.arguments.indexOf("--filter") + 1] = runtime.filter;
  const errors = validate(decayed, base);
  assert.ok(errors.some(error => error.includes('"RenamedAwayTests"') && error.includes("matches no test module")));
  // A method list is rejected outright: it cannot cover tests added later.
  assert.ok(errors.some(error => error.includes("names individual test methods")));
});

test("validator rejects a node whose declared filter and --filter argument disagree", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const drifted = JSON.parse(JSON.stringify(document));
  const node = drifted.nodes.find(candidate => candidate.id === "test-wire");
  node.command.arguments[node.command.arguments.indexOf("--filter") + 1] = "SomethingElseTests";
  const errors = validate(drifted, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  });
  assert.ok(errors.includes("test-wire: declared filter and the --filter argument disagree"));
});

test("filter discovery contains test declarations but not production symbols", () => {
  const symbols = collectFilterSymbols(root);
  assert.ok(symbols.has("AxolotyMQTTTests"));
  assert.ok(symbols.has("MQTTBindingExternalRouteTests"));
  assert.ok(symbols.has("IoRoutingTests"));
  assert.ok(symbols.has("StaticIoActorMacroExpansionTests"));
  assert.ok(symbols.has("SensorThingsSmokeTests"));
  assert.ok(symbols.has("CoatyRouteTests"));
  assert.equal(symbols.has("AxolotyRuntime"), false);
  assert.equal(symbols.has("RuntimeBuilder"), false);
});

test("package-scoped filter discovery rejects selectors from another package", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const base = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
    filterSymbols: collectFilterSymbolsByPackage(root),
  };
  const drifted = structuredClone(document);
  const node = drifted.nodes.find(candidate => candidate.id === "g4-static-runtime");
  node.filter = "MQTTBindingTests";
  node.command.arguments[node.command.arguments.indexOf("--filter") + 1] = node.filter;
  assert.ok(validate(drifted, base).some(error => error.includes('"MQTTBindingTests"')));
});

test("validator checks Make ownership when invocation data is supplied", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const pathName = document.selfTests[0].path;
  const errors = validate(document, {
    makeTargets: new Set(),
    discoveredSelfTests: [],
    invokedSelfTests: new Map(),
    exists: () => true,
  });
  assert.ok(errors.includes(`${"selfTest " + pathName}: no Make target invokes it`));
});

test("the declared tiers are the whole taxonomy", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  assert.deepEqual(document.tiers.map(tier => tier.id), ["ci", "wire", "wire-cbor", "embedded", "release", "zenoh-live", "zenoh-offline"]);
  assert.equal(document.tiers.find(tier => tier.id === "zenoh-live").attested, true);
  // The live node downloads the pinned zenohd and zenoh-c releases.
  assert.equal(document.tiers.find(tier => tier.id === "zenoh-live").network, "external");
  assert.equal(document.nodes.find(node => node.id === "zenoh-live-integration").network, "external");
  assert.ok(document.tiers.find(tier => tier.id === "release").nodes.includes("zenoh-live-integration"));
  assert.ok(!document.tiers.find(tier => tier.id === "ci").nodes.includes("zenoh-live-integration"));
  assert.equal(document.tiers.find(tier => tier.id === "zenoh-offline").attested, false);
  // The offline package node downloads the pinned zenoh-c release.
  assert.equal(document.tiers.find(tier => tier.id === "zenoh-offline").network, "external");
  assert.equal(document.nodes.find(node => node.id === "zenoh-offline-package").network, "external");
  for (const id of ["zenoh-offline-package", "zenoh-core-embedded", "zenoh-api-compatibility"]) {
    assert.ok(document.tiers.find(tier => tier.id === "release").nodes.includes(id), id);
    assert.ok(!document.tiers.find(tier => tier.id === "ci").nodes.includes(id), id);
  }
  assert.equal("plans" in document, false);
  assert.equal("releaseGates" in document, false);
  assert.equal("ciRequiredGates" in document, false);

  const base = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  };
  assert.deepEqual(validate(document, base), []);

  // requiredGates is the ci category, not a second list that can drift from it.
  const drifted = JSON.parse(JSON.stringify(document));
  drifted.requiredGates = drifted.requiredGates.slice(1);
  assert.ok(validate(drifted, base).includes("requiredGates must be the required, locally and CI available nodes of the ci category"));

  // release means every test the host can run.
  const partial = JSON.parse(JSON.stringify(document));
  const release = partial.tiers.find(tier => tier.id === "release");
  const dropped = partial.tiers.find(tier => tier.id === "wire").nodes[0];
  release.nodes = release.nodes.filter(id => id !== dropped);
  const errors = validate(partial, base);
  assert.ok(errors.some(error => error.startsWith("release omits wire nodes")));
  assert.ok(errors.some(error => error.startsWith("nodes outside every category")));
});

test("zenoh-live selects the declared SwiftPM suite and every router scenario", () => {
  const packageManifest = fs.readFileSync(path.join(root, "Package.swift"), "utf8");
  const liveSuite = fs.readFileSync(path.join(root, "Packages/AxolotyZenoh/Tests/AxolotyZenohTests/ZenohLiveIntegrationTests.swift"), "utf8");
  const liveRunner = fs.readFileSync(path.join(root, "Tools/AxolotyTooling/Commands/AxolotyZenohLiveIntegration.swift"), "utf8");
  assert.match(packageManifest, /name: "AxolotyZenohTests"[\s\S]*?path: "Packages\/AxolotyZenoh\/Tests\/AxolotyZenohTests"/);
  assert.match(liveRunner, /"--traits", "Zenoh"/);
  assert.match(liveRunner, /"--filter", "ZenohLiveIntegrationTests"/);
  for (const scenario of [
    "two Axoloty bindings exchange a profile route through zenohd",
    "an external IO route is delivered through the real router",
    "an independent C Zenoh client publishes to Axoloty",
    "an independent C Zenoh client receives an Axoloty publication",
    "the runtime enters soft recovery and resumes after router restart",
    "graceful shutdown closes the router session",
  ]) assert.ok(liveSuite.includes(scenario), scenario);
});

test("zenoh-offline runs every router-free package test and the Embedded core gate without zenohd", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const tier = document.tiers.find(candidate => candidate.id === "zenoh-offline");
  assert.deepEqual(tier.nodes, ["zenoh-offline-package", "zenoh-core-embedded", "zenoh-api-compatibility"]);
  assert.equal(tier.hardware, "forbidden");
  assert.equal(tier.broker, "none");
  assert.ok(!tier.resources.includes("zenoh-live-router"));
  assert.ok(fs.existsSync(path.join(root, tier.workflow)));
  // Ordinary verification stays unchanged: the ci category never gains a Zenoh node.
  assert.ok(!document.requiredGates.some(id => id.startsWith("zenoh-")));

  const nodes = new Map(document.nodes.map(node => [node.id, node]));
  const packageNode = nodes.get("zenoh-offline-package");
  assert.deepEqual(packageNode.command.arguments.slice(-3), ["axoloty-tool", "zenoh", "offline"]);
  assert.equal(packageNode.required, false);
  assert.ok(!packageNode.resources.includes("zenoh-live-router"));
  const embeddedNode = nodes.get("zenoh-core-embedded");
  assert.equal(embeddedNode.command.executable, "Tests/Support/checks/check-embedded-swift-zenoh-core.sh");
  assert.equal(embeddedNode.network, "none");

  // The offline runner provisions zenoh-c through the shared checksum-verified
  // path, skips the live suites, and never launches zenohd.
  const offlineRunner = fs.readFileSync(path.join(root, "Tools/AxolotyTooling/Commands/AxolotyZenohOfflineSuite.swift"), "utf8");
  assert.match(offlineRunner, /toolchain\.provisionZenohC\(/);
  assert.match(offlineRunner, /"--traits", "Zenoh"/);
  const excludedSuites = offlineRunner.match(/"--skip", "([^"]+)"/)?.[1];
  assert.ok(excludedSuites);
  const liveFilter = new RegExp(excludedSuites);
  assert.match("ZenohLiveIntegrationTests", liveFilter);
  assert.match("ZenohPeerLiveIntegrationTests", liveFilter);
  assert.doesNotMatch("ZenohBindingTests", liveFilter);
  assert.doesNotMatch(offlineRunner, /provisionRouter|zenohd"|AXOLOTY_ZENOH_LIVE_ENDPOINT/);
  const packageManifest = fs.readFileSync(path.join(root, "Package.swift"), "utf8");
  for (const target of ["CAxolotyZenohTests", "AxolotyZenohCoreTests", "AxolotyZenohTests"]) {
    assert.match(packageManifest, new RegExp(`\\.testTarget\\(\\s*name: "${target}"`), target);
  }

  const workflow = fs.readFileSync(path.join(root, tier.workflow), "utf8");
  assert.match(workflow, /branches: \[main, exploration\/zenoh\]/);
  assert.match(workflow, /CONTAINER_NETWORK=host make test-tier TIER=zenoh-offline/);
  assert.match(workflow, /uses: \.\/\.github\/actions\/setup-container/);
  assert.doesNotMatch(workflow, /curl|sha256sum/);
});

test("a hardware node cannot hide in a hardware-forbidden category", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const smuggled = JSON.parse(JSON.stringify(document));
  smuggled.nodes.push({
    id: "smuggled-hardware",
    dependencies: [],
    command: { executable: "sh", arguments: [], environment: {}, executionContext: "project" },
    filter: null,
    timeoutSeconds: 60,
    expectedDurationSeconds: 60,
    cadence: "hardware-checkpoint",
    required: false,
    local: true,
    ci: false,
    network: "none",
    broker: "none",
    hardware: "required",
    resources: ["embedded-device"],
    isolation: "exclusive",
    artifacts: [],
  });
  smuggled.tiers.find(tier => tier.id === "ci").nodes.push("smuggled-hardware");
  const errors = validate(smuggled, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  });
  assert.ok(errors.some(error => error.includes("cannot belong to a hardware-forbidden category")));
});

test("a self-test is owned by a category that actually runs it", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const orphaned = JSON.parse(JSON.stringify(document));
  orphaned.selfTests[0].tier = "embedded";
  const errors = validate(orphaned, {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  });
  assert.ok(errors.some(error => error.includes('no node of the "embedded" category runs it')));
});

test("an attested category is declared by release and typed as a boolean", () => {
  const document = JSON.parse(fs.readFileSync(path.join(root, "Tests/Support/test-tiers.json"), "utf8"));
  const base = {
    makeTargets: parseMakeTargets(path.join(root, "Makefile")),
    discoveredSelfTests: [],
    exists: () => true,
  };
  // wire needs a host shell and a broker, so the release checkpoint proves it
  // from recorded evidence instead of running its nodes.
  const wire = document.tiers.find(tier => tier.id === "wire");
  assert.equal(wire.attested, true);
  const release = document.tiers.find(tier => tier.id === "release");
  assert.ok(wire.nodes.every(id => release.nodes.includes(id)));
  assert.equal(document.tiers.find(tier => tier.id === "ci").attested, false);

  const malformed = JSON.parse(JSON.stringify(document));
  malformed.tiers.find(tier => tier.id === "wire").attested = "yes";
  assert.ok(validate(malformed, base).includes("wire: attested must be a boolean"));
});

function resourceEvidenceFixture(t) {
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), "axoloty-g6-policy-"));
  t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
  const evidenceRoot = path.join(temporary, "evidence");
  fs.mkdirSync(path.join(evidenceRoot, "artifacts"), { recursive: true });
  const artifactBytes = Buffer.from("resource evidence fixture\n");
  fs.writeFileSync(path.join(evidenceRoot, "artifacts/run.log"), artifactBytes);
  const policyPath = path.join(root, "Tests/Support/evidence/g6-resource-policy.json");
  const policyDigest = crypto.createHash("sha256").update(fs.readFileSync(policyPath)).digest("hex");
  const subject = {
    repository: "fixture/axoloty",
    commit: "a".repeat(40),
    tree: "b".repeat(40),
    version: "0.5.1",
    clean: true,
  };
  const artifact = {
    path: "artifacts/run.log",
    byteCount: artifactBytes.length,
    sha256: crypto.createHash("sha256").update(artifactBytes).digest("hex"),
  };
  const makeRun = (environment, runID) => ({
    runID,
    sourceCommit: subject.commit,
    compiler: environment === "host" ? "Swift 6.4" : "Embedded Swift 6.4",
    optimization: "release",
    policyDigest,
    board: environment === "host" ? "linux-host" : "esp32c6",
    container: environment === "host" ? "axoloty-build@sha256:host" : "esp-idf@sha256:device",
    corpusDigest: `corpus-${environment}`,
    sourceSetDigest: `sources-${environment}`,
    measurements: environment === "host" ? { binaryBytes: 12000 } : {
      freeHeap: 400000,
      minFreeHeap: 400000,
      largestFreeBlock: 16000,
      fragmentation: 0,
      stackHighWater: 4000,
      data: 1200,
      bss: 8000,
      iram: 2000,
      flashImage: 800000,
      hotPathAllocations: 0,
    },
    artifacts: [artifact],
  });
  const document = {
    schemaVersion: 1,
    gate: "g6-resource-evidence",
    subject,
    approval: { status: "approved", policyDigest },
    environments: {
      host: { runs: [makeRun("host", "host-1"), makeRun("host", "host-2")] },
      esp32c6: {
        implementation: "embedded-swift",
        powerCycleRuns: 2,
        sustainedWorkload: {
          durationSeconds: 600,
          messageRatePerSecond: 100,
          measuredCapacityPerSecond: 125,
        },
        runs: [makeRun("esp32c6", "device-1"), makeRun("esp32c6", "device-2")],
      },
    },
  };
  const validate = value => validateResourceEvidence(value, {
    root: evidenceRoot,
    repositoryRoot: root,
    policyPath,
    subject,
  });
  return { document, evidenceRoot, policyPath, temporary, validate };
}

test("G6 resource evidence binds approval and measurements to the committed policy", t => {
  const { document, validate } = resourceEvidenceFixture(t);
  assert.deepEqual(validate(document).errors, []);

  const wrongDigest = structuredClone(document);
  wrongDigest.approval.policyDigest = "0".repeat(64);
  assert.ok(validate(wrongDigest).errors.some(error => error.includes("exact approved resource policy")));

  const missingMetric = structuredClone(document);
  delete missingMetric.environments.esp32c6.runs[0].measurements.flashImage;
  assert.ok(validate(missingMetric).errors.some(error => error.includes("flashImage must be a non-negative integer")));

  const belowBudget = structuredClone(document);
  belowBudget.environments.esp32c6.runs[0].measurements.freeHeap = 399999;
  assert.ok(validate(belowBudget).errors.some(error => error.includes("freeHeap is below its approved minimum")));
});

test("G6 resource evidence requires independent runs and the approved implementation", t => {
  const { document, validate } = resourceEvidenceFixture(t);
  const duplicateRun = structuredClone(document);
  duplicateRun.environments.esp32c6.runs[1].runID = "device-1";
  assert.ok(validate(duplicateRun).errors.some(error => error.includes("runs must use independent runIDs")));

  const surrogate = structuredClone(document);
  surrogate.environments.esp32c6.implementation = "c-surrogate";
  assert.ok(validate(surrogate).errors.some(error => error.includes("implementation must match the approved policy")));
});

test("G6 resource policy rejects invalid threshold ranges", t => {
  const { document, evidenceRoot, policyPath, temporary } = resourceEvidenceFixture(t);
  const policy = JSON.parse(fs.readFileSync(policyPath, "utf8"));
  policy.environments.esp32c6.thresholds.freeHeap = { minimum: 500000, maximum: 400000 };
  const invalidPolicyPath = path.join(temporary, "g6-resource-policy-invalid-fixture.json");
  fs.writeFileSync(invalidPolicyPath, `${JSON.stringify(policy, null, 2)}\n`);
  const digest = crypto.createHash("sha256").update(fs.readFileSync(invalidPolicyPath)).digest("hex");
  document.approval.policyDigest = digest;
  for (const environment of Object.values(document.environments)) {
    for (const run of environment.runs ?? []) run.policyDigest = digest;
  }
  const report = validateResourceEvidence(document, {
    root: evidenceRoot,
    repositoryRoot: root,
    policyPath: invalidPolicyPath,
    subject: document.subject,
  });
  assert.ok(report.errors.some(error => error.includes("resource policy threshold is invalid: freeHeap")));
});
