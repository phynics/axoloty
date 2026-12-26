# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

"""Normalize symbol graphs into the reviewed inventory of a public API."""

from __future__ import annotations

import json
import pathlib
import sys


CORE_PRODUCTS = (
    ("Axoloty", "Host runtime, bounded scheduling, transport ownership, and diagnostics."),
    ("AxolotyWire", "Profile-neutral wire syntax, codecs, validation, and wire values."),
    ("AxolotyProtocol", "Sealed profiles, routing keys, bounded state, and shared processor."),
    ("AxolotyObjectModel", "Bounded semantic objects, schemas, presence, and predicates."),
    ("AxolotyStaticRuntime", "Fixed synchronous composition around the shared processor."),
    ("AxolotyMQTT", "The host MQTT transport adapter."),
)
INVENTORIES = {
    "core": {
        "baselineVersion": "1.0.0",
        "symbolClassification": "intentional-stable-api",
        "classification": "Every listed declaration is intentional stable API for the frozen Core 1.0 products in 1.0 and later releases.",
        "products": CORE_PRODUCTS,
    },
    "zenoh": {
        "baselineVersion": "1.8.0",
        "symbolClassification": "experimental-api",
        "classification": "Every listed declaration is reviewed API of an experimental product. It can still change in a minor release.",
        "products": (("AxolotyZenoh", "The host Zenoh transport adapter."),),
    },
}


# The compiler derives these. The symbol graph lists them for only some types.
DERIVED_CONFORMANCES = {"Swift.Copyable", "Swift.Escapable", "Swift.SendableMetatype"}


# Attributes that describe the ABI. They do not change how source code uses the
# declaration, and the standard library adds them in patch releases.
ABI_ATTRIBUTES = ("@abi(", "@export(")


def source_declaration(declaration: str) -> str:
    """Return the declaration without its leading ABI attributes."""
    while declaration.startswith(ABI_ATTRIBUTES):
        depth = 0
        for index, character in enumerate(declaration):
            depth += (character == "(") - (character == ")")
            if character == ")" and depth == 0:
                declaration = declaration[index + 1 :].lstrip()
                break
        else:
            raise SystemExit(f"Unbalanced attribute in {declaration}")
    return declaration


def read_product(graph_paths: list[pathlib.Path], module: str, ownership: str, classification: str) -> dict[str, object]:
    if not graph_paths:
        raise SystemExit(f"No symbol graph emitted for {module}")

    symbols: dict[str, dict[str, object]] = {}
    conformances: dict[str, set[str]] = {}
    for graph_path in graph_paths:
        graph = json.loads(graph_path.read_text(encoding="utf-8"))
        actual_module = graph.get("module", {}).get("name")
        if actual_module != module:
            continue
        for symbol in graph.get("symbols", []):
            if symbol.get("accessLevel") not in {"public", "open"}:
                continue
            precise = symbol.get("identifier", {}).get("precise")
            if not precise:
                raise SystemExit(f"Public symbol in {graph_path} has no precise identifier")
            fragments = symbol.get("declarationFragments", [])
            declaration = source_declaration("".join(fragment.get("spelling", "") for fragment in fragments))
            symbols[precise] = {
                "identifier": precise,
                "name": symbol.get("names", {}).get("title", precise),
                "kind": symbol.get("kind", {}).get("identifier", "unknown"),
                "declaration": declaration,
                "classification": classification,
            }
        for relationship in graph.get("relationships", []):
            if relationship["kind"] == "conformsTo":
                protocol = relationship.get("targetFallback", relationship["target"])
                conformances.setdefault(relationship["source"], set()).add(protocol)

    if not symbols:
        raise SystemExit(f"No public symbols found for {module}")
    for identifier, protocols in conformances.items():
        # A protocol of the same module has no fallback name.
        names = {f"{module}.{symbols[name]['name']}" if name in symbols else name for name in protocols}
        if listed := sorted(names - DERIVED_CONFORMANCES):
            symbols[identifier]["conformances"] = listed
    return {
        "product": module,
        "ownership": ownership,
        "symbols": [symbols[key] for key in sorted(symbols)],
    }


def main() -> None:
    if len(sys.argv) != 4 or sys.argv[1] not in INVENTORIES:
        raise SystemExit("usage: normalize-core-api-baseline.py core|zenoh <symbol-graph-root> <output>")
    inventory = INVENTORIES[sys.argv[1]]
    graph_root = pathlib.Path(sys.argv[2])
    output = pathlib.Path(sys.argv[3])
    graph_paths = sorted(graph_root.rglob("*.symbols.json"))
    if not graph_paths:
        raise SystemExit(f"No symbol graphs found under {graph_root}")
    document = {
        "schemaVersion": 1,
        "baselineVersion": inventory["baselineVersion"],
        "toolchain": "Swift 6.4",
        "generator": "swift symbolgraph-extract",
        "classification": inventory["classification"],
        "products": [
            read_product(graph_paths, module, ownership, inventory["symbolClassification"])
            for module, ownership in inventory["products"]
        ],
    }
    output.write_text(json.dumps(document, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
