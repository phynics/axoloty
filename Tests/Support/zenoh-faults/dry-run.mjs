#!/usr/bin/env node
// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.
//
// Proves the probe, the controller and the analysis on one Linux machine: two
// container networks as LANs, a third one as the link between them, and the
// short fault matrix. It is not evidence for a network layout.
//
// Usage: dry-run.mjs --probe <ZenohFaultProbe> --zenoh-lib <zenoh-c/lib> [options]
//   --output <directory>   Where the run goes (default .testing/zenoh-faults/<time>)
//   --matrix <file>        Fault matrix (default matrix-short.json)
//   --image <image>        Container image (default $IMAGE or axoloty-dev)
//   --nft <file>           nft program (default: nft of this machine)
//
// The packet rules live in the network namespace of one container of this run.
// The script removes only the containers and networks that it created, by ID.

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";
import { analyze, load, qualifies, report } from "./analyze-faults.mjs";
import { runFaults } from "./run-faults.mjs";

const here = import.meta.dirname;
const root = path.resolve(here, "../../..");
const docker = (...argv) => execFileSync("docker", argv, { encoding: "utf8" }).trim();

/** LAN A, LAN B and the link, each with room for the hosts of one run. */
const SUBNETS = { a: "10.213.1", b: "10.213.2", link: "10.213.3" };
const PORT = 7447;
const LARGE = 30_000;
const HOSTS = [
  { name: "ea", lan: "a", role: "entry-point", networks: { a: 10, link: 10 } },
  { name: "a1", lan: "a", role: "peer", networks: { a: 11 }, payloadBytes: LARGE },
  { name: "a2", lan: "a", role: "peer", networks: { a: 12 } },
  { name: "eb", lan: "b", role: "entry-point", networks: { b: 10, link: 11 }, connectTo: ["ea"] },
  { name: "b1", lan: "b", role: "peer", networks: { b: 11 }, payloadBytes: LARGE },
  { name: "b2", lan: "b", role: "peer", networks: { b: 12 } },
  { name: "c", lan: null, role: "client", networks: { link: 12 }, connectTo: ["ea", "eb"] },
];

const linkAddress = name => `${SUBNETS.link}.${HOSTS.find(host => host.name === name).networks.link}`;

function startHost({ name, networks }, networkIDs, { probe, library, image, nft }) {
  const [[first, number], ...others] = Object.entries(networks);
  const mounts = [[path.dirname(probe), "/probe"], [library, "/zenoh-c"]];
  // A program from the Nix store needs its libraries from there.
  if (nft.startsWith("/nix/store/")) mounts.push(["/nix/store", "/nix/store"]);
  const container = docker(
    "create", "--init", "--cap-add", "NET_ADMIN", "--network", networkIDs[first], "--ip", `${SUBNETS[first]}.${number}`,
    ...mounts.flatMap(([from, to]) => ["--volume", `${from}:${to}:ro`]),
    "--entrypoint", "sleep", image, "infinity",
  );
  return { container, attach: () => {
    for (const [network, host] of others) docker("network", "connect", "--ip", `${SUBNETS[network]}.${host}`, networkIDs[network], container);
    docker("start", container);
    process.stderr.write(`container ${name} ${container}\n`);
  } };
}

async function main() {
  const { values } = parseArgs({ options: {
    probe: { type: "string" }, "zenoh-lib": { type: "string" }, output: { type: "string" },
    matrix: { type: "string", default: path.join(here, "matrix-short.json") },
    image: { type: "string", default: process.env.IMAGE ?? "axoloty-dev" },
    nft: { type: "string" },
  } });
  if (!values.probe || !values["zenoh-lib"]) throw new Error("--probe and --zenoh-lib are required");
  const probe = fs.realpathSync(values.probe);
  // A path that this machine does not have must exist in the image.
  const nft = values.nft && !fs.existsSync(values.nft) ? values.nft
    : fs.realpathSync(values.nft ?? execFileSync("sh", ["-c", "command -v nft"], { encoding: "utf8" }).trim());
  const settings = { probe, library: fs.realpathSync(values["zenoh-lib"]), image: values.image, nft };
  const output = values.output ?? path.join(root, ".testing/zenoh-faults", new Date().toISOString().replaceAll(":", "-"));
  const matrix = JSON.parse(fs.readFileSync(values.matrix, "utf8"));

  const networkIDs = {};
  const containers = new Map();
  // Ctrl-C also ends the docker command in progress, and that error leads to the
  // cleanup below. Without a handler, Node would end at once.
  process.on("SIGINT", () => {});
  try {
    for (const [name, subnet] of Object.entries(SUBNETS)) {
      // The link needs no way out of this machine. A LAN needs the default route
      // that only other networks get: Zenoh sends its multicast along it.
      networkIDs[name] = docker(
        "network", "create", ...(name === "link" ? ["--internal"] : []),
        "--subnet", `${subnet}.0/24`, `axoloty-faults-${process.pid}-${name}`,
      );
      process.stderr.write(`network ${name} ${networkIDs[name]}\n`);
    }
    for (const host of HOSTS) {
      const { container, attach } = startHost(host, networkIDs, settings);
      containers.set(host.name, container);
      attach();
    }
    const layout = {
      name: "dry run on one machine",
      probe: `/probe/${path.basename(probe)}`,
      environment: { LD_LIBRARY_PATH: "/zenoh-c", ZENOH_RUNTIME: "(rx: (worker_threads: 8))" },
      link: { host: "ea", peerAddress: linkAddress("eb"), nft },
      hosts: HOSTS.map(({ networks, connectTo = [], ...host }) => ({
        ...host,
        container: containers.get(host.name),
        connect: connectTo.map(name => `tcp/${linkAddress(name)}:${PORT}`),
        ...(host.role === "entry-point"
          ? { listen: [`tcp/0.0.0.0:${PORT}`], address: linkAddress(host.name), port: PORT } : {}),
      })),
    };
    await runFaults(layout, matrix, output);
  } finally {
    const failures = [];
    const remove = (...argv) => {
      try {
        docker(...argv);
      } catch (error) {
        failures.push(error.message);
      }
    };
    for (const container of containers.values()) remove("rm", "--force", container);
    for (const network of Object.values(networkIDs)) remove("network", "rm", network);
    if (failures.length > 0) process.stderr.write(`could not remove everything:\n${failures.join("\n")}\n`);
  }
  const { marks, lines } = load(output);
  const analysis = analyze(marks, lines);
  const text = `# Zenoh fault run: ${marks[0].layout.name}\n\n${report(analysis)}\n`;
  fs.writeFileSync(path.join(output, "report.md"), text);
  process.stdout.write(text);
  process.stderr.write(`wrote ${output}\n`);
  return qualifies(analysis);
}

try {
  const isQualified = await main();
  // The result of the layout is no failure of the tools, which this run proves.
  process.stderr.write(`deadlines ${isQualified ? "met" : "not met"}\n`);
  process.exit(0);
} catch (error) {
  process.stderr.write(`dry-run: ${error.message}\n`);
  process.exit(1);
}
