# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

"""Fail if a public symbol of the last release was removed or changed."""

from __future__ import annotations

import json
import sys


# Reviewed changes to released declarations: (released text, new text, reason).
ACCEPTED: tuple[tuple[str, str, str], ...] = ()

# Reviewed removals from an experimental product: {symbol identifier: reason}.
ACCEPTED_REMOVALS: dict[str, str] = {}


def load(path: str) -> dict[tuple[str, str], dict]:
    with open(path, encoding="utf-8") as file:
        document = json.load(file)
    return {
        (product["product"], symbol["identifier"]): symbol
        for product in document["products"]
        for symbol in product["symbols"]
    }


def unchanged(released: str, current: str) -> bool:
    for old, new, _ in ACCEPTED:
        released = released.replace(old, new)
    return released == current


def main() -> None:
    tag, released_path, current_path = sys.argv[1:]
    released, current = load(released_path), load(current_path)
    problems = []
    for key, symbol in released.items():
        declaration = symbol["declaration"]
        if key not in current:
            if key[1] in ACCEPTED_REMOVALS:
                continue
            problems.append(f"{key[0]}: removed or changed signature\n  {tag}: {declaration}")
            continue
        if not unchanged(declaration, current[key]["declaration"]):
            problems.append(f"{key[0]}: changed\n  {tag}: {declaration}\n  now: {current[key]['declaration']}")
        lost = set(symbol.get("conformances", [])) - set(current[key].get("conformances", []))
        if lost:
            problems.append(f"{key[0]}: {declaration} no longer conforms to {', '.join(sorted(lost))}")
    if problems:
        print("\n".join(problems), file=sys.stderr)
        raise SystemExit(f"Breaking changes to the public API of {tag}: {len(problems)}. See docs/versioning.md.")
    print(f"All {len(released)} public symbols of {tag} are unchanged; {len(current.keys() - released.keys())} were added.")


if __name__ == "__main__":
    main()
